# Floating-Char — Feature List, Architecture & Roadmap

> Target platform: **macOS 14+ (Swift 6, SwiftPM, zero external dependencies)**  
> Core principle: **GPU glyph-atlas rendering + zero-copy media decoding + smart power/occlusion throttling**

---

## 1. Feature List

### MVP (v1.0)

- **Media Sources**
  - **Static photos**: PNG, JPEG, HEIC, WebP, TIFF, and AVIF via `ImageIO` (up to `4096 px`, 16-bit float Display P3 `.rgba16Float`, rendered exactly 1 frame, then idle at 0% CPU/GPU).
  - **Animated GIFs**: Immediately displays frame 0 via `GIFDecodeActor` / `CGImageSource` (3-slot Display P3 ring buffer; respects `kCGImagePropertyGIFUnclampedDelayTime`, clamping delays `< 0.02s` to `0.10s`), then pre-encodes into a GPU-private `RAMFrameBank` so `CGImageSource` shuts down during replay.
  - **Local videos**: Pre-encodes MP4 and MOV into compact GPU-private NV12 (`1.5 B/px`) `type2DArray` `RAMFrameBank` textures via `AVAssetReader` + batched Metal blits (`MediaPreEncoder` + `RAMFrameBankPlanner`, default `48 MB` / max `64 MB` budget so total process footprint stays `< 200 MB`) and shuts down `AVPlayer`/`VTDecoderXPCService` completely during replay. When budget is `0` or media exceeds budget, falls back to hardware-decoded `AVFoundation` (`AVPlayer` + zero-tolerance seek + `CVMetalTextureCache`, using `.bgra8Unorm` for 8-bit sources and `.rgba16Float` for HDR/deep-color).
  - **Graceful error handling**: Typed errors for missing, corrupt, zero-dimension, or unsupported media files without crashing.

- **ASCII Visual Engine (v1.4 Two-Pass Low-Energy HD 10-Bit/16-Bit)**
  - **Subject-Only & Background-Only ASCII masking (v1.7.0)**: Native Neural Engine `Vision` (`VNGenerateForegroundInstanceMaskRequest` with automatic saliency fallback) renders crisp ASCII only on the subject or background across photos, GIFs, and videos while keeping the opposite region smooth original media.
  - **Two-pass Metal pipeline**: Pass 1 (`asciiCellCompute`) computes 2×2 box filtering, 4-neighbor sharpness, perceptual luminance curve, glyph index, foreground color, and ambient underlay once per cell into LRU-cached `.private` `.rgba16Float` grids. Pass 2 (`asciiFragment`) composites mipmapped glyph slices using FP16 color math with early exit on unlit pixels and TBDR `loadAction = .dontCare`.
  - **Mipmapped 2D-array glyph atlas**: `64×128` per-glyph slices (`r8Unorm`, 7 mip levels, LRU-cached by ramp + font so resizing never rebuilds glyphs).
  - **Character ramps & fonts**: Built-in presets (`Dense`, `Standard`, `Minimal`, `Blocks`, `Custom`) and monospace font picker (`Menlo`, `SF Mono`, `Monaco`, `Courier New`, `Andale Mono`).
  - **Color depth & modes**: `10-Bit P3` (`.bgr10a2Unorm`, default), `16-Bit HDR` (`.rgba16Float` Extended P3), and `8-Bit sRGB`; modes for `Full Color` (default, per-pixel HD color + stroke-brightness lift), `Palette` (7 smooth 4-stop gradients), `Tinted`, `Monochrome`, and `Inverted`.
  - **HD detail & tone controls**: Retina-aware density presets (`Ultra HD`, `HD`, `Balanced`, `Retro`), `Sharpness`, `Vibrancy (Saturation)`, `Ambient Underlay`, `Brightness`, `Contrast`, `Gamma`, and `Fit` / `Fill` scaling.

- **Desktop Wallpaper Engine**
  - **Automatic & manual multi-display**: `Automatic` mirrors live ASCII across all connected displays (including hot-plugged monitors); `Manual` lets users select exact screens ON/OFF by stable hardware UUID (`CGDisplayCreateUUIDFromDisplayID`), tearing down windows on unselected screens to reveal the native macOS wallpaper at 0% GPU cost.
  - **Multi-display wallpaper modes**: `Mirror` (shared wallpaper on all enabled displays), `Span` (one continuous wallpaper overlapped across the physical multi-display layout via normalized `ViewportRegion` UV slicing), and `Per Display` (independent photo/GIF/video sessions per monitor).
  - **120 Hz ProMotion & instant replay**: Frame driver uses `NSScreen.displayLink` (`CAFrameRateRange` up to `120 Hz`, default `30 Hz`) paced strictly to `min(effectiveFPS, sourceNativeFPS)`; RAM-baked and live videos replay instantaneously with manual Replay support.
  - **Settings & telemetry**: Dedicated **Settings** tab showing live CPU%, physical memory (MB), Metal GPU ms/frame, live FPS, version number (`1.6.0`), **RAM Replay Cache** budget picker (`Off / 24M / 32M / 48M / 64M`), **Launch at Login**, **Sync Lock Screen & Startup** (with `Sync Now`), and refresh-rate / reset controls, paired with a custom vector `BrandLogo` menu bar icon.
  - **Lock Screen & Startup wallpaper sync**: Automatically renders Display P3 ASCII snapshot PNGs (rotated filenames, original wallpaper backup/restore) and applies them via `NSWorkspace.setDesktopImageURL` so the wallpaper stays visible on the macOS Lock Screen and during system startup.
  - **Per-display desktop windows**: One borderless `NSWindow` per active `NSScreen` at `CGWindowLevelForKey(.desktopWindow) + 1` (above system wallpaper / `WallpaperAgent`, strictly below Finder desktop icons).
  - **Click-through & Space pinning**: `ignoresMouseEvents = true` and `collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]`.
  - **Dynamic display topology**: Handles hot-plug, unplug, resolution changes, and Retina scale updates via `NSApplication.didChangeScreenParametersNotification`.
  - **Non-blocking on-demand rendering**: Layer-hosted `DesktopMetalView` (`CAMetalLayer.nextDrawable()`, triple-buffered) with `maxInFlightFrames = 3` GPU coalescing so rapid slider drags update smoothly with zero stalls.

- **Battery & Performance Governor (`PlaybackGovernor`)**
  - **Frame-rate capping**: Default `30 FPS` playback ceiling (configurable `1...120 Hz`) paced strictly to source native FPS; zero timers for static photos.
  - **System sleep & lock**: Immediately pauses decoding and rendering on display sleep (`NSWorkspace.screensDidSleepNotification`) and screen lock.
  - **Per-display occlusion detection**: Low-frequency (`2.0s` interval, `0.5s` tolerance) window bounds check via `CGWindowListCopyWindowInfo(.optionOnScreenOnly, ...)` (no Screen Recording permission required); automatically suspended when idle (static photo, paused, asleep, or locked) and pauses any display where a fullscreen or maximized window covers `>= 95%` of the screen.
  - **Low Power Mode**: Automatically throttles to `<= 15 FPS` (or pauses when user-configured) when `ProcessInfo.processInfo.isLowPowerModeEnabled` is active.

- **Menu Bar App Shell**
  - **Menu-bar-only agent**: `LSUIElement = true` with no Dock icon clutter.
  - **Settings popover (`SwiftUI`)**: Media file picker, quick pause/resume toggle, visual preset controls (ramp, cell density, color mode, tone, fit/fill, FPS cap), and status indicator.
  - **Persistence**: `UserDefaults` for visual and playback settings plus security-scoped bookmarks for selected media files across app relaunches.

### Post-v1 Enhancements (Future)

- **Per-display media assignments**: Independent photo/GIF/video and style settings per monitor.
- **Launch at Login**: Native `SMAppService` integration.
- **Preset library & custom font picker**: Save/load named ASCII style presets and choose installed monospace fonts.
- **Drag-and-drop & playlist mode**: Drop media onto the menu bar icon and cycle through a folder/playlist on a timer.
- **Distribution**: Notarized `.dmg` installer and Homebrew Cask formula.

---

## 2. High-Level Architecture Diagram

```mermaid
flowchart TD
    subgraph App["FloatingCharApp (Menu Bar Shell and AppKit)"]
        UI["SwiftUI MenuBarExtra Popover (Media, Style, Pause)"]
        Prefs["Preferences Store (UserDefaults and Bookmarks)"]
        WinCtrl["DesktopWindowController (Per-NSScreen Desktop NSWindow)"]
        SysEvents["System Event Listeners (Sleep, Lock, Low Power, 1 Hz Occlusion)"]
    end

    subgraph Core["FloatingCharCore (Pure Deterministic Logic)"]
        GridMath["ASCII Grid and Fit/Fill Aspect-Ratio Math"]
        RampCfg["Character Ramp and Color Uniform Config"]
        GifTiming["GIF Frame-Delay Normalizer"]
        Governor["PlaybackGovernor (Pause and FPS Cap State Machine)"]
    end

    subgraph Media["FloatingCharMedia (Bounded-Memory Decoders)"]
        PhotoDec["ImageIO Photo Loader (Static Downsample)"]
        GifDec["Streaming ImageIO GIF Decoder (MTLTexture Ring Buffer)"]
        VideoDec["AVFoundation Player and Looper (CVMetalTextureCache Zero-Copy)"]
    end

    subgraph Renderer["FloatingCharRenderer (Metal GPU Pipeline)"]
        Atlas["CoreText Pre-Baked Glyph Atlas Texture"]
        Shader["Single-Pass Metal Shader (Rec. 709 Luma to Glyph)"]
        MTKDriver["On-Demand MTKView Driver (isPaused = true)"]
        Headless["Headless Offscreen Renderer (Snapshot Tests)"]
    end

    UI -->|"Selected Media URL"| Media
    UI -->|"User Settings"| Prefs
    Prefs -->|"Config Updates"| RampCfg
    Prefs -->|"Scale and Density"| GridMath
    UI -->|"Manual Pause / FPS Cap"| Governor

    SysEvents -->|"Sleep, Lock, Occlusion, Low Power"| Governor
    Governor -->|"Pause / Resume / FPS Cap"| VideoDec
    Governor -->|"Pause / Resume / FPS Cap"| GifDec
    Governor -->|"Render Enable / Gate"| MTKDriver

    GifTiming -->|"Clamped Frame Delays"| GifDec
    PhotoDec -->|"Static MTLTexture (1 Draw)"| Shader
    GifDec -->|"Streamed MTLTexture Frame"| Shader
    VideoDec -->|"Zero-Copy CVPixelBuffer Texture"| Shader

    GridMath -->|"Grid Dimensions and UV Bounds"| Shader
    RampCfg -->|"Uniforms and Ramp Change"| Atlas
    RampCfg -->|"Tint, Contrast, Gamma, Invert"| Shader

    Atlas -->|"Glyph Atlas MTLTexture"| Shader
    Shader --> MTKDriver
    Shader --> Headless
    MTKDriver -->|"Attach per Screen"| WinCtrl
```

### Module Responsibilities & Testability

| Module | Key Frameworks | Responsibility | Test Strategy |
| :--- | :--- | :--- | :--- |
| **`FloatingCharCore`** | `Foundation`, `CoreGraphics` | Pure ASCII grid math, Fit/Fill scaling, character ramps, color/tone uniforms, GIF frame-delay normalization, `RAMFrameBankPlanner` byte-budget sizing, and `PlaybackGovernor` state machine. | Fast, deterministic unit tests via `swift test` with zero GUI dependencies. |
| **`FloatingCharMedia`** | `ImageIO`, `AVFoundation`, `CoreVideo`, `Metal` | Static photo downsampling, GPU-private `RAMFrameBank` pre-encoding (`MediaPreEncoder`), streaming GIF decoding fallback, hardware video looping with 8-bit `BGRA`/`rgba16Float` `CVMetalTextureCache`, and typed errors. | Integration tests with small generated PNG/GIF/MOV fixtures plus corrupt/unsupported file error tests. |
| **`FloatingCharRenderer`** | `Metal`, `CoreText` | Pre-baked mipmapped 2D-array monospace glyph atlas generation, two-pass `asciiCellCompute` + FP16 `asciiFragment` Metal shader, and headless offscreen texture renderer. | Headless GPU snapshot/pixel tests verifying monochrome, full-color, invert, 10-bit/16-bit, span slicing, and ramp mapping outputs. |
| **`FloatingCharApp` / `FloatingCharShell`** | `AppKit`, `SwiftUI` | `LSUIElement` menu bar popover, detachable Inspector, `UserDefaults`/bookmark persistence, per-`NSScreen` desktop `NSWindow` management (`CAMetalLayer`, lock-backed `TelemetryBox`, TBDR `.dontCare`), and sleep/occlusion listeners. | Unit tests for layout/window config, occlusion geometry, idle polling suspension, RAM pre-encode lifecycle, and settings persistence. |

---

## 3. Phased Building Roadmap

Each phase executes on its own `feature/<slug>` branch off `dev`, passes all automated tests before merging (`--no-ff`) back into `dev`, and updates `docs/JOURNAL.md`.

### Phase 1 — Project Scaffold & `FloatingCharCore`
- **Branch**: `feature/core-engine`
- **Scope**:
  - Initialize `Package.swift` targeting macOS 14+ and Swift 6 with all four module targets and test targets.
  - Implement ASCII grid sizing, Fit/Fill aspect-ratio calculation, Rec. 709 luminance & character-ramp mapping, color/tone uniform structs, GIF frame-delay normalizer, and the `PlaybackGovernor` state machine.
- **Test Gate**: Deterministic unit tests via `swift test` covering grid math, aspect ratios, ramp presets/custom ramps, GIF delay clamping, and governor transitions.

### Phase 2 — Metal Glyph Atlas & Offscreen Renderer (`FloatingCharRenderer`)
- **Branch**: `feature/metal-renderer`
- **Scope**:
  - Build the `CoreText` monospace glyph-atlas texture generator (rebuilt only when font, metrics, or ramp change).
  - Write the single-pass Metal shader sampling source frame regions, computing Rec. 709 luminance, mapping to glyph indices, and applying monochrome/color/invert/tone controls.
  - Implement a headless offscreen Metal renderer alongside the on-demand `MTKView` driver.
- **Test Gate**: Headless GPU snapshot/pixel tests asserting monochrome, full-color, inverted, and custom-ramp outputs against known input textures.

### Phase 3 — Media Decoding Pipeline (`FloatingCharMedia`)
- **Branch**: `feature/media-pipeline`
- **Scope**:
  - Implement the `ImageIO` static photo loader (downsampled upload + transient buffer cleanup).
  - Implement the streaming `ImageIO` GIF decoder backed by a reusable `MTLTexture` ring/double buffer and normalized delays.
  - Implement the `AVFoundation` video provider (`AVQueuePlayer` + `AVPlayerLooper` + `AVPlayerItemVideoOutput`) bridged via `CVMetalTextureCache`.
  - Add typed errors for missing, corrupt, zero-dimension, and unsupported files.
- **Test Gate**: Integration tests using tiny generated PNG/GIF/MOV fixtures plus failure-path tests for corrupt and unsupported inputs.

### Phase 4 — Desktop Windowing & Multi-Display Shell (`FloatingCharApp`)
- **Branch**: `feature/desktop-windowing`
- **Scope**:
  - Implement `DesktopWindowController` creating one borderless, click-through `NSWindow` per `NSScreen` at `.desktopWindow` level across all Spaces.
  - Handle display hot-plug, unplug, and scale changes via `didChangeScreenParametersNotification`.
  - Bind the on-demand `MTKView` driver (drawing exactly 1 frame for static photos and frame-driven updates for animated media).
- **Test Gate**: Unit tests for window configuration and multi-screen layout coordination plus a manual visual smoke check on desktop wallpaper layer.

### Phase 5 — Power, Sleep & Occlusion Integration
- **Branch**: `feature/power-governor-integration`
- **Scope**:
  - Wire `NSWorkspace.screensDidSleepNotification`, wake, and screen lock/unlock events into `PlaybackGovernor`.
  - Add the 1 Hz `CGWindowListCopyWindowInfo(.optionOnScreenOnly, ...)` occlusion detector pausing per display at `>= 95%` window coverage.
  - Wire `ProcessInfo.processInfo.isLowPowerModeEnabled` notifications to enforce `<= 15 FPS` throttling (or pause when configured).
- **Test Gate**: Unit tests for occlusion coverage geometry and end-to-end state transitions using mock window lists and synthetic system events.

### Phase 6 — Menu Bar UI, Persistence & Polish
- **Branch**: `feature/menubar-ui`
- **Scope**:
  - Build the `LSUIElement` SwiftUI `MenuBarExtra` popover (media picker, pause/resume toggle, ramp/density/color/tone/fit-fill/FPS controls).
  - Persist preferences via `UserDefaults` and media file access via security-scoped bookmarks.
  - Run full end-to-end verification, update `AGENTS.md` with exact build/test commands, and promote `dev` -> `main` for the v1.0 milestone.
- **Test Gate**: Settings persistence and ViewModel unit tests plus a full green `swift build && swift test` run.
