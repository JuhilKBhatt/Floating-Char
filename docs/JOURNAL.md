# Shared Project Journal & Goals

> **Purpose**: Single source of truth for project goals, current status, key decisions, and session-to-session progress so context is never lost.
>
> **How to maintain**:
> 1. Read this file at the start of each session before making major changes.
> 2. Check off completed milestones under **Core Goals** and keep **Current Focus** accurate.
> 3. Prepend a short, dated entry to **Progress Log** (newest first) whenever meaningful work or an architectural decision lands.

---

## North-Star Vision

Build **Floating-Char**, a lightweight, native macOS live desktop background application that turns photos, animated GIFs, and videos into real-time ASCII art on the desktop wallpaper layer without draining battery or cluttering the system.

## Core Goals & Milestones

- [x] **Repository Foundation**: Git hygiene (`.gitignore`), agent rules (`AGENTS.md`), and shared documentation/journal workflow (`docs/`).
- [x] **Project Scaffold & Test Harness**: Initialize the macOS app / Swift package structure with a fast, automated test suite.
- [x] **ASCII Conversion Engine**: Pure, tested luminance/color sampling, cell aspect-ratio scaling, and configurable character ramps.
- [x] **Media Decoding Pipeline**: Support static photos, animated GIFs (frame delays/looping), and video streams with graceful error handling.
- [x] **macOS Desktop Wallpaper Renderer**: Render live ASCII output at the desktop background window level across displays and Spaces with low CPU/GPU overhead.
- [x] **Power & Visibility Throttling**: Reuse frame buffers, cap FPS, and pause rendering on display sleep, screen lock, or full desktop occlusion.
- [x] **App Shell & Controls**: Menu bar control / preferences UI to pick media sources, adjust character density/style, and toggle playback.

---

## Current Focus

- **v1.11.1 Video RAM Cache Quality Fix Complete**: Eliminated the `0.55×` vertical squashing and `224–384 px` resolution collapse in `RAMFrameBankPlanner`. Video RAM banks now store **full isotropic square pixels (`verticalCompressionFactor = 1.0`)** with a **`>= 640 px` HD quality floor** (default budget `64 MB`, presets `0 / 32 / 48 / 64 / 96 MB`, staying under `< 200 MB` total app RAM). Long HD/4K videos that cannot fit at `>= 640×360` within budget now gracefully stay on full-resolution zero-copy `VideoFrameProvider` instead of degrading quality. **58/58 tests passing.**
- Rebuilt `dist/Floating-Char.app` and `dist/Floating-Char-1.11.1.dmg`.
- Next candidates (Post-v1 roadmap): Developer ID notarization & Homebrew Cask, drag-and-drop playlists, and background color controls.

---

## Key Decisions

- **Swift 6 + SwiftPM modular layout (`macOS 14+`)**: Split into `FloatingCharCore` (pure math & playback governor), `FloatingCharMedia` (`ImageIO` + `AVFoundation` decoding), `FloatingCharRenderer` (Metal glyph-atlas pipeline), and `FloatingCharApp` (menu-bar `LSUIElement` app + per-screen desktop `NSWindow`s) so `swift test` runs fast and headless.
- **Metal Glyph-Atlas Rendering (no CPU text layout)**: Pre-bake the character ramp once via `CoreText` into a Metal texture and map source media cells to glyphs in a single Metal shader pass on an on-demand (`isPaused = true`) `MTKView`. Static photos draw once (`0%` idle load).
- **Zero-copy & bounded-RAM media decoding**: Bridge `AVFoundation` video `CVPixelBuffer`s directly to Metal via `CVMetalTextureCache`, and stream GIF frames via `CGImageSource` into reusable textures (clamping `< 20ms` GIF delays to `100ms`).
- **Battery & Occlusion Governor**: Pause decoding/rendering on display sleep, screen lock, or `>= 95%` window occlusion (`CGWindowListCopyWindowInfo` bounds check, no Screen Recording permission needed), and throttle FPS in Low Power Mode (`24–30 FPS` normal cap, `<= 15 FPS` Low Power).
- **Mandatory tests**: No feature or bug fix is complete without automated test coverage passing cleanly (including pure math/governor unit tests and headless offscreen Metal texture verification).
- **Gitflow (`main` ← `dev` ← `feature/*`)**: Never commit straight to `main` or `dev`; every task runs on a `feature/*` branch off `dev`, verifies tests, auto-merges (`--no-ff`) into `dev`, and promotes `dev` → `main` upon completing milestones.

---

## Progress Log

### 2026-12-25 — v1.11.1 Video RAM Cache Quality Fix (Isotropic HD Floor)
- **Root Cause**: `RAMFrameBankPlanner` previously set `verticalCompressionFactor = 0.55` and allowed downscaling to `224–320 px` wide, crushing 20–30s 1080p/4K videos down to `320×98` (with half-height NV12 chroma reduced to only `160×49`).
- **Completed** (`fix/video-ram-cache-quality`):
  - **Isotropic HD Quality Floor (`RAMFrameBankPlanner.swift`, `AppVersion.swift`)**: Set `verticalCompressionFactor = 1.0`, raised `primaryMaxDimensions = [1024, 960, 896, 832, 768, 704, 640]` (`fallbackMaxDimensions = [768, 704, 640]`), enforced a `>= 640 px` horizontal floor for HD/4K video baking (falling back cleanly to native zero-copy `VideoFrameProvider` instead of degrading), and updated presets to `0 / 32 / 48 / 64 / 96 MB` (`defaultBudgetMB = 64`).
  - **Tests**: Updated `ramFrameBankPlanner` to assert isotropic `16:9` aspect ratio (`>= 640×360`) on short loops and `nil` (native streaming fallback) on long videos exceeding budget; updated `coordinatorReleasesVideoRAMBankInMaskedMode` to bake a crisp short `640×360` MOV fixture. **58/58 tests passing.** Rebuilt `dist/Floating-Char-1.11.1.dmg`.

### 2026-12-25 — v1.11.0 Curated High-Quality Presets (Sakura Tree, Anime Girl, Aurora, Honda Fireblade)
- **Completed** (`feature/curated-presets-v2`):
  - **Preset Roster (`BuiltInWallpaperPreset.swift`, `AppVersion.swift`, `StyleControlsView.swift`)**: Set presets to **Sakura Tree**, **Anime Girl** (blinking), **Aurora**, and **Honda Fireblade** (360° spinning), added pure deterministic `animeBlinkClosedFactor(at:)` (natural `3.8s` blink + double-blink on every 3rd cycle), and bumped to `1.11.0`.
  - **Anime Girl (Blinking)**: Generated pixel-aligned 16:9 studio-lit portrait pair (`anime_open.png` `232 KB`, `anime_closed.png` `230 KB`, resized to `768×432`, near-black compression noise crushed to pure `#000000`) bundled via `Package.swift` and `scripts/build-dmg.sh`.
  - **Honda Fireblade 3D Turntable (`Fireblade3DRenderer.swift`, `ASCIIShader.metal`)**: Built a smooth-shaded procedural **CBR1000RR-R Fireblade SP** 3D mesh (HRC Red/White/Blue tricolor fairings, hollow 5-Y-spoke forged gold rims, open brake rotor rings + gold calipers, Öhlins gold USD forks, twin-slit emissive white LED headlights, aerodynamic winglets, inline-4 engine & braced swingarm, upswept tail with emissive ruby LED tail light, high-mount titanium exhaust) rendered with 3-point studio lighting + Fresnel rim glow on pure `#000000` black.
  - **Aurora Upgrade (`ASCIIShader.metal`)**: Added 3 flowing layered curtains (emerald → mint → cyan → violet spires), sharper alpine silhouettes with cyan rim glow, twinkling stars, and subtle water reflections.
  - **Verification**: Visually inspected `1920×1080` renders of all 4 presets (`sakura_v2`, `anime_open_ascii`, `anime_closed_ascii`, `aurora_v2`, `fireblade_side`, `fireblade_front34`, `fireblade_rear34`) — **1.19–1.40 ms/frame**. Polished hollow wheel rims & turntable framing (`eye.z = 3.65`). **58/58 tests passing.** Rebuilt `dist/Floating-Char-1.11.0.dmg`.

### 2026-12-25 — v1.10.1 Calm Tree-in-the-Wind Motion Fix & Pure Black Preset Background
- **Root Cause**: The initial procedural tree presets shifted all 4 falling-petal grid layers in lockstep across the whole screen, swayed the entire trunk/canopy back and forth rigidly at `2.05 rad/s`, fed a per-cell `sin(time * 2.3)` shimmer into `glyphIdx` (causing full-screen optical flow and strobing), and mixed `rgb * 0.45` into `cellMetaGrid` (drawing visible tinted boxes behind glyphs).
- **Completed** (`fix/sakura-wind-motion`, `fix/preset-pure-black-bg`):
  - **Anchored Frame of Reference (`ASCIIShader.metal`)**: Kept trunk, roots, lower primary forks, ground horizon & settled petals 100% stationary (removed `time` drift on `gNoise` and `windBase` on trunk/roots), and added a subtle stationary twinkling night sky starfield (`cellSeed > 0.992`).
  - **Localized Breeze Wave & Zero Strobing**: Replaced rigid sway with a slow, localized traveling breeze wave (`0.009 * heightWeight * gust`, flexing outer tips `~1–2` cells), moved `noiseCoord` strictly with `localBreeze`, and removed time shimmer from `glyphIdx`.
  - **Pure Black Background & Mipmap Seam Fix**: Removed the `underlay` color mix from `proceduralCellCompute` so `cellMetaGrid` writes pure `uniforms.backgroundColor.rgb` (`#000000`), and replaced implicit `fract(cellPos)` mipmap derivatives in all 4 fragment shaders (`asciiFragment`, `asciiFragmentNV12`, `asciiFragmentArray`, `asciiFragmentProcedural`) with explicit `gradient2d(dfdx(cellPos), dfdy(cellPos))` to eliminate the 1–2 px glowing cell-boundary boxes caused by `2×2` quad derivative spikes.
  - **36 Independent Falling Petals**: Replaced the full-screen grid-shift loop with 36 staggered, independent falling petal particles detaching from inside the canopy over `7.5–14.5s` along gentle curved arcs.
  - **Verification**: Added `sakuraTreeMotionIsCalmAndAnchored` regression test (`1920×1080` diff over `0.5s`: `total=1.06%`, `canopy=3.40%`, `trunk=0.41%`, `ground=0.28%`, `outerSky=0.01%`, steady-state render **`1.13–1.24 ms/frame`**, and pure `#000000` cell corners even with `backgroundBleed = 0.6`). Visually verified `t=2.0s, 2.5s, 3.0s, 3.5s` frames. **58/58 tests passing.** Rebuilt `dist/Floating-Char-1.10.1.dmg`.

### 2026-12-25 — v1.10.0 Built-in Procedural Preset Wallpapers (Sakura Tree & Curated Presets)
- **Motivation**: Add ready-to-use animated ASCII wallpapers with zero external file setup, inspired by the swaying ASCII tree aesthetic (`snapgram.io_405543256868.mp4`), adapted into a **Sakura Tree** (without the bottom code overlay) alongside three complementary scenes.
- **Completed** (`feature/preset-wallpapers`):
  - **Domain Model (`BuiltInWallpaperPreset.swift`, `PlaybackGovernor.swift`, `AppVersion.swift`)**: Added `sakuraTree`, `autumnGinkgo`, `midnightAurora`, and `digitalRain` with a shared 56-character `proceduralGlyphRamp` addressing directional bark (`|/\:;!irvx`), foliage/blossom density, falling petals/stars, ground horizon, and rain glyphs. Added `MediaKind.preset` (`isAnimated == true`).
  - **Procedural Metal Pipeline (`ASCIIShader.metal`, `ASCIIRenderer.swift`)**: Added `ProceduralParams` (`32 bytes`), `proceduralCellCompute`, and `asciiFragmentProcedural` (keeping `ASCIIUniforms` `112 B` and `SourceMaskParams` `32 B` untouched). Rendered **Sakura Tree** with swaying multi-harmonic breeze, root flare & directional cherry-bark boughs, volumetric pink blossom clusters with natural dark sky pockets revealing interior branches, 4 parallax drifting falling-petal layers, and a settled ground petal bed. Respects `viewportRegion` (Span mode), `colorMode`, `brightness`, `contrast`, and `saturation`.
  - **Shell, Sync & UI (`DesktopWindowController.swift`, `LockScreenWallpaperSync.swift`, `AppSettingsStore.swift`, `WallpaperCoordinator.swift`, `MenuBarView.swift`, `StyleControlsView.swift`, `DisplaySelectorView.swift`)**: Added `DisplayDrawPayload.Source` (`.media` / `.preset`), primary & per-display preset persistence, `selectPreset(_:forDisplayUUID:)`, `<`/`>` cycling across presets, Lock Screen PNG snapshot support, **Built-in Wallpapers** 2×2 card grid in **Style**, and per-display **Preset** menu in **Displays → Separate**.
  - **Verification**: Visually inspected `1920×1080` renders of `sakura_t0.png`, `sakura_t25.png`, `sakura_t50.png`, `ginkgo_t25.png`, `aurora_t25.png`, and `rain_t25.png` (refined crown windows, pink luminosity, bark visibility, petal drift, and aurora streaks). All **57/57 tests passing**; `1080p` CPU+GPU offscreen render times **`1.05–1.57 ms/frame`**. Rebuilt `dist/Floating-Char-1.10.0.dmg`.

### 2026-12-24 — v1.9.0 Every-Frame Video/GIF Matting (U²-Net ANE) & Zero Ghosting
- **Root Cause (from `/Users/J.Bhatt/Desktop/Temp/Untitled.mov`)**: `BiRefNet-Lite (1024px)` capped 22s videos to `42` keyframes (`1.87 FPS`, ~`535 ms` apart). Linear crossfading (`mix(slice0, slice1, blend)`) plus `28%` EMA smearing created translucent ghost silhouettes behind fast-moving pit-crew members.
- **Completed** (`feature/every-frame-video-matting`):
  - **U²-Net CoreML Pipeline (`U2NetModelManager`, `U2NetMattingEngine`)**: Pinned Apache 2.0 `Jia-Liu/U2Net-CoreML` (`100ad37f`, SHA-256 verified, `0.12s` compile, `0.04s` warmup) executing natively on Apple Neural Engine (`computeUnits = .all`) at `~33–43 ms/frame`. Added subtle `CIUnsharpMask` pre-sharpening for low-resolution (`< 720 px`) images/GIFs/frames in both engines.
  - **Every-Frame Subprocess Worker (`BiRefNetWorkerCLI`, `BiRefNetSubprocessRunner`, `SubjectMaskGenerator`)**: Added `--engine <birefnet|u2net>` and aspect-matched `--width`/`--height`. Video masks extract **every frame up to 30 FPS** inside a `24 MB` GPU VRAM cap (e.g., `662/662` frames @ `224×126`), disabling EMA smearing and crossfade blending (`blend = 0`) when `sampleFPS >= 12.0`.
  - **Shader Tightening & UI (`ASCIIShader.metal`, `WallpaperCoordinator`, `SettingsAndDiagnosticsView`, `ASCIIConfig`, `AppVersion`)**: Tightened `pixelMask = smoothstep(0.20h, 0.74h, rawAlpha)` to suppress faint background haze speckles, routed photos → `BiRefNet-Lite (1024px)` and videos/GIFs → `U²-Net (320px)` automatically, and bumped to `1.9.0`.
  - **Verification**: **53/53 tests passing**. Real E2E via `--matte-worker`: `Dreamy #pitstop.mov` **`662/662` slices** (`224×126 @ 29.86 fps`) in **`22.25s`** (`17.82 MB` VRAM, **`75.0 MB`** parent RAM) — visually inspected `t=8.5s`, `9.5s`, `10.5s`, `11.5s` confirming **zero ghost silhouettes** and crisp race car/pit-crew cutouts. `HolidayHome.gif` `160` slices in **`3.52s`** (note: flat dark pixel art returned near-empty U²-Net mask compared to BiRefNet's stove cutout); `ArchangelWarrior.jpeg` `1024×1024` in **`2.66s`**. Combined steady-state `phys_footprint`: **`175.8 MB`**. Rebuilt `dist/Floating-Char-1.9.0.dmg`.

### 2026-12-23 — v1.8.2 Default Subject-Only Mode, Video Matte Y-Flip Fix & Full E2E Verification
- **Root Causes**:
  1. Saved `FloatingCharApp` `UserDefaults` lacked `"maskMode"`, and `ASCIIVisualConfig` defaulted to `.full`, so wallpapers rendered in Full Screen ASCII instead of foreground-only ASCII.
  2. `BiRefNetMattingEngine.predictMaskBytes(pixelBuffer:)` rendered via `CIContext.render(..., toBitmap:)`, which writes bottom-up rows, flipping video mattes upside-down relative to photos/GIFs and Metal textures.
  3. `MenuBarView` showed RAM caching progress only, hiding BiRefNet-Lite download and foreground extraction progress.
- **Completed** (`fix/subject-only-default-and-video-matte-flip`):
  - **Core (`ASCIIConfig`, `AppVersion`)**: Changed default `ASCIIVisualConfig.maskMode` to `.subjectOnly` and bumped `AppVersion.marketing` to `1.8.2`.
  - **Media (`BiRefNetMattingEngine`)**: Routed `predictMaskBytes(pixelBuffer:)` through `ciContext.createCGImage` → `predictMaskBytes(cgImage:)` so photos, GIFs, and videos all share identical top-left sRGB orientation.
  - **UI (`MenuBarView`)**: Added live status dot/subtitle and hero progress bars for `isDownloadingAIModel` and `isAnalyzingSubject`, plus active `"Subject ASCII · BiRefNet AI"` status label.
  - **Verification (Photo + GIF + Full Video + Live GUI)**:
    - **53/53 tests passing** (including new `CVPixelBuffer` top-left orientation regression test).
    - **End-to-end via real `--matte-worker` subprocess**: Photo `ArchangelWarrior.jpeg` (`3.07s`, `82.6 MB`), GIF `HolidayHome.gif` (`160 slices`, `75.45s`, `88.5 MB`), and full 22s Video `Dreamy #pitstop.mov` (`42 slices @ 1.87 fps`, `21.46s`, `2.62 MB` matte bank, `93.9 MB` RAM). Visually inspected `t=0.0s` and `t=5.0s` rendered `1920×1080` frames confirming right-side-up pit-crew ASCII over untouched video background. Final combined steady-state `phys_footprint`: **`131.0 MB`**.
    - Smoke-tested live `.build/debug/FloatingCharApp`: loaded `maskMode=subjectOnly backend=birefNetLite`, restored `Dreamy #pitstop.mov`, and spawned the `--matte-worker` automatically. Rebuilt `dist/Floating-Char-1.8.2.dmg`.

### 2026-12-23 — v1.8.1 Fixed `@MainActor` Entrypoint Deadlock & Live Terminal Logging (`FCLog`)
- **Root Cause**: In v1.8.0, `FloatingCharEntrypoint.main()` was `async` and executed `await MainActor.run { FloatingCharGUIApp.main() }`, spinning `NSApplicationMain` inside an active `@MainActor` job that never returned. Every subsequent `Task { @MainActor in ... }` — including `NSOpenPanel` selection callbacks and startup wallpaper restore — was permanently stalled.
- **Completed** (`fix/mainactor-entrypoint-and-debug-logs`):
  - **Synchronous `@MainActor` Entrypoint (`FloatingCharAppMain.swift`)**: Switched `FloatingCharEntrypoint.main()` to synchronous `@MainActor static func main()`, using `Task.detached` + `dispatchMain()` only for `--matte-worker`. Added a startup `MainActor` executor responsiveness probe.
  - **Structured Live Logging (`FCLog.swift`, `WallpaperCoordinator`, `DesktopWindowController`, `BiRefNetSubprocessRunner`, `SubjectMaskGenerator`)**: Streams timestamped `[Floating-Char][LEVEL][Category]` logs immediately to `stderr` (and `os.Logger`), auto-suppressed during tests (`FLOATING_CHAR_DEBUG=0` silences terminal output). Logs startup, display reconciliation, `NSOpenPanel` open/selection/cancel, media load/decode, RAM pre-encode, cache hits/misses, worker spawn/exit, renderer errors, and governor transitions.
  - **Bookmark Fallback Hardening (`AppSettingsStore`)**: Retains plain file path fallbacks alongside security-scoped bookmarks and retries `resolvingBookmarkData` with `options: []` for smooth switching between `Floating-Char.app` and `swift run FloatingCharApp`.
  - **Verification**: Smoke-tested `.build/debug/FloatingCharApp` (printed `"MainActor async task executor is live and responsive"` and restored `Dreamy #pitstop.mov` in `0.5s`) and `--matte-worker` (exit code `2`), **52/52 tests passing**, rebuilt `dist/Floating-Char-1.8.1.dmg`.

### 2026-12-23 — v1.8.0 BiRefNet-Lite AI Foreground Extraction & Out-of-Process Matte Worker
- **Completed** (`feature/birefnet-foreground-matting`):
  - **Core (`ASCIIConfig`, `AppVersion`)**: Added `SubjectSegmentationBackend` (`birefNetLite`, `appleVision`, default `.birefNetLite`) and `subjectBackdrop` (`0.0...1.0`, default `0.84`) with backward-compatible `Codable` decoding, keeping `ASCIIUniforms` strictly `112 bytes`. Bumped `AppVersion.marketing` to `1.8.0`.
  - **On-Demand CoreML Model & Cache (`BiRefNetModelManager`, `BiRefNetMattingEngine`, `MatteDiskCache`, `scripts/export-birefnet-coreml.py`)**: Streams and SHA-256-verifies the pinned MIT `metaclass/birefnet-lite-coreml` (`ZhengPeng7/BiRefNet_lite`) FP16-compute/FP32-I/O CoreML artifact (`91.7 MB` compiled on disk, keeping git & `.dmg` lightweight), runs with `[.cpuAndGPU, .cpuOnly]` (avoiding ANE stalls on `grid_sample`/Swin ops), adds temporal EMA smoothing with scene-cut resets, and caches `.lzfse`-compressed `.fcmatte` alpha mattes on disk (200 MB LRU cap).
  - **Zero-Residue Out-of-Process Worker (`BiRefNetWorkerCLI`, `BiRefNetSubprocessRunner`, `FloatingCharAppMain`)**: Apple's in-process CoreML/MPSGraph runtime retained `~420 MB` of dirty pages after `MLModel` deallocation (`527.1 MB` `phys_footprint`). Moving inference into a headless child invocation (`FloatingCharApp --matte-worker`, checked before `NSApplication` init) allows the kernel to reclaim **100%** of CoreML memory on exit (`109.0 MB` post-unload steady-state across 4 real fixture extractions).
  - **Per-Pixel Metal Compositing (`ASCIIShader.metal`, `ASCIIRenderer`, `VideoFrameProvider`)**: Expanded `SourceMaskParams` to `32 bytes` (`maskSlice0`, `maskSlice1`, `maskBlend`, `subjectBackdrop`), bound `maskArray` at fragment `texture(5)`, switched to per-pixel alpha feathering (eliminating dark rectangular cell boxes on diagonal wings/swords), added natural `.fullColor` interior contrast (`rawBg * (1.0 - 0.68 * backdrop)`), and capped 4K `VideoFrameProvider` output to `1920×1080` while reclaiming duplicate `48 MB` video RAM banks during masked mode.
  - **UI & Tests (`StyleControlsView`, `SettingsAndDiagnosticsView`, `WallpaperCoordinator`)**: Added **Subject Backdrop** slider, live `AI Model XX%` / `Extracting XX%` status pills, and **Foreground AI Extraction** Settings card (Engine picker, Download/Remove model, Clear Matte Cache). Visually verified crisp cutouts on `ArchangelWarrior.jpeg`, `AngelWings.jpg`, `AstronautJellyfish.jpg`, and `Dreamy #pitstop.mov`. **52/52 tests passing.**

### 2026-12-22 — v1.7.0 Subject-Only & Background-Only ASCII Masking (Apple Vision)
- **Completed** (`feature/subject-only-ascii-mode`):
  - **Core (`ASCIIConfig`, `AppVersion`)**: Added `ASCIIMaskMode` (`full`, `subjectOnly`, `backgroundOnly`, default `.full`, backward-compatible `Codable`) and bumped `AppVersion.marketing` to `1.7.0`.
  - **Vision Mask Engine (`SubjectMaskGenerator`, `StaticPhotoLoader`, `VideoFrameProvider`)**: Added `SubjectMaskBank` (`.type2DArray`, `.r8Unorm`, `.private`) and `SubjectMaskGenerator` using `VNGenerateForegroundInstanceMaskRequest` with automatic `VNGenerateAttentionBasedSaliencyImageRequest` fallback for wide scenes (and radial fallback for flat synthetic textures). Raised photo cap to `2048 px` for crisp smooth backgrounds and exposed `VideoFrameProvider.currentTimeSeconds`.
  - **Two-Pass Metal Masking (`ASCIIShader.metal`, `ASCIIRenderer`)**: Added 16-byte `SourceMaskParams` (`buffer(1)`) and `maskArray` (`texture(4)`), keeping `ASCIIUniforms` strictly `112 bytes`. Unmasked cells emit sentinel `meta.a = 2.0` to render pure smooth original media skipping glyph lookup; edge cells feather smoothly with whole un-clipped characters (`cellBg = mix(rawBg, meta.rgb, cellMask * 0.84h)`).
  - **Coordinator & UI (`DesktopWindowController`, `LockScreenWallpaperSync`, `WallpaperCoordinator`, `StyleControlsView`)**: Added lazy on-demand mask baking with cancellation and progress pills (`Analyzing XX%`), automatic live native-resolution video playback when masked (returning to zero-decoder NV12 RAM replay in `Full Screen`), and the **ASCII Region** segmented card in **Style**.
  - **Verification**: Visually inspected rendered `1920×1080` `Subject Only` snapshots of `ArchangelWarrior.jpeg`, `AstronautJellyfish.jpg`, and `Dreamy #pitstop.mov`; added unit/integration tests across all 4 modules (**46/46 tests passing**); rebuilt `dist/Floating-Char-1.7.0.dmg`.

### 2026-12-21 — v1.6.2 Fixed Desktop Occlusion Pausing (`visibleFrame` + `85%` Threshold)
- **Root Cause**: `SystemMonitor.pollOcclusion()` checked window coverage against full `CGDisplayBounds` (including the Menu Bar and Dock, which normal windows cannot cover) with a `95%` threshold, so tiled/maximized windows covering `97%` of the usable desktop only measured `88.7%` and never paused playback.
- **Completed** (`fix/occlusion-visible-frame-pausing`):
  - **Threshold & Version (`PlaybackGovernor`, `AppVersion`)**: Lowered `OcclusionCalculator.defaultThreshold` from `0.95` to `0.85` and bumped `AppVersion.marketing` to `1.6.2`.
  - **Usable Desktop Bounds & Instant Re-Check (`SystemMonitor`)**: Added `OcclusionWindowFilter.quartzVisibleBounds(visibleFrame:primaryScreenHeight:)` to convert AppKit `NSScreen.visibleFrame` into Quartz coordinates (falling back to `CGDisplayBounds` if unmatched), and subscribed to `didActivateApplicationNotification` + `activeSpaceDidChangeNotification` (gated by `isOcclusionPollingActive`).
  - **Tests & Packaging**: Updated `occlusionUnion()` threshold assertions, added `quartzVisibleFrameOcclusionDetection()` matching live dual-monitor coordinates (`S34CG50` + `T101F`), verified **43/43 tests passing**, and rebuilt `dist/Floating-Char-1.6.2.dmg`.

### 2026-12-21 — v1.6.1 Fixed RAM-Cached Video Quality (Full-Range BT.709 + Anisotropic Cell Sizing)
- **Root Cause**:
  1. `MediaPreEncoder` requested `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange` without pinning `AVVideoColorPropertiesKey` to BT.709, so VideoToolbox downscaled with SD BT.601 limited range, dulling colors and compressing peak whites.
  2. Isotropic `256×144` NV12 wasted vertical pixels (since ASCII cells are `2:1` tall) while starving horizontal resolution across ultrawide displays.
- **Completed** (`fix/ram-cache-video-quality`):
  - **Anisotropic Cell-Matched Sizing (`RAMFrameBankPlanner`)**: Added `verticalCompressionFactor = 0.55` and `scaledAnisotropicEvenSize(...)` with video max widths `[512, 448, 384, 320, 288, 256, 224]` so `48 MB` caches `Dreamy #pitstop.mov` at `384×118` (+50% horizontal detail) and `lost-signal-moewalls-com.mp4` at `320×98` (still `140–146 MB` total dual-display RAM).
  - **Full-Range BT.709 NV12 (`MediaPreEncoder`, `ASCIIShader.metal`)**: Switched to `kCVPixelFormatType_420YpCbCr8BiPlanarFullRange` + explicit `ITU_R_709_2` color properties (verified `420f`, `min=4, max=248`) and updated `sampleNV12`/`sampleNV12Half` to full-range Rec. 709.
  - **True Display Aspect Framing (`RAMFrameBank`, `ASCIIRenderer`, `DisplayDrawPayload`, `LockScreenWallpaperSync`, `WallpaperCoordinator`)**: Added `displayAspectSize` / `sourceDisplaySize` so Fit/Fill aspect math always uses natural video dimensions (`1280×720` / `3840×2160`) rather than anisotropic storage dimensions.
  - **Version & Packaging**: Bumped `AppVersion.marketing` to `1.6.1`, verified **42/42 tests passing**, visually inspected live vs. cached PNGs, and built `dist/Floating-Char-1.6.1.dmg` (`2.0 MB`).

### 2026-12-21 — Standalone `Floating-Char.app` Bundle & `.dmg` Packaging (`scripts/build-dmg.sh`)
- **Completed** (`feature/app-bundle-and-dmg`):
  - **Bundle-safe shader lookup (`ASCIIRenderer.locateShaderURL()`)**: Resolves `ASCIIShader.metal` directly from `Bundle.main.resourceURL` (`Contents/Resources/`) before falling back to SwiftPM's `Bundle.module`, preventing `fatalError` crashes when running as a standalone `.app` outside the repo directory.
  - **Packaging script (`scripts/build-dmg.sh`)**: Builds release binary, generates `AppIcon.icns` (`16×16`–`512×512@2x`) from the Floating-Char `# * +` squircle motif via `sips` + `iconutil`, writes `Info.plist` (`com.floatingchar.app`, `LSUIElement = true`, `LSMinimumSystemVersion = 14.0`, dynamic version/build from `AppVersion.swift`), signs (ad-hoc by default or via `CODESIGN_IDENTITY`), verifies with `codesign --verify --deep --strict`, and creates a drag-to-Applications UDZO `dist/Floating-Char-1.6.0.dmg` (**2.0 MB**).
  - **Hygiene & Docs**: Ignored `dist/` and `*.dmg` in `.gitignore`, documented `.dmg` installation & build commands in `README.md`, and verified DMG mount, codesign, and standalone launch smoke test. **42/42 tests passing.**

### 2026-12-21 — v1.6.0 Strict <200 MB Total RAM Footprint (NV12 `type2DArray` + Double-Buffering)
- **Root Cause**: The prior `384 MB` BGRA8 `RAMFrameBank` allocated `662–746` separate `MTLTexture`s (`+95 MB` GPU page-alignment overhead, `519.4 MB` total process footprint on `Dreamy #pitstop.mov`), `StaticPhotoLoader` cached `4096 px` `rgba16Float` photos (`165.2 MB` total), and triple-buffered `CAMetalLayer` drawables used `69.4 MB` across dual monitors.
- **Completed** (`perf/strict-200mb-ram-cap`):
  - **Core (`RAMFrameBankPlanner`, `AppVersion`)**: Lowered `defaultBudgetMB` to `48`, `supportedBudgetsMB` to `[0, 24, 32, 48, 64]`, and clamped `budgetRangeMB` to `0...64` (automatically clamping legacy `384 MB` saved configs). Added `nv12BytesPerPixel = 1.5` and Metal `maxArraySlices = 2048`. Bumped version to `1.6.0`.
  - **Media (`RAMFrameBank`, `MediaPreEncoder`, `StaticPhotoLoader`, `VideoFrameProvider`)**: Replaced per-frame texture arrays with 1–2 GPU-private `MTLTextureType.type2DArray` allocations using native hardware **NV12** (`r8Unorm` Y + half-res `rg8Unorm` CbCr, `1.5 B/px`) for videos and `rgba8Unorm` arrays for GIFs, with `blitBatchSize = 4` and per-frame `autoreleasepool`. Capped `StaticPhotoLoader` to `1600 px` (with `autoreleasepool`) and `VideoFrameProvider` seed frame to `1280 px`.
  - **Renderer (`ASCIIShader.metal`, `ASCIIRenderer`)**: Added Rec. 709 limited-range NV12 (`asciiCellComputeNV12`/`asciiFragmentNV12`) and RGBA8 array (`asciiCellComputeArray`/`asciiFragmentArray`) pipelines with shared helper logic, keeping `ASCIIUniforms` strictly `112 bytes`.
  - **Shell (`DesktopWindowController`, `LockScreenWallpaperSync`, `WallpaperCoordinator`, `SettingsAndDiagnosticsView`)**: Switched `CAMetalLayer` to double-buffering (`maximumDrawableCount = 2`, `maxInFlightFrames = 2`, saving `23 MB` on dual monitors), capped Lock Screen snapshot PNGs to `2560 px` inside `autoreleasepool`, and routed `chromaTexture`/`sliceIndex` through `DisplayDrawPayload`.
  - **Measured Dual-Display `phys_footprint` (`3440×1440` + `1540×720`)**: Baseline `10.3 MB`; static photo `70.3 MB`; `Dreamy #pitstop.mov` `108.2 MB` (`32 MB`), **`138.1 MB`** (`48 MB` default), `181.2 MB` (`64 MB` max); 4K60 `lost-signal-moewalls-com.mp4` `111.3 MB` (`32 MB`), **`146.0 MB`** (`48 MB` default), `195.8 MB` (`64 MB` max). **42/42 tests passing.**

### 2026-12-21 — v1.5.0 Lock Screen & Startup Wallpaper Sync + Launch at Login
- **Root Cause**: macOS hides third-party desktop `NSWindow`s on the Lock Screen and before login, so only the system wallpaper set via `NSWorkspace.setDesktopImageURL` renders there.
- **Completed** (`feature/lockscreen-sync-and-startup`):
  - **Core (`ASCIIConfig`, `AppVersion`)**: Added `syncLockScreenWallpaper: Bool` (default `true`, backward-compatible `Codable`) and bumped `AppVersion.marketing` to `1.5.0`.
  - **Lock Screen Wallpaper Sync (`LockScreenWallpaperSync`, `AppSettingsStore`)**: Renders crisp Display P3 ASCII snapshot PNGs (up to `3840 px`, direct BGRA→CGImage with zero channel swizzling) into `~/Library/Application Support/Floating-Char/LockScreen` with rotated filenames (`lockscreen-<uuid>-<rev>.png`) so `WallpaperAgent` always reloads updates. Backs up each display's original macOS wallpaper URL in `AppSettingsStore` and restores it when sync is toggled off or media is cleared.
  - **Launch at Login (`LaunchAtLoginManager`)**: Uses `SMAppService.mainApp` when running inside a `.app` bundle and manages `~/Library/LaunchAgents/com.floatingchar.app.plist` when running as a standalone SwiftPM executable.
  - **Coordinator & UI (`WallpaperCoordinator`, `SettingsAndDiagnosticsView`)**: Debounces Lock Screen sync (`0.75s`) on media/style/display changes (reusing shared Mirror/Span/Separate payload logic), adds `Sync Now` action, and adds a **System & Lock Screen** card in **Settings**.
  - **Tests**: Added `launchAtLoginLaunchAgentLifecycle()` and `lockScreenWallpaperSyncSnapshotRotationAndRestore()` verifying LaunchAgent plist lifecycle, Display P3 PNG channel ordering, filename rotation/cleanup, and original wallpaper restore. **42/42 tests passing.**

### 2026-12-21 — v1.4.1 Fixed Menu Bar Popover Zero-Height Tab Collapse
- **Root Cause**: `MenuBarExtra(.window)` sizes its popover to `NSHostingView.fittingSize`. Because `MenuBarView`'s tab body was wrapped in a `ScrollView` with no `minHeight` or fixed popover height, SwiftUI collapsed the `ScrollView` to `0 pt`, showing only header, media card, tab bar, and footer.
- **Completed** (`fix/menubar-popover-tab-content`):
  - Updated `MenuBarView` to give the menu bar popover (`onPopOut != nil`) a fixed `392×640` frame and `ScrollView` `minHeight: 360` with full-width `.topLeading` alignment, while preserving flexible resizing (`minHeight: 496`, `ScrollView` `minHeight: 240`) for the detached Inspector window.
  - Bumped `AppVersion.marketing` to `1.4.1`.
  - Added `menuBarPopoverFittingSizeDoesNotCollapse()` regression test in `FloatingCharShellTests` verifying `fittingSize == 392×640`, `NSScrollView` height `>= 350`, and Inspector `fittingSize.height >= 496`. **40/40 tests passing.**

### 2026-12-21 — v1.4.0 RAM Pre-Encode Replay & Two-Pass Low-Energy Pipeline
- **Completed** (`perf/ram-preencode-and-low-energy`):
  - **RAM Frame Bank Planner & Config (`RAMFrameBankPlanner`, `ASCIIConfig`, `AppVersion`)**: Added deterministic byte-budget sizing (`defaultBudgetMB = 384`, presets `Off / 256 / 384 / 512 / 1 GB`) with stride selection, even dimensions (`>= 16`), and automatic live-stream fallback when media exceeds budget. Lowered `defaultMaxFPS` from `60` to `30` (range remains `1...120 Hz`) and bumped `AppVersion` to `1.4.0`.
  - **GPU-Private Pre-Encoding (`RAMFrameBank`, `MediaPreEncoder`)**: Pre-encodes videos via `AVAssetReader` (`kCVPixelFormatType_32BGRA`, hardware scaling, portrait `preferredTransform` composition fallback) and GIFs via `CGImageSource` Display P3 staging into batched `.private` `MTLTexture` arrays (batches of 24 with cancellation & progress reporting). Once baked, `WallpaperCoordinator` shuts down `AVPlayer` / `VTDecoderXPCService` / `CGImageSource` completely.
  - **8-Bit Live Fallback (`VideoFrameProvider`)**: Detects track bit depth and HDR transfer functions (`PQ`/`HLG`/ProRes 422/4444) so 8-bit H.264 streams use `kCVPixelFormatType_32BGRA` (`.bgra8Unorm`) instead of `64RGBAHalf` (4× lower bandwidth).
  - **Two-Pass Cell-Grid Metal Pipeline (`ASCIIShader.metal`, `ASCIIRenderer`)**: Split per-pixel ALU work into `asciiCellCompute` (1 thread per cell into LRU-cached `.private` `.rgba16Float` `cellColorGrid`/`cellMetaGrid` pairs) + FP16 `asciiFragment` with early exit when `glyphAlpha <= 0.004h`, inline atlas caching, and single-command-buffer dispatch.
  - **Zero-Hop Telemetry & Idle Polling (`DesktopWindowController`, `SystemMonitor`, `WallpaperCoordinator`)**: Replaced per-frame `Task { @MainActor }` hops with lock-protected `TelemetryBox` (waking `@MainActor` only for coalesced pending draws), reused per-screen `MTLRenderPassDescriptor` with TBDR `loadAction = .dontCare`, paced `CADisplayLink` strictly to `min(effectiveFPS, maxSourceFPS)`, and added `setOcclusionPollingActive(_:)` (2.0s / 0.5s tolerance when animating, invalidated when idle).
  - **Diagnostics UI (`SettingsAndDiagnosticsView`, `MenuBarView`)**: Added `"Caching RAM · XX%"` / `"RAM Replay · XXX MB (Decoder Off)"` status indicators and a segmented **RAM Replay Cache** picker.
  - **Benchmarks & Tests**: Verified **39/39 tests passing** (`swift build && swift test`). Release benchmark at `2560×1440` 10-bit P3 @ 30 FPS (`cellWidth = 7.0`, `perPixelColor = true`): `Dreamy #pitstop.mov` (720p30) baked in `1.42s` (`662` frames @ `480×270`, `327.3 MB` GPU private) → `2.45%` single-core CPU / `0.681 ms` avg GPU; `lost-signal-moewalls-com.mp4` (4K60) baked in `8.60s` (`746` frames @ `480×270`, `368.8 MB` GPU private) → `2.31%` single-core CPU / `0.546 ms` avg GPU. (Switching `perPixelColor = false` measured `1.97%` CPU / `0.537 ms` GPU in comparison runs.)

### 2026-12-21 — v1.3.0 Instant Replay, Multi-Display Span/Per-Display, 120 Hz, Settings & Logo
- **Completed** (`feature/v1.3-pro-display-120hz-settings`):
  - **Instant Video Replay (`VideoFrameProvider`)**: Replaced `AVQueuePlayer` + `AVPlayerLooper` with a single `AVPlayer` + `AVPlayerItem` permanently owning `AVPlayerItemVideoOutput`, trimmed `forwardPlaybackEndTime` to video track duration, added zero-tolerance `didPlayToEndTime` + proactive near-end seeking, `loopCount`, and a manual `↺` Replay button.
  - **Non-Clobbering Presets & Density Persistence (`WallpaperCoordinator`, `StyleControlsView`)**: Visual Presets now update only color mode/palette (preserving all Fine-Tune sliders and `cellWidth`) and flush immediately. Replaced nearest-match density picker with explicit buttons calling `setCellWidthPreset(...)` with exact active highlighting and instant persistence.
  - **Multi-Display Mirror / Span / Per Display (`DisplaySelection`, `ASCIIShader.metal`, `DesktopWindowController`, `DisplaySelectorView`)**: Added `MultiDisplayWallpaperMode` (`mirror`, `span`, `separate`), `ViewportRegion` + `DisplaySpanLayout` UV slicing, 112-byte `ASCIIUniforms`, independent per-display `MediaSession`s persisted via `AppSettingsStore`, while retaining per-display ON/OFF toggles.
  - **Brighter `0.00` Calibration**: Added perceptual midtone lift curve (`pow(luma, 0.60)`), stronger stroke brightness compensation, exposure gain across all modes, and widened `brightnessRange` to `-1.0...1.5`.
  - **120 Hz ProMotion & Settings Telemetry (`PerformanceMonitor`, `SettingsAndDiagnosticsView`)**: Upgraded `fpsRange` to `1...120` (default `60 Hz`) driven by `NSScreen.displayLink` (`CAFrameRateRange`), added live on-demand Mach `task_info` CPU/RAM + Metal GPU ms/FPS telemetry, `AppVersion` (`1.3.0 (2026.12.21)`), and reset actions in a new **Settings** tab.
  - **Custom Brand Logo (`BrandLogo`)**: Replaced `"Abc"` menu bar icon with a crisp `18×18pt` monochrome template vector display-and-glyphs icon, plus a high-res squircle app icon and SwiftUI header/About emblem.
  - **Tests**: Added 6 new tests across Core, Renderer, Media, and Shell (span UV math & GPU split-texture test, brightness calibration, fast video loop replay, non-clobbering presets & density persistence, per-display media persistence, telemetry & template logo). **36/36 tests passing.**

### 2026-12-20 — Automatic & Manual Multi-Display + Apple HIG UI Redesign
- **Completed** (`feature/multi-display-and-apple-ui`):
  - **Core (`DisplaySelection.swift`, `ASCIIConfig.swift`)**: Added `DisplaySelectionMode` (`automatic`, `manual`), `DisplayDescriptor` (stable hardware UUID, name, frame, Retina scale, resolution text), and `DisplaySelectionConfig` (smart mode seeding, single-screen toggle from automatic, `selectAll`, `selectOnlyMain`). Fixed `ASCIIVisualConfig.init(from:)` default drift by delegating missing-key fallbacks to `ASCIIVisualConfig()`.
  - **Shell (`AppSettingsStore`, `DesktopWindowController`, `WallpaperCoordinator`)**: Persisted `DisplaySelectionConfig` in `UserDefaults`, resolved stable display UUIDs via `ColorSync`/`CGDisplayCreateUUIDFromDisplayID`, reconciled live `DesktopMetalView` windows automatically as displays are toggled or hot-plugged (unselected displays reveal native macOS wallpaper at 0% GPU cost).
  - **Apple HIG UI (`Sources/FloatingCharShell/UI/`, `MenuBarView`, `SettingsWindowController`)**: Rebuilt controls into modular Sonoma/Sequoia inset-grouped cards with a compact Header + Media Hero Card + segmented **Style / Fine-Tune / Displays** tabs, visual gradient Preset Gallery, interactive miniature **Display Arrangement Canvas**, and a translucent vibrant Inspector window (`NSVisualEffectView`, hidden transparent titlebar, Keep-on-Top pin toggle).
  - **Tests**: Added 5 new tests covering `DisplaySelectionConfig`, `ASCIIVisualConfig` empty-JSON defaults, `AppSettingsStore` display selection round-trip, live `DesktopWindowController` manual window teardown/restore, and `WallpaperCoordinator` display selection actions. **30/30 tests passing.**

### 2026-12-20 — Fixed Live Settings Redraw (`MTKView.currentDrawable` → `CAMetalLayer`)
- **Root Cause**: With `MTKView.isPaused = true` and `enableSetNeedsDisplay = false`, reading `MTKView.currentDrawable` outside `-[MTKView draw]` returned the exact same cached first `CAMetalDrawable` forever (even after `releaseDrawables()`), freezing the desktop on Frame #1 whenever UI settings changed.
- **Completed** (`fix/live-settings-redraw`):
  - Replaced `MTKView` in `DesktopWindowController` with a layer-hosted `DesktopMetalView` backed directly by a triple-buffered `CAMetalLayer`, acquiring fresh drawables via `metalLayer.nextDrawable()` on every on-demand draw pass.
  - Updated `WallpaperCoordinator` so explicit setting edits, media loads, screen changes, and un-occlusion events redraw synchronously on all connected displays (`allDisplays: true`), while background animation ticks still skip `>= 95%`-occluded screens.
  - Seeded an initial `CGImage` texture in `VideoFrameProvider.init` via `AVAssetImageGenerator` so editing settings while a video is paused or occluded still redraws immediately.
  - Removed redundant photo disk-reload on `colorDepth` switches (always decode photos in `.rgba16Float` P3) and synced `customRampText` in `MenuBarView` when presets/defaults change.
  - Added live `CAMetalLayer` drawable pixel-readback regression test (Red → Cyan → Inverted) and synchronous config-edit redraw test. **25/25 tests passing.**

### 2026-12-20 — v1.1 HD Retina 2D-Array Atlas, 10-Bit/16-Bit Color & Responsive UI
- **Completed** (`feature/hd-10bit-responsive-ui`):
  - **Core (`ASCIIConfig`)**: Added `ColorDepth` (`tenBit` P3 default, `sixteenBitHDR` Extended P3, `eightBit`), `ColorPalette` (7 smooth 4-stop gradients), `HDDensityPreset` (`ultraHD`–`retro`, `3–36 pt`), `saturation`, `sharpness`, `backgroundBleed`, `perPixelColor`, `supportedFonts`, and backward-compatible `Codable` decoding. Defaulted to `Full Color`, `10-Bit P3`, `Dense` ramp, `HD (7 pt)`, `gamma = 1.25`, `saturation = 1.25`, `sharpness = 0.50`, `backgroundBleed = 0.16`.
  - **Renderer (`GlyphAtlasBuilder`, `ASCIIShader.metal`, `ASCIIRenderer`)**: Replaced 1D strip with a mipmapped `64×128` `MTLTextureType.type2DArray` atlas (LRU-cached by `(characters, fontName)` so dragging Cell Size never invokes `CoreText`). Expanded `ASCIIUniforms` to 96 bytes, added local edge-contrast sharpening, per-pixel color detail, stroke-brightness lift for moody wallpapers, 7 multi-color palettes, ambient underlay, trilinear anisotropic filtering, and cached `.bgr10a2Unorm` / `.rgba16Float` / `.bgra8Unorm` pipelines.
  - **Media (`StaticPhotoLoader`, `StreamingGIFDecoder`, `VideoFrameProvider`)**: Raised photo cap to `4096 px`, added 16-bit float Display P3 (`.rgba16Float`) photo decoding, 3-slot Display P3 `GIFDecodeActor` for off-main-thread streaming, and `kCVPixelFormatType_64RGBAHalf` zero-copy video output.
  - **Shell & UI (`DesktopWindowController`, `WallpaperCoordinator`, `SettingsWindowController`, `MenuBarView`)**: Raised desktop window level to `.desktopWindow + 1` (above `WallpaperAgent`, below Finder icons), applied Retina `backingScaleFactor` and dynamic `CAMetalLayer` color spaces, added non-blocking `maxInFlightFrames = 2` coalescing, async off-main-thread loading with cancellation & debounced persistence, Prev/Next folder navigation, quick presets, non-dismissing tint swatches + hue slider, app-activation fix for `NSOpenPanel`, startup loading in `AppDelegate`, and a detachable floating Inspector window.
  - **Verification**: Visually inspected 1080p HD renders of `AstronautJellyfish.jpg`, `BannerSagaOst.png` (16-bit), and `lost-signal-moewalls-com.mp4` (4K video); tuned stroke size & brightness lift; verified **23/23 tests passing** including all 15 user wallpapers in `Tests/Fixtures/`.
- **Next**:
  - Gather live desktop feedback on the updated Inspector window and 10-bit HD background.

### 2026-12-20 — v1.0 MVP Built, Tested & Promoted to `main`
- **Completed**:
  - **Phase 1 (`feature/core-engine`)**: Scaffolded `Package.swift` (Swift 6, macOS 14+) and implemented `FloatingCharCore` (`CharacterRamp`, `ASCIIVisualConfig`, `ASCIIGridCalculator`, `GIFTiming`, `PlaybackGovernor`, `OcclusionCalculator`).
  - **Phase 2 (`feature/metal-renderer`)**: Implemented `FloatingCharRenderer` (`ASCIIShader.metal`, `ASCIIUniforms`, `GlyphAtlasBuilder`, `ASCIIRenderer`) with headless offscreen GPU tests.
  - **Phase 3 (`feature/media-pipeline`)**: Implemented `FloatingCharMedia` (`MediaError`, `MediaSourceDetector`, `StaticPhotoLoader`, `StreamingGIFDecoder`, zero-copy `VideoFrameProvider`) with generated PNG/GIF/MOV integration tests.
  - **Phases 4 & 5 (`feature/desktop-and-governor`)**: Implemented `ScreenWindowSpec`, `DesktopWindowController`, `OcclusionWindowFilter`, and `SystemMonitor` (sleep/lock/Low Power/1 Hz occlusion).
  - **Phase 6 (`feature/menubar-ui`)**: Implemented `AppSettingsStore`, `WallpaperCoordinator`, `MenuBarView`, and `FloatingCharApp` (`MenuBarExtra` `.accessory` agent).
  - Verified full `swift build && swift test` (**20/20 tests passing**, zero warnings), updated `AGENTS.md` with build/run/test commands and layout, and promoted `dev` → `main`.
- **Next**:
  - Smoke-test visually on desktop with real photos, GIFs, and videos, then consider Post-v1 enhancements.

### 2026-12-20 — Feature List, Architecture Diagram & Build Roadmap
- **Completed**:
  - Added `docs/architecture-and-roadmap.md` documenting the MVP and post-v1 feature list, Mermaid high-level architecture diagram across all four modules, testability matrix, and 6-phase build roadmap.
  - Indexed `architecture-and-roadmap.md` in `docs/README.md`.
- **Next**:
  - Review scope/roadmap with the user, then branch `feature/core-engine` off `dev` to initialize `Package.swift` and implement `FloatingCharCore` with unit tests.

### 2026-12-20 — Enforced `main` ← `dev` ← `feature/*` Auto-Branch & Merge Workflow
- **Completed**:
  - Initialized the `dev` integration branch from `main`.
  - Updated `AGENTS.md` to mandate automatic `feature/<slug>` creation off `dev`, test verification, automatic `--no-ff` merging back into `dev`, and milestone promotion from `dev` to `main`.
- **Next**:
  - Branch `feature/project-scaffold` off `dev`, initialize `Package.swift`, and implement `FloatingCharCore` with unit tests.

### 2026-12-20 — Architecture Decisions Formalized in `AGENTS.md`
- **Completed**:
  - Defined concrete macOS architecture in `AGENTS.md`: Swift 6 / SwiftPM 4-module split (`FloatingCharCore`, `FloatingCharMedia`, `FloatingCharRenderer`, `FloatingCharApp`), Metal glyph-atlas shader rendering, zero-copy `CVMetalTextureCache` video decoding, streaming `ImageIO` GIF buffers, desktop-level `NSWindow` setup, and `PlaybackGovernor` occlusion/battery throttling.
  - Updated `.gitignore` with SwiftPM and Xcode build artifacts.
- **Next**:
  - Initialize `Package.swift` with targets and test suite, and implement `FloatingCharCore` (grid sizing, Rec. 709 luminance/ramp mapping, GIF timing normalizer, and `PlaybackGovernor`) with unit tests.

### 2026-12-20 — Repository & Shared Journal Setup
- **Completed**:
  - Added `.gitignore` with baseline OS, editor, log, secret, and temp-file exclusions.
  - Authored `AGENTS.md` defining clean-code principles, performance constraints, mandatory testing, and git push workflow.
  - Created `docs/` with `docs/README.md` and `docs/JOURNAL.md` to track project goals, architectural decisions, and session progress alongside technical documentation.
- **Next**:
  - Set up the Swift / macOS build & test scaffold and update `AGENTS.md` and `.gitignore` with exact build/test commands and Swift/Xcode artifacts.
