import Combine
import Darwin
import Foundation
import QuartzCore

/// On-demand real-time telemetry sampler measuring this process's CPU usage,
/// physical memory footprint (`TASK_VM_INFO`), GPU frame time, and live FPS.
/// Only polls while `startMonitoring()` is active so idle overhead is 0%.
@MainActor
public final class PerformanceMonitor: ObservableObject {
    @Published public private(set) var cpuPercent: Double = 0
    @Published public private(set) var memoryMB: Double = 0
    @Published public private(set) var gpuFrameMS: Double = 0
    @Published public private(set) var liveFPS: Double = 0

    private var timer: Timer?
    private var lastCPUTimeSeconds: Double?
    private var lastWallTime: CFTimeInterval?
    private var metricsProvider: (() -> (gpuMS: Double, fps: Double))?

    public var isMonitoring: Bool { timer != nil }

    public init() {}

    public func setRendererMetricsProvider(_ provider: @escaping () -> (gpuMS: Double, fps: Double)) {
        self.metricsProvider = provider
    }

    public func startMonitoring() {
        guard timer == nil else { return }
        sampleOnce()
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sampleOnce()
            }
        }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    public func stopMonitoring() {
        timer?.invalidate()
        timer = nil
    }

    /// Performs a single lightweight Darwin `task_info` sample.
    public func sampleOnce() {
        let now = CACurrentMediaTime()
        let memBytes = Self.readPhysicalFootprintBytes()
        memoryMB = Double(memBytes) / (1024.0 * 1024.0)

        let totalCPU = Self.readProcessCPUTimeSeconds()
        if let prevCPU = lastCPUTimeSeconds, let prevWall = lastWallTime {
            let wallDelta = now - prevWall
            let cpuDelta = max(0, totalCPU - prevCPU)
            if wallDelta > 0.05 {
                cpuPercent = (cpuDelta / wallDelta) * 100.0
            }
        }
        lastCPUTimeSeconds = totalCPU
        lastWallTime = now

        if let provider = metricsProvider {
            let stats = provider()
            gpuFrameMS = stats.gpuMS
            liveFPS = stats.fps
        }
    }

    private static func readPhysicalFootprintBytes() -> UInt64 {
        let taskPort = task_self_trap()
        var vmInfo = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &vmInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(taskPort, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return vmInfo.phys_footprint
    }

    private static func readProcessCPUTimeSeconds() -> Double {
        let taskPort = task_self_trap()
        var totalSeconds = 0.0

        var threadTimes = task_thread_times_info_data_t()
        var threadCount = mach_msg_type_number_t(MemoryLayout<task_thread_times_info_data_t>.size / MemoryLayout<natural_t>.size)
        let tkr = withUnsafeMutablePointer(to: &threadTimes) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(threadCount)) {
                task_info(taskPort, task_flavor_t(TASK_THREAD_TIMES_INFO), $0, &threadCount)
            }
        }
        if tkr == KERN_SUCCESS {
            totalSeconds += Double(threadTimes.user_time.seconds) + Double(threadTimes.user_time.microseconds) / 1_000_000.0
            totalSeconds += Double(threadTimes.system_time.seconds) + Double(threadTimes.system_time.microseconds) / 1_000_000.0
        }

        var basicInfo = task_basic_info_data_t()
        var basicCount = mach_msg_type_number_t(MemoryLayout<task_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
        let bkr = withUnsafeMutablePointer(to: &basicInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) {
                task_info(taskPort, task_flavor_t(TASK_BASIC_INFO), $0, &basicCount)
            }
        }
        if bkr == KERN_SUCCESS {
            totalSeconds += Double(basicInfo.user_time.seconds) + Double(basicInfo.user_time.microseconds) / 1_000_000.0
            totalSeconds += Double(basicInfo.system_time.seconds) + Double(basicInfo.system_time.microseconds) / 1_000_000.0
        }

        return totalSeconds
    }
}
