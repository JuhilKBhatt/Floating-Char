# AGENTS.md

## Project Overview

**Floating-Char** is a macOS live desktop background application that converts photos, GIFs, and videos into real-time ASCII art rendered on the desktop wallpaper layer.

---

## Architecture & Technical Decisions

### 1. Stack & Module Layout (Swift + SwiftPM)
- Target **native macOS (macOS 14+, Swift 6)** with **zero external dependencies** unless strictly necessary.
- Structure the codebase via Swift Package Manager (`Package.swift`) so core logic builds and runs fast via `swift test` without spinning up GUI windows:
  - **`FloatingCharCore`**: Pure, deterministic domain logic — ASCII grid math, aspect-ratio fit/fill scaling, character ramps, luminance/color parameters, GIF frame-delay normalization, and playback throttling state machine (`PlaybackGovernor`).
  - **`FloatingCharMedia`**: Media decoding (`ImageIO` for static photos & animated GIFs; `AVFoundation` for hardware-decoded video frames) producing GPU-ready pixel buffers/textures with graceful error handling.
  - **`FloatingCharRenderer`**: Metal shader pipeline (`MTKView` + offscreen texture rendering for headless snapshot tests) and `CoreText` glyph-atlas generator.
  - **`FloatingCharApp`**: Thin macOS menu-bar shell (`LSUIElement`, `AppKit` desktop `NSWindow` controller per `NSScreen`, and `SwiftUI` settings popover).

### 2. GPU Rendering: Metal Glyph Atlas (Never Per-Frame CPU Text)
- **Do NOT render live ASCII via CPU `String` construction, `SwiftUI.Text`, `NSTextView`, or per-frame `CoreText` layout.** Laying out tens of thousands of characters on the CPU at 30–60 FPS causes unacceptable CPU usage and battery drain.
- **Pre-bake a Font Glyph Atlas**: Render the active monospace character ramp once into a 1D/2D `MTLTexture` using `CoreText` (rebuild only when font, cell metrics, or character ramp change).
- **Single-Pass Metal Shader**: Each grid cell samples its source frame region in a Metal shader, computes Rec. 709 luminance (`0.2126 R + 0.7152 G + 0.0722 B`) plus optional cell tint color, maps luminance to the glyph index, and samples the glyph atlas texture in a single draw call.
- **On-Demand Frame Driving**: Use a layer-hosted `CAMetalLayer` view (`DesktopMetalView`) calling `metalLayer.nextDrawable()` explicitly only when a new frame arrives or visual parameters change (avoid `MTKView.currentDrawable` when `isPaused = true`, which caches a stale drawable across draws):
  - **Static photos** render **exactly 1 frame** and sit at **0% idle CPU/GPU**.

### 3. Zero-Copy & Bounded-Memory Media Pipeline
- **Videos (`AVFoundation`)**: Decode on hardware media engines via `AVQueuePlayer` + `AVPlayerLooper` + `AVPlayerItemVideoOutput` (`CVPixelBuffer`), bridging directly to Metal via `CVMetalTextureCache` (zero CPU pixel copies).
- **Animated GIFs (`ImageIO`)**: Stream frames via `CGImageSource` into reusable `MTLTexture` ring/double buffers instead of decoding entire large GIFs into RAM upfront. Respect `kCGImagePropertyGIFUnclampedDelayTime` (clamping delays `< 0.02s` to `0.10s` per standard GIF timing convention).
- **Static Photos (`ImageIO`)**: Downsample/decode via `CGImageSource`, upload once to a Metal texture, draw once, and release transient CPU buffers.

### 4. Desktop Wallpaper Windowing (`AppKit`)
- Run as a menu-bar agent app (`LSUIElement = true`, no Dock icon clutter).
- Manage one borderless `NSWindow` per connected `NSScreen` (`NSApplication.didChangeScreenParametersNotification`):
  - `level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))` (above system wallpaper, behind Finder desktop icons).
  - `ignoresMouseEvents = true` (pass all clicks/drags through to Finder).
  - `collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]`.

### 5. Battery, Thermal & Occlusion Governor (`PlaybackGovernor`)
- Treat battery life as a hard architectural constraint:
  - **Static Media**: Stop all playback timers after rendering the initial frame.
  - **System Events**: Immediately pause decoding and rendering on display sleep (`NSWorkspace.screensDidSleepNotification`) and screen lock.
  - **Desktop Occlusion**: Poll on-screen window bounds at low frequency (e.g., 1 Hz via `CGWindowListCopyWindowInfo(.optionOnScreenOnly, ...)` — requires **no** Screen Recording permission) and pause per-display rendering whenever a fullscreen or maximized window covers `>= 95%` of that screen.
  - **Frame Rate & Low Power Mode**: Default playback cap of `24–30 FPS`; automatically throttle to `<= 15 FPS` (or pause if user-configured) when `ProcessInfo.processInfo.isLowPowerModeEnabled` is active.

---

## Core Engineering Guidelines

### 1. Clean, Minimal Code
- Favor simple, readable, idiomatic Swift over clever or deeply layered abstractions.
- Do not introduce speculative interfaces, unused configuration hooks, or dead code.
- Handle invalid, corrupt, zero-dimension, or unsupported media files gracefully with typed errors without crashing.

### 2. Allocation Discipline
- Reuse `CVMetalTextureCache`, `MTLTexture` buffers, and uniform structs inside playback loops — zero heap allocations on the per-frame hot path.

---

## Mandatory Testing Policy

- **Every new feature, pipeline stage, or bug fix MUST include automated tests** that verify the behavior. A feature is not complete without test coverage.
- Keep core ASCII conversion, grid sizing, character-ramp mapping, frame timing, and media decoding logic decoupled from `NSWindow` display state so they can be exercised via fast, deterministic unit and integration tests.
- Always run the full build and test suite and ensure **all tests pass** before considering a task done or pushing changes.

---

## Git & Repository Workflow (`main` ← `dev` ← `feature/*`)

- **Branch Hierarchy**:
  - **`main`**: Stable, release/milestone-ready branch. **Never commit directly to `main`.**
  - **`dev`**: Active integration branch. All work branches from `dev` and merges back into `dev`.
  - **`feature/<slug>`** (or `fix/<slug>`, `docs/<slug>`, `chore/<slug>`): Short-lived topic branches created off `dev` for every task, feature, or bug fix.
- **Automatic Branch & Merge Lifecycle** (agents must execute this automatically without waiting to be asked):
  1. **Start on a Feature Branch**: From an up-to-date `dev`, create a dedicated branch (`git checkout dev && git checkout -b feature/<slug>`).
  2. **Commit Atomically**: Make focused, well-described commits on the feature branch as logical units complete.
  3. **Verify Before Merging**: Run the full build and test suite and confirm **all tests pass** before merging.
  4. **Auto-Merge into `dev`**: Once verified, merge back into `dev` using a merge commit (`git checkout dev && git merge --no-ff feature/<slug>`), delete the merged local feature branch (`git branch -d feature/<slug>`), and push (`git push origin dev`).
  5. **Promote `dev` → `main` on Milestones**: When a milestone in `docs/JOURNAL.md` is completed (or when requested by the user) and all tests pass, merge `dev` into `main` (`git checkout main && git merge --no-ff dev && git push origin main && git checkout dev`).
- **Free to Use Git & Push**: Agents are authorized to run all standard git commands (`branch`, `checkout`, `add`, `commit`, `merge`, `push`) directly without asking for confirmation each time. Use `GIT_TERMINAL_PROMPT=0 git push` so non-interactive shells never hang if credentials aren't cached.
- **Safety Boundary**: Avoid destructive history operations (such as `git push --force` or `git reset --hard` on shared branches) unless explicitly requested by the user.
- **Secrets & Media Bloat**: Never commit secrets, credentials, signing certificates, or large unoptimized test videos unless explicitly intended as tracked test fixtures.

---

## Documentation & Shared Journal (`docs/`)

The `docs/` directory holds project documentation and a shared engineering journal so sessions never lose track of goals or past decisions:

- **Read First**: At the start of every session or multi-step task, read `docs/JOURNAL.md` (and `docs/README.md` as needed) to align with the north-star goals, current focus, and prior architectural decisions.
- **Update Before Finishing**: When completing a feature, milestone, or significant architectural decision, update `docs/JOURNAL.md` (check off milestones, refresh **Current Focus**, and prepend a brief dated entry to **Progress Log**).
- **Technical Documentation**: Store durable architecture, pipeline, and feature docs in `docs/` and keep `docs/README.md` indexed and up to date with code changes.

---

## Build, Run & Test Commands

```bash
# Build all modules and the macOS menu-bar executable
swift build

# Run the full automated test suite (Core, Renderer, Media, Shell)
swift test

# Launch the menu-bar desktop wallpaper app
swift run FloatingCharApp
```

### Repository Layout
```text
Package.swift                       # Swift 6 / macOS 14+ package manifest
Sources/
  FloatingCharCore/                 # Pure ASCII math, ramps, GIF timing, PlaybackGovernor
  FloatingCharRenderer/             # CoreText glyph atlas, ASCIIShader.metal, ASCIIRenderer
    Resources/ASCIIShader.metal     # Single-pass Rec. 709 glyph-atlas Metal shader
  FloatingCharMedia/                # StaticPhotoLoader, StreamingGIFDecoder, VideoFrameProvider
  FloatingCharShell/                # DesktopWindowController, SystemMonitor, AppSettingsStore, MenuBarView
  FloatingCharApp/                  # @main LSUIElement MenuBarExtra entrypoint
Tests/
  FloatingCharCoreTests/            # Deterministic unit tests
  FloatingCharRendererTests/        # Headless GPU offscreen render & atlas cache tests
  FloatingCharMediaTests/           # PNG/GIF/MOV fixture integration & error tests
  FloatingCharShellTests/           # Window spec, occlusion filter, persistence & coordinator tests
docs/                               # Shared engineering journal & architecture docs
```
