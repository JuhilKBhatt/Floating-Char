import CoreGraphics
import Foundation
import Metal
import simd

/// Self-contained GPU 3D turntable renderer for the **Honda CBR1000RR-R Fireblade SP** preset.
/// Builds a smooth-shaded, HRC tricolor procedural superbike mesh once on initialization
/// (`< 1 MB` vertex buffer) and renders cleanly into a reusable `768×432` offscreen texture
/// cleared to pure `#000000` black.
final class Fireblade3DRenderer {
    static let renderWidth = 768
    static let renderHeight = 432

    struct Vertex {
        var position: SIMD3<Float>
        var normal: SIMD3<Float>
        var color: SIMD3<Float>
        var emissive: Float
    }

    struct Uniforms {
        var modelViewProjection: simd_float4x4
        var modelMatrix: simd_float4x4
        var normalMatrix: simd_float4x4
        var cameraPos: SIMD4<Float>
    }

    private let device: MTLDevice
    private let pipelineState: MTLRenderPipelineState
    private let depthState: MTLDepthStencilState
    private let vertexBuffer: MTLBuffer
    private let vertexCount: Int
    private let colorTexture: MTLTexture
    private let depthTexture: MTLTexture
    private let renderPass: MTLRenderPassDescriptor

    init(device: MTLDevice, library: MTLLibrary) throws {
        self.device = device

        guard let vert = library.makeFunction(name: "firebladeVertex"),
              let frag = library.makeFunction(name: "firebladeFragment") else {
            throw RendererError.pipelineCreationFailed("Missing firebladeVertex/firebladeFragment")
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vert
        desc.fragmentFunction = frag
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        desc.depthAttachmentPixelFormat = .depth32Float

        let vDesc = MTLVertexDescriptor()
        // position: SIMD3<Float> at offset 0
        vDesc.attributes[0].format = .float3
        vDesc.attributes[0].offset = 0
        vDesc.attributes[0].bufferIndex = 0
        // normal: SIMD3<Float> at offset 16
        vDesc.attributes[1].format = .float3
        vDesc.attributes[1].offset = 16
        vDesc.attributes[1].bufferIndex = 0
        // color: SIMD3<Float> at offset 32
        vDesc.attributes[2].format = .float3
        vDesc.attributes[2].offset = 32
        vDesc.attributes[2].bufferIndex = 0
        // emissive: Float at offset 44
        vDesc.attributes[3].format = .float
        vDesc.attributes[3].offset = 44
        vDesc.attributes[3].bufferIndex = 0
        vDesc.layouts[0].stride = MemoryLayout<Vertex>.stride
        vDesc.layouts[0].stepFunction = .perVertex
        desc.vertexDescriptor = vDesc

        self.pipelineState = try device.makeRenderPipelineState(descriptor: desc)

        let dsDesc = MTLDepthStencilDescriptor()
        dsDesc.depthCompareFunction = .less
        dsDesc.isDepthWriteEnabled = true
        guard let ds = device.makeDepthStencilState(descriptor: dsDesc) else {
            throw RendererError.pipelineCreationFailed("Failed to create Fireblade depth stencil state")
        }
        self.depthState = ds

        let colorDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: Self.renderWidth,
            height: Self.renderHeight,
            mipmapped: false
        )
        colorDesc.usage = [.renderTarget, .shaderRead]
        colorDesc.storageMode = .private

        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float,
            width: Self.renderWidth,
            height: Self.renderHeight,
            mipmapped: false
        )
        depthDesc.usage = [.renderTarget]
        depthDesc.storageMode = .private

        guard let cTex = device.makeTexture(descriptor: colorDesc),
              let dTex = device.makeTexture(descriptor: depthDesc) else {
            throw RendererError.textureAllocationFailed
        }
        self.colorTexture = cTex
        self.depthTexture = dTex

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = cTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.depthAttachment.texture = dTex
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1.0
        self.renderPass = pass

        let mesh = Self.buildFirebladeMesh()
        self.vertexCount = mesh.count
        let byteLen = mesh.count * MemoryLayout<Vertex>.stride
        guard let vb = device.makeBuffer(bytes: mesh, length: byteLen, options: .storageModeShared) else {
            throw RendererError.textureAllocationFailed
        }
        self.vertexBuffer = vb
    }

    /// Encodes the spinning 3D Fireblade pass into `commandBuffer` and returns the reusable color texture.
    func encode(into commandBuffer: MTLCommandBuffer, time: Double) throws -> MTLTexture {
        let angle = Float(time * 0.65) // smooth ~9.67s full 360° turntable revolution
        let model = Self.rotationY(angle) * Self.translation(SIMD3<Float>(0, -0.48, 0))
        let normalMat = Self.rotationY(angle)

        let eye = SIMD3<Float>(0.0, 0.34, 3.65)
        let target = SIMD3<Float>(0.0, 0.04, 0.0)
        let view = Self.lookAt(eye: eye, center: target, up: SIMD3<Float>(0, 1, 0))
        let aspect = Float(Self.renderWidth) / Float(Self.renderHeight)
        let proj = Self.perspective(fovYRadians: 36.0 * .pi / 180.0, aspect: aspect, nearZ: 0.2, farZ: 20.0)

        var uniforms = Uniforms(
            modelViewProjection: proj * view * model,
            modelMatrix: model,
            normalMatrix: normalMat,
            cameraPos: SIMD4<Float>(eye, 1.0)
        )

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass) else {
            throw RendererError.commandBufferFailed
        }
        encoder.setRenderPipelineState(pipelineState)
        encoder.setDepthStencilState(depthState)
        encoder.setCullMode(.none)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
        encoder.endEncoding()
        return colorTexture
    }

    // MARK: - Honda CBR1000RR-R Fireblade SP Procedural Mesh Builder
    // Coordinate system: +X = front, -X = rear, +Y = up, +Z = right side, -Z = left side.
    // Ground rests at Y = 0.0, wheelbase ~1.455 units, total length ~2.10 units.

    private static func buildFirebladeMesh() -> [Vertex] {
        var verts: [Vertex] = []
        verts.reserveCapacity(14000)

        // Iconic HRC Tricolor SP livery colors
        let hrcRed = SIMD3<Float>(0.92, 0.11, 0.14)
        let hrcWhite = SIMD3<Float>(0.94, 0.95, 0.98)
        let hrcBlue = SIMD3<Float>(0.08, 0.28, 0.80)
        let ohlinsGold = SIMD3<Float>(0.94, 0.72, 0.16)
        let forgedGold = SIMD3<Float>(0.84, 0.65, 0.24)
        let aluSilver = SIMD3<Float>(0.76, 0.79, 0.84)
        let titanium = SIMD3<Float>(0.68, 0.65, 0.62)
        let rubber = SIMD3<Float>(0.24, 0.25, 0.28)
        let carbon = SIMD3<Float>(0.20, 0.21, 0.24)
        let seatPad = SIMD3<Float>(0.18, 0.19, 0.22)
        let engineDark = SIMD3<Float>(0.34, 0.36, 0.40)
        let windscreen = SIMD3<Float>(0.36, 0.46, 0.62)
        let ledWhite = SIMD3<Float>(0.95, 0.98, 1.00)
        let ledRed = SIMD3<Float>(1.00, 0.12, 0.18)

        let frontAxle = SIMD3<Float>(0.73, 0.315, 0)
        let rearAxle = SIMD3<Float>(-0.73, 0.315, 0)

        // ---- 1. Wheels, Fat Sportbike Tires, 5-Y-Spoke Rims & Brake Rotors ----
        addWheel(
            into: &verts,
            center: frontAxle,
            tireMajor: 0.250, tireMinor: 0.064,
            rimRadius: 0.198, rimWidth: 0.095,
            tireColor: rubber, rimColor: forgedGold, hubColor: aluSilver,
            rotorColor: aluSilver, caliperColor: ohlinsGold,
            dualRotors: true
        )
        addWheel(
            into: &verts,
            center: rearAxle,
            tireMajor: 0.238, tireMinor: 0.088,
            rimRadius: 0.186, rimWidth: 0.145,
            tireColor: rubber, rimColor: forgedGold, hubColor: aluSilver,
            rotorColor: aluSilver, caliperColor: ohlinsGold,
            dualRotors: false
        )

        // ---- 2. Inverted Öhlins Gold USD Front Forks, Triple Clamp, Clip-Ons & Fender ----
        for side: Float in [-1, 1] {
            let zFork = side * 0.102
            // Upper gold USD outer tube
            addCylinder(
                into: &verts,
                from: SIMD3<Float>(0.455, 0.865, zFork),
                to: SIMD3<Float>(0.625, 0.525, zFork),
                r0: 0.024, r1: 0.024, segments: 12, color: ohlinsGold
            )
            // Lower chrome/silver inner slider down to axle
            addCylinder(
                into: &verts,
                from: SIMD3<Float>(0.618, 0.538, zFork),
                to: SIMD3<Float>(0.730, 0.315, zFork),
                r0: 0.019, r1: 0.019, segments: 12, color: aluSilver
            )
            // Radial axle foot block
            addBox(
                into: &verts,
                center: SIMD3<Float>(0.725, 0.315, zFork),
                halfSize: SIMD3<Float>(0.028, 0.032, 0.018),
                color: carbon
            )
            // Clip-on handlebars
            addCylinder(
                into: &verts,
                from: SIMD3<Float>(0.430, 0.855, side * 0.105),
                to: SIMD3<Float>(0.365, 0.815, side * 0.295),
                r0: 0.013, r1: 0.014, segments: 10, color: carbon
            )
            // Side mirror stalk + aero mirror shell
            addCylinder(
                into: &verts,
                from: SIMD3<Float>(0.615, 0.925, side * 0.165),
                to: SIMD3<Float>(0.640, 1.025, side * 0.295),
                r0: 0.008, r1: 0.007, segments: 8, color: carbon
            )
            addBox(
                into: &verts,
                center: SIMD3<Float>(0.645, 1.032, side * 0.325),
                halfSize: SIMD3<Float>(0.022, 0.018, 0.048),
                color: hrcRed
            )
        }
        // Upper & lower triple clamps
        addBox(into: &verts, center: SIMD3<Float>(0.455, 0.865, 0), halfSize: SIMD3<Float>(0.042, 0.016, 0.122), color: aluSilver)
        addBox(into: &verts, center: SIMD3<Float>(0.530, 0.715, 0), halfSize: SIMD3<Float>(0.038, 0.016, 0.122), color: aluSilver)

        // Arched front fender (HRC Red) hugging front tire
        addArcShell(
            into: &verts,
            center: frontAxle,
            radius: 0.326,
            startAngle: 0.95, endAngle: 2.38,
            halfWidth: 0.068, thickness: 0.012,
            segments: 14, color: hrcRed
        )

        // ---- 3. Sculpted CBR1000RR-R Nose, Twin-Slit LED Headlights & Winglets ----
        // Aggressive forward nose cone (HRC Red)
        addLoftedTube(into: &verts, stations: [
            (0.955, 0.720, 0.055, 0.038, hrcRed),
            (0.860, 0.765, 0.140, 0.088, hrcRed),
            (0.735, 0.815, 0.188, 0.126, hrcRed),
            (0.585, 0.840, 0.212, 0.142, hrcRed),
            (0.455, 0.815, 0.215, 0.140, hrcWhite)
        ], radialSegments: 16)

        // Central ram-air intake duct (dark carbon)
        addBox(into: &verts, center: SIMD3<Float>(0.935, 0.715, 0), halfSize: SIMD3<Float>(0.032, 0.022, 0.040), color: carbon)

        // Iconic twin-slit cool-white LED headlights (emissive!)
        for side: Float in [-1, 1] {
            addBox(
                into: &verts,
                center: SIMD3<Float>(0.885, 0.752, side * 0.095),
                halfSize: SIMD3<Float>(0.038, 0.014, 0.056),
                color: ledWhite,
                emissive: 1.0
            )
            // Signature CBR1000RR-R MotoGP aerodynamic side fairing winglets (HRC Blue & Carbon)
            addBox(
                into: &verts,
                center: SIMD3<Float>(0.535, 0.680, side * 0.245),
                halfSize: SIMD3<Float>(0.155, 0.046, 0.038),
                color: hrcBlue
            )
            addBox(
                into: &verts,
                center: SIMD3<Float>(0.535, 0.680, side * 0.278),
                halfSize: SIMD3<Float>(0.140, 0.054, 0.008),
                color: hrcRed
            )
        }

        // Tinted double-bubble racing windscreen
        addLoftedTube(into: &verts, stations: [
            (0.810, 0.845, 0.105, 0.025, windscreen),
            (0.680, 0.945, 0.142, 0.032, windscreen),
            (0.545, 1.025, 0.148, 0.028, windscreen),
            (0.455, 1.045, 0.120, 0.018, windscreen)
        ], radialSegments: 14)

        // ---- 4. HRC Tricolor Side Fairings, Belly Pan & Sculpted Fuel Tank ----
        // Main upper/mid body fairing (smoothly sculpted Red -> White -> Blue tricolor)
        addLoftedTube(into: &verts, stations: [
            (0.600, 0.560, 0.185, 0.195, hrcRed),
            (0.415, 0.520, 0.212, 0.220, hrcRed),
            (0.225, 0.480, 0.205, 0.210, hrcWhite),
            (0.025, 0.460, 0.190, 0.192, hrcWhite),
            (-0.145, 0.465, 0.165, 0.162, hrcBlue)
        ], radialSegments: 18)

        // Iconic side HRC tricolor accent panels (White & Blue horizontal slashes + Red upper flank)
        for side: Float in [-1, 1] {
            addBox(into: &verts, center: SIMD3<Float>(0.275, 0.610, side * 0.214), halfSize: SIMD3<Float>(0.225, 0.055, 0.012), color: hrcWhite)
            addBox(into: &verts, center: SIMD3<Float>(0.260, 0.515, side * 0.212), halfSize: SIMD3<Float>(0.235, 0.052, 0.014), color: hrcBlue)
            addBox(into: &verts, center: SIMD3<Float>(0.340, 0.715, side * 0.210), halfSize: SIMD3<Float>(0.205, 0.058, 0.014), color: hrcRed)
        }

        // Deep HRC Metallic Blue lower race belly pan / oil catch
        addLoftedTube(into: &verts, stations: [
            (0.555, 0.305, 0.115, 0.068, hrcBlue),
            (0.320, 0.245, 0.160, 0.088, hrcBlue),
            (0.010, 0.225, 0.165, 0.086, hrcBlue),
            (-0.285, 0.245, 0.142, 0.068, carbon)
        ], radialSegments: 14)

        // Sculpted bulbous Fireblade fuel tank (HRC Red with White crest stripe)
        addLoftedTube(into: &verts, stations: [
            (0.415, 0.875, 0.145, 0.095, hrcRed),
            (0.245, 0.960, 0.195, 0.128, hrcRed),
            (0.055, 0.968, 0.192, 0.124, hrcRed),
            (-0.115, 0.895, 0.150, 0.092, hrcRed),
            (-0.235, 0.810, 0.120, 0.055, seatPad)
        ], radialSegments: 18)
        // White center tank stripe
        addBox(into: &verts, center: SIMD3<Float>(0.155, 1.072, 0), halfSize: SIMD3<Float>(0.215, 0.014, 0.048), color: hrcWhite)

        // ---- 5. Twin-Spar Aluminum Perimeter Frame, Inline-4 Engine & Rear Swingarm ----
        for side: Float in [-1, 1] {
            addCylinder(
                into: &verts,
                from: SIMD3<Float>(0.425, 0.810, side * 0.160),
                to: SIMD3<Float>(-0.245, 0.495, side * 0.172),
                r0: 0.028, r1: 0.036, segments: 8, color: aluSilver
            )
            // Braced aluminum rear swingarm extending to rear axle
            addCylinder(
                into: &verts,
                from: SIMD3<Float>(-0.215, 0.370, side * 0.135),
                to: SIMD3<Float>(-0.730, 0.315, side * 0.128),
                r0: 0.034, r1: 0.024, segments: 8, color: aluSilver
            )
            // Lower under-bracing truss
            addCylinder(
                into: &verts,
                from: SIMD3<Float>(-0.285, 0.315, side * 0.135),
                to: SIMD3<Float>(-0.620, 0.295, side * 0.128),
                r0: 0.016, r1: 0.014, segments: 8, color: aluSilver
            )
            // Engine clutch / stator circular covers
            addCylinder(
                into: &verts,
                from: SIMD3<Float>(-0.035, 0.395, side * 0.165),
                to: SIMD3<Float>(-0.035, 0.395, side * 0.215),
                r0: 0.088, r1: 0.078, segments: 14, color: engineDark
            )
            // Rearset footpeg bracket
            addBox(
                into: &verts,
                center: SIMD3<Float>(-0.340, 0.440, side * 0.195),
                halfSize: SIMD3<Float>(0.055, 0.024, 0.014),
                color: aluSilver
            )
        }
        // Inline-4 engine block & Öhlins rear monoshock coil
        addBox(into: &verts, center: SIMD3<Float>(0.075, 0.470, 0), halfSize: SIMD3<Float>(0.165, 0.145, 0.155), color: engineDark)
        addCylinder(
            into: &verts,
            from: SIMD3<Float>(-0.265, 0.625, 0),
            to: SIMD3<Float>(-0.425, 0.370, 0),
            r0: 0.034, r1: 0.034, segments: 12, color: ohlinsGold
        )

        // ---- 6. Rider Seat, Sharp Upswept Fireblade Race Tail & Emissive Ruby Tail Light ----
        addBox(into: &verts, center: SIMD3<Float>(-0.320, 0.775, 0), halfSize: SIMD3<Float>(0.175, 0.028, 0.118), color: seatPad)
        addLoftedTube(into: &verts, stations: [
            (-0.415, 0.775, 0.132, 0.056, hrcRed),
            (-0.560, 0.855, 0.142, 0.076, hrcRed),
            (-0.715, 0.940, 0.118, 0.068, hrcWhite),
            (-0.875, 1.005, 0.078, 0.044, hrcRed),
            (-0.985, 1.032, 0.042, 0.024, hrcRed)
        ], radialSegments: 14)

        // Rear emissive ruby-red LED tail light strip
        addBox(
            into: &verts,
            center: SIMD3<Float>(-0.980, 1.028, 0),
            halfSize: SIMD3<Float>(0.020, 0.018, 0.048),
            color: ledRed,
            emissive: 1.0
        )
        // Minimalist rear tail tidy / license bracket
        addCylinder(
            into: &verts,
            from: SIMD3<Float>(-0.815, 0.925, 0),
            to: SIMD3<Float>(-0.960, 0.735, 0),
            r0: 0.014, r1: 0.012, segments: 8, color: carbon
        )

        // ---- 7. High-Sweep Akrapovič-Style Titanium Exhaust (Right Side, +Z) ----
        // Mid-pipe sweeping up from belly pan
        addCylinder(
            into: &verts,
            from: SIMD3<Float>(-0.220, 0.255, 0.135),
            to: SIMD3<Float>(-0.460, 0.420, 0.185),
            r0: 0.028, r1: 0.032, segments: 12, color: titanium
        )
        // Brushed titanium main muffler canister
        addCylinder(
            into: &verts,
            from: SIMD3<Float>(-0.455, 0.420, 0.195),
            to: SIMD3<Float>(-0.860, 0.655, 0.212),
            r0: 0.046, r1: 0.056, segments: 16, color: titanium
        )
        // Carbon slash-cut exhaust end-cap
        addCylinder(
            into: &verts,
            from: SIMD3<Float>(-0.855, 0.652, 0.212),
            to: SIMD3<Float>(-0.935, 0.696, 0.214),
            r0: 0.054, r1: 0.040, segments: 16, color: carbon
        )

        // Rear hugger fender
        addArcShell(
            into: &verts,
            center: rearAxle,
            radius: 0.340,
            startAngle: 0.55, endAngle: 1.85,
            halfWidth: 0.095, thickness: 0.010,
            segments: 12, color: carbon
        )

        return verts
    }

    // MARK: - Mesh Primitives

    private static func pushTri(
        _ out: inout [Vertex],
        _ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>,
        na: SIMD3<Float>, nb: SIMD3<Float>, nc: SIMD3<Float>,
        color: SIMD3<Float>, emissive: Float = 0
    ) {
        out.append(Vertex(position: a, normal: simd_normalize(na), color: color, emissive: emissive))
        out.append(Vertex(position: b, normal: simd_normalize(nb), color: color, emissive: emissive))
        out.append(Vertex(position: c, normal: simd_normalize(nc), color: color, emissive: emissive))
    }

    private static func pushQuad(
        _ out: inout [Vertex],
        _ p0: SIMD3<Float>, _ p1: SIMD3<Float>, _ p2: SIMD3<Float>, _ p3: SIMD3<Float>,
        n0: SIMD3<Float>, n1: SIMD3<Float>, n2: SIMD3<Float>, n3: SIMD3<Float>,
        color: SIMD3<Float>, emissive: Float = 0
    ) {
        pushTri(&out, p0, p1, p2, na: n0, nb: n1, nc: n2, color: color, emissive: emissive)
        pushTri(&out, p0, p2, p3, na: n0, nb: n2, nc: n3, color: color, emissive: emissive)
    }

    private static func addWheel(
        into out: inout [Vertex],
        center: SIMD3<Float>,
        tireMajor: Float, tireMinor: Float,
        rimRadius: Float, rimWidth: Float,
        tireColor: SIMD3<Float>, rimColor: SIMD3<Float>, hubColor: SIMD3<Float>,
        rotorColor: SIMD3<Float>, caliperColor: SIMD3<Float>,
        dualRotors: Bool
    ) {
        // Fat torus tire around Z axis
        let majorSegs = 28
        let minorSegs = 12
        for i in 0..<majorSegs {
            let u0 = Float(i) / Float(majorSegs) * 2 * .pi
            let u1 = Float(i + 1) / Float(majorSegs) * 2 * .pi
            for j in 0..<minorSegs {
                let v0 = Float(j) / Float(minorSegs) * 2 * .pi
                let v1 = Float(j + 1) / Float(minorSegs) * 2 * .pi
                let p00 = torusPoint(center, tireMajor, tireMinor, u0, v0)
                let p10 = torusPoint(center, tireMajor, tireMinor, u1, v0)
                let p11 = torusPoint(center, tireMajor, tireMinor, u1, v1)
                let p01 = torusPoint(center, tireMajor, tireMinor, u0, v1)
                pushQuad(
                    &out, p00.p, p10.p, p11.p, p01.p,
                    n0: p00.n, n1: p10.n, n2: p11.n, n3: p01.n,
                    color: tireColor
                )
            }
        }

        // Hollow forged rim ring (thin torus lip so 5-Y-spokes & dark interior read unmistakably!)
        let rimMajorSegs = 24
        let rimMinorSegs = 8
        let lipMinor: Float = 0.016
        for i in 0..<rimMajorSegs {
            let u0 = Float(i) / Float(rimMajorSegs) * 2 * .pi
            let u1 = Float(i + 1) / Float(rimMajorSegs) * 2 * .pi
            for j in 0..<rimMinorSegs {
                let v0 = Float(j) / Float(rimMinorSegs) * 2 * .pi
                let v1 = Float(j + 1) / Float(rimMinorSegs) * 2 * .pi
                let p00 = torusPoint(center, rimRadius, lipMinor, u0, v0)
                let p10 = torusPoint(center, rimRadius, lipMinor, u1, v0)
                let p11 = torusPoint(center, rimRadius, lipMinor, u1, v1)
                let p01 = torusPoint(center, rimRadius, lipMinor, u0, v1)
                pushQuad(
                    &out, p00.p, p10.p, p11.p, p01.p,
                    n0: p00.n, n1: p10.n, n2: p11.n, n3: p01.n,
                    color: rimColor
                )
            }
        }
        // Subtle open outer rim band (no solid end caps blocking spokes!)
        addHollowCylinder(
            into: &out,
            center: center,
            radius: rimRadius,
            halfWidth: rimWidth * 0.45,
            segments: 24,
            color: rimColor
        )
        // Center axle hub
        addCylinder(
            into: &out,
            from: center + SIMD3<Float>(0, 0, -rimWidth * 0.58),
            to: center + SIMD3<Float>(0, 0, rimWidth * 0.58),
            r0: 0.044, r1: 0.044, segments: 14, color: hubColor
        )

        // 5 Y-spokes radiating from hub to rim (clearly visible through the hollow wheel!)
        for s in 0..<5 {
            let baseAngle = Float(s) / 5.0 * 2 * .pi
            for branch: Float in [-0.20, 0.20] {
                let pStart = center + SIMD3<Float>(cos(baseAngle) * 0.038, sin(baseAngle) * 0.038, 0)
                let pEnd = center + SIMD3<Float>(cos(baseAngle + branch) * (rimRadius - 0.008), sin(baseAngle + branch) * (rimRadius - 0.008), 0)
                addCylinder(into: &out, from: pStart, to: pEnd, r0: 0.013, r1: 0.011, segments: 6, color: rimColor)
            }
        }

        // Open brake rotor ring (hollow band so spokes show cleanly behind!) + Brembo-style gold calipers
        let rotorSides: [Float] = dualRotors ? [-1, 1] : [1]
        let rotorRadius: Float = dualRotors ? 0.152 : 0.118
        for side in rotorSides {
            let zR = side * (rimWidth * 0.45 + 0.012)
            addFlatRing(
                into: &out,
                center: center + SIMD3<Float>(0, 0, zR),
                innerRadius: rotorRadius * 0.72,
                outerRadius: rotorRadius,
                segments: 24,
                color: rotorColor
            )
            addBox(
                into: &out,
                center: center + SIMD3<Float>(-rotorRadius * 0.72, rotorRadius * 0.48, zR + side * 0.010),
                halfSize: SIMD3<Float>(0.028, 0.036, 0.014),
                color: caliperColor
            )
        }
    }

    private static func torusPoint(_ c: SIMD3<Float>, _ R: Float, _ r: Float, _ u: Float, _ v: Float) -> (p: SIMD3<Float>, n: SIMD3<Float>) {
        let cu = cos(u), su = sin(u)
        let cv = cos(v), sv = sin(v)
        let radial = R + r * cv
        let p = c + SIMD3<Float>(radial * cu, radial * su, r * sv)
        let n = SIMD3<Float>(cv * cu, cv * su, sv)
        return (p, n)
    }

    private static func addHollowCylinder(
        into out: inout [Vertex],
        center c: SIMD3<Float>,
        radius: Float,
        halfWidth: Float,
        segments: Int,
        color: SIMD3<Float>
    ) {
        for i in 0..<segments {
            let t0 = Float(i) / Float(segments) * 2 * .pi
            let t1 = Float(i + 1) / Float(segments) * 2 * .pi
            let n0 = SIMD3<Float>(cos(t0), sin(t0), 0)
            let n1 = SIMD3<Float>(cos(t1), sin(t1), 0)
            let p0 = c + n0 * radius + SIMD3<Float>(0, 0, -halfWidth)
            let p1 = c + n1 * radius + SIMD3<Float>(0, 0, -halfWidth)
            let p2 = c + n1 * radius + SIMD3<Float>(0, 0,  halfWidth)
            let p3 = c + n0 * radius + SIMD3<Float>(0, 0,  halfWidth)
            pushQuad(&out, p0, p1, p2, p3, n0: n0, n1: n1, n2: n1, n3: n0, color: color)
        }
    }

    private static func addFlatRing(
        into out: inout [Vertex],
        center c: SIMD3<Float>,
        innerRadius: Float,
        outerRadius: Float,
        segments: Int,
        color: SIMD3<Float>
    ) {
        let n = SIMD3<Float>(0, 0, 1)
        for i in 0..<segments {
            let t0 = Float(i) / Float(segments) * 2 * .pi
            let t1 = Float(i + 1) / Float(segments) * 2 * .pi
            let d0 = SIMD3<Float>(cos(t0), sin(t0), 0)
            let d1 = SIMD3<Float>(cos(t1), sin(t1), 0)
            pushQuad(
                &out,
                c + d0 * innerRadius,
                c + d0 * outerRadius,
                c + d1 * outerRadius,
                c + d1 * innerRadius,
                n0: n, n1: n, n2: n, n3: n,
                color: color
            )
        }
    }

    private static func addCylinder(
        into out: inout [Vertex],
        from a: SIMD3<Float>, to b: SIMD3<Float>,
        r0: Float, r1: Float, segments: Int,
        color: SIMD3<Float>, emissive: Float = 0
    ) {
        let axis = b - a
        let len = simd_length(axis)
        guard len > 1e-5 else { return }
        let dir = axis / len
        let helper: SIMD3<Float> = abs(dir.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
        let right = simd_normalize(simd_cross(dir, helper))
        let up = simd_normalize(simd_cross(right, dir))

        for i in 0..<segments {
            let t0 = Float(i) / Float(segments) * 2 * .pi
            let t1 = Float(i + 1) / Float(segments) * 2 * .pi
            let n0 = right * cos(t0) + up * sin(t0)
            let n1 = right * cos(t1) + up * sin(t1)
            let p0 = a + n0 * r0
            let p1 = a + n1 * r0
            let p2 = b + n1 * r1
            let p3 = b + n0 * r1
            pushQuad(&out, p0, p1, p2, p3, n0: n0, n1: n1, n2: n1, n3: n0, color: color, emissive: emissive)
            // End caps
            pushTri(&out, a, p1, p0, na: -dir, nb: -dir, nc: -dir, color: color, emissive: emissive)
            pushTri(&out, b, p3, p2, na: dir, nb: dir, nc: dir, color: color, emissive: emissive)
        }
    }

    private static func addBox(
        into out: inout [Vertex],
        center c: SIMD3<Float>, halfSize h: SIMD3<Float>,
        color: SIMD3<Float>, emissive: Float = 0
    ) {
        let p = [
            c + SIMD3<Float>(-h.x, -h.y, -h.z),
            c + SIMD3<Float>( h.x, -h.y, -h.z),
            c + SIMD3<Float>( h.x,  h.y, -h.z),
            c + SIMD3<Float>(-h.x,  h.y, -h.z),
            c + SIMD3<Float>(-h.x, -h.y,  h.z),
            c + SIMD3<Float>( h.x, -h.y,  h.z),
            c + SIMD3<Float>( h.x,  h.y,  h.z),
            c + SIMD3<Float>(-h.x,  h.y,  h.z)
        ]
        let faces: [(Int, Int, Int, Int, SIMD3<Float>)] = [
            (4, 5, 6, 7, SIMD3( 0,  0,  1)),
            (1, 0, 3, 2, SIMD3( 0,  0, -1)),
            (5, 1, 2, 6, SIMD3( 1,  0,  0)),
            (0, 4, 7, 3, SIMD3(-1,  0,  0)),
            (7, 6, 2, 3, SIMD3( 0,  1,  0)),
            (0, 1, 5, 4, SIMD3( 0, -1,  0))
        ]
        for f in faces {
            pushQuad(&out, p[f.0], p[f.1], p[f.2], p[f.3], n0: f.4, n1: f.4, n2: f.4, n3: f.4, color: color, emissive: emissive)
        }
    }

    private static func addLoftedTube(
        into out: inout [Vertex],
        stations: [(x: Float, y: Float, halfZ: Float, halfY: Float, color: SIMD3<Float>)],
        radialSegments: Int
    ) {
        guard stations.count >= 2 else { return }
        for s in 0..<(stations.count - 1) {
            let a = stations[s]
            let b = stations[s + 1]
            for i in 0..<radialSegments {
                let t0 = Float(i) / Float(radialSegments) * 2 * .pi
                let t1 = Float(i + 1) / Float(radialSegments) * 2 * .pi
                let c0 = cos(t0), s0 = sin(t0)
                let c1 = cos(t1), s1 = sin(t1)
                let p0 = SIMD3<Float>(a.x, a.y + s0 * a.halfY, c0 * a.halfZ)
                let p1 = SIMD3<Float>(a.x, a.y + s1 * a.halfY, c1 * a.halfZ)
                let p2 = SIMD3<Float>(b.x, b.y + s1 * b.halfY, c1 * b.halfZ)
                let p3 = SIMD3<Float>(b.x, b.y + s0 * b.halfY, c0 * b.halfZ)
                let n0 = simd_normalize(SIMD3<Float>(0.15 * (a.x > 0 ? 1 : -1), s0 / max(a.halfY, 0.01), c0 / max(a.halfZ, 0.01)))
                let n1 = simd_normalize(SIMD3<Float>(0.15 * (a.x > 0 ? 1 : -1), s1 / max(a.halfY, 0.01), c1 / max(a.halfZ, 0.01)))
                let n2 = simd_normalize(SIMD3<Float>(0.15 * (b.x > 0 ? 1 : -1), s1 / max(b.halfY, 0.01), c1 / max(b.halfZ, 0.01)))
                let n3 = simd_normalize(SIMD3<Float>(0.15 * (b.x > 0 ? 1 : -1), s0 / max(b.halfY, 0.01), c0 / max(b.halfZ, 0.01)))
                pushQuad(&out, p0, p1, p2, p3, n0: n0, n1: n1, n2: n2, n3: n3, color: a.color)
            }
        }
        // Cap front and rear ends
        let front = stations[0]
        let fc = SIMD3<Float>(front.x, front.y, 0)
        for i in 0..<radialSegments {
            let t0 = Float(i) / Float(radialSegments) * 2 * .pi
            let t1 = Float(i + 1) / Float(radialSegments) * 2 * .pi
            let p0 = SIMD3<Float>(front.x, front.y + sin(t0) * front.halfY, cos(t0) * front.halfZ)
            let p1 = SIMD3<Float>(front.x, front.y + sin(t1) * front.halfY, cos(t1) * front.halfZ)
            pushTri(&out, fc, p0, p1, na: SIMD3(1, 0, 0), nb: SIMD3(1, 0, 0), nc: SIMD3(1, 0, 0), color: front.color)
        }
        let back = stations[stations.count - 1]
        let bc = SIMD3<Float>(back.x, back.y, 0)
        for i in 0..<radialSegments {
            let t0 = Float(i) / Float(radialSegments) * 2 * .pi
            let t1 = Float(i + 1) / Float(radialSegments) * 2 * .pi
            let p0 = SIMD3<Float>(back.x, back.y + sin(t0) * back.halfY, cos(t0) * back.halfZ)
            let p1 = SIMD3<Float>(back.x, back.y + sin(t1) * back.halfY, cos(t1) * back.halfZ)
            pushTri(&out, bc, p1, p0, na: SIMD3(-1, 0, 0), nb: SIMD3(-1, 0, 0), nc: SIMD3(-1, 0, 0), color: back.color)
        }
    }

    private static func addArcShell(
        into out: inout [Vertex],
        center: SIMD3<Float>,
        radius: Float,
        startAngle: Float, endAngle: Float,
        halfWidth: Float, thickness: Float,
        segments: Int,
        color: SIMD3<Float>
    ) {
        for i in 0..<segments {
            let a0 = startAngle + (endAngle - startAngle) * (Float(i) / Float(segments))
            let a1 = startAngle + (endAngle - startAngle) * (Float(i + 1) / Float(segments))
            let d0 = SIMD3<Float>(cos(a0), sin(a0), 0)
            let d1 = SIMD3<Float>(cos(a1), sin(a1), 0)
            let rOut = radius + thickness
            let p0 = center + d0 * rOut + SIMD3<Float>(0, 0, -halfWidth)
            let p1 = center + d1 * rOut + SIMD3<Float>(0, 0, -halfWidth)
            let p2 = center + d1 * rOut + SIMD3<Float>(0, 0,  halfWidth)
            let p3 = center + d0 * rOut + SIMD3<Float>(0, 0,  halfWidth)
            pushQuad(&out, p0, p1, p2, p3, n0: d0, n1: d1, n2: d1, n3: d0, color: color)
        }
    }

    // MARK: - Matrix Helpers

    private static func rotationY(_ rad: Float) -> simd_float4x4 {
        let c = cos(rad), s = sin(rad)
        return simd_float4x4(columns: (
            SIMD4(c, 0, -s, 0),
            SIMD4(0, 1,  0, 0),
            SIMD4(s, 0,  c, 0),
            SIMD4(0, 0,  0, 1)
        ))
    }

    private static func translation(_ t: SIMD3<Float>) -> simd_float4x4 {
        return simd_float4x4(columns: (
            SIMD4(1, 0, 0, 0),
            SIMD4(0, 1, 0, 0),
            SIMD4(0, 0, 1, 0),
            SIMD4(t.x, t.y, t.z, 1)
        ))
    }

    private static func perspective(fovYRadians: Float, aspect: Float, nearZ: Float, farZ: Float) -> simd_float4x4 {
        let ys = 1.0 / tan(fovYRadians * 0.5)
        let xs = ys / aspect
        let zs = farZ / (nearZ - farZ)
        return simd_float4x4(columns: (
            SIMD4(xs, 0, 0, 0),
            SIMD4(0, ys, 0, 0),
            SIMD4(0, 0, zs, -1),
            SIMD4(0, 0, zs * nearZ, 0)
        ))
    }

    private static func lookAt(eye: SIMD3<Float>, center: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let z = simd_normalize(eye - center)
        let x = simd_normalize(simd_cross(up, z))
        let y = simd_cross(z, x)
        return simd_float4x4(columns: (
            SIMD4(x.x, y.x, z.x, 0),
            SIMD4(x.y, y.y, z.y, 0),
            SIMD4(x.z, y.z, z.z, 0),
            SIMD4(-simd_dot(x, eye), -simd_dot(y, eye), -simd_dot(z, eye), 1)
        ))
    }
}
