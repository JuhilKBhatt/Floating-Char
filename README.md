# Floating-Char

**A native macOS live desktop wallpaper app that turns photos, animated GIFs, and videos into real-time HD ASCII art on the GPU.**

Built with **Swift 6**, **Metal**, **SwiftUI**, and **AppKit** — zero external dependencies, strict **< 200 MB RAM** footprint, and low CPU/battery impact.

![Version](https://img.shields.io/badge/version-1.11.1-blue)
![Platform](https://img.shields.io/badge/platform-macOS%2014%2B-black)
![Swift](https://img.shields.io/badge/Swift-6.0-orange)
![License](https://img.shields.io/badge/license-Apache%202.0-green)

---

## Features

- **Built-in High-Quality Preset Wallpapers**
  - Four live GPU ASCII wallpapers selectable in one click from **Style → Built-in Wallpapers** (and assignable per display in **Separate** mode): **Sakura Tree** (calm swaying cherry blossom tree with 36 drifting petals), **Anime Girl** (studio-lit portrait with natural blinking & double-blink cycle), **Aurora** (3-ribbon emerald/cyan/violet northern lights, alpine ridges & lake reflections), and **Honda Fireblade** (real-time 3D **CBR1000RR-R Fireblade SP** spinning 360° in HRC tricolor livery).
  - Rendered on pure `#000000` black with zero mipmap cell-border seams at **`~1.2–1.4 ms/frame` (`1080p`)**. Works seamlessly with **Mirror / Span / Separate** multi-display layouts, Lock Screen sync, `PlaybackGovernor` smart pausing, and color/brightness/contrast/density controls.
- **Photos, GIFs & Videos**
  - **Static photos**: PNG, JPEG, HEIC, WebP, TIFF, and AVIF via `ImageIO` (16-bit Display P3, downsampled to `1600 px` for ASCII cell sampling; renders **1 frame** and idles at **0% CPU/GPU**).
  - **Animated GIFs**: Streaming `ImageIO` decode (`kCGImagePropertyGIFUnclampedDelayTime`, clamping `< 20ms` to `100ms`) baked into a GPU-private `rgba8Unorm` `type2DArray`.
  - **Local videos**: MP4 and MOV pre-encoded into compact hardware **NV12** (`r8Unorm` Y + half-res `rg8Unorm` CbCr, `1.5 B/px`) `type2DArray` GPU textures so `AVPlayer` and `VTDecoderXPCService` shut down completely during replay. Automatic zero-copy `AVFoundation` streaming fallback when RAM cache is `Off` or media exceeds the budget (`BGRA8` for 8-bit sources, `rgba16Float` for HDR/deep-color).
- **Subject-Only & Background-Only ASCII Masking (BiRefNet-Lite + U²-Net Every-Frame AI)**
  - Starts in **Subject Only** mode by default across **photos, animated GIFs, and videos** (switchable to **Full Screen** or **Background** in **Style → ASCII Region**), with an adjustable **Subject Backdrop** slider.
  - **Hybrid two-model CoreML pipeline**: **BiRefNet-Lite (MIT, `1024×1024`)** for crisp static photos (`~2.7s`), and **U²-Net (Apache 2.0, `320×320` on Apple Neural Engine)** for **every-frame** video and GIF extraction (`662/662` frames of a 22s 30fps clip in **`22.25s`** with zero ghosting). Both download on demand with SHA-256 verification so the `.dmg` stays tiny.
  - Runs extraction inside a short-lived headless `--matte-worker` subprocess that exits immediately afterward so macOS reclaims **100%** of CoreML/MPSGraph memory (`0 MB` idle AI RAM, `0%` post-processing AI compute).
  - Extracted alpha mattes are cached on disk (`.lzfse`-compressed `.fcmatte` files) and composited at **per-pixel alpha resolution** in Metal (`smoothstep(0.20, 0.74)`) with subtle low-res `CIUnsharpMask` sharpening so diagonal wings, fast-moving subjects, and low-quality media merge cleanly over the untouched background.
- **Two-Pass Metal GPU ASCII Pipeline**
  - Mipmapped `64×128` `type2DArray` glyph atlas rendered once via `CoreText` (LRU-cached by ramp + font; resizing never rebuilds glyphs).
  - **Pass 1 (`asciiCellCompute`)**: Runs once per ASCII cell — 2×2 box filter, 4-neighbor edge sharpness, perceptual luminance curve, tone/gamma, glyph selection, stroke-brightness lift, and ambient underlay.
  - **Pass 2 (`asciiFragment`)**: FP16 (`half`) composite with early exit on unlit pixels and Apple Silicon TBDR `loadAction = .dontCare`.
  - **Color Depth & Modes**: `10-Bit P3` (default), `16-Bit HDR` (Extended P3), and `8-Bit sRGB`; **Full Color** (with optional Per-Pixel HD tint), 7 smooth 4-stop **Palettes** (`Cyberpunk`, `Sunset`, `Ocean`, `Synthwave`, `Thermal`, `Matrix`, `Amber`), **Tinted**, **Monochrome**, and **Inverted**.
  - **Typography & Tuning**: `Dense`, `Standard`, `Minimal`, `Blocks`, and `Custom` ramps; `Menlo`, `SF Mono`, `Monaco`, `Courier New`, and `Andale Mono`; Retina-aware density presets (`Ultra HD`, `HD`, `Balanced`, `Retro`), plus Brightness (`-1.0` to `+1.5`), Contrast, Gamma, Sharpness, Vibrancy, Ambient Underlay, and `Fit`/`Fill`.
- **Multi-Display Control**
  - **Automatic** (all connected monitors, including hot-plugs) or **Manual** per-display ON/OFF toggles keyed by stable hardware UUID (turning a monitor off tears down its window to reveal the native wallpaper at 0% GPU cost).
  - **Mirror**, **Span** (one continuous wallpaper overlapped seamlessly across multiple displays via normalized UV slicing), and **Per Display** (independent photo/GIF/video sessions per monitor).
- **Battery, Thermal & Memory Governance**
  - **Under 200 MB Total RAM**: Default `64 MB` isotropic NV12 RAM Replay Cache (`>= 640 px` HD quality floor, zero vertical squashing; presets: `Off / 32M / 48M / 64M / 96M`). Long HD/4K videos that cannot fit at `>= 640×360` within budget automatically stay on full-resolution zero-copy `VideoFrameProvider` instead of degrading quality.
  - **Up to 120 Hz ProMotion**: `NSScreen.displayLink` driver defaulting to `30 Hz`, paced strictly to `min(effectiveFPS, sourceNativeFPS)`.
  - **Smart Pausing**: Automatically pauses on display sleep, screen lock, `>= 85%` usable desktop occlusion (excluding Menu Bar and Dock via `NSScreen.visibleFrame` + `CGWindowListCopyWindowInfo` — no Screen Recording permission required; reacts immediately on app/Space switches and suspends polling when idle), and throttles to `<= 15 FPS` (or pauses) in Low Power Mode.
- **Lock Screen Sync, Launch at Login & Live Diagnostics**
  - Renders crisp Display P3 ASCII snapshot PNGs and registers them via `NSWorkspace.setDesktopImageURL` so your ASCII wallpaper stays visible on the macOS Lock Screen and at startup (with automatic backup/restore of your original wallpaper and rotated filenames to bypass `WallpaperAgent` caching).
  - **Launch at Login** uses `SMAppService.mainApp` inside a `.app` bundle or a per-user `LaunchAgent` plist (`com.floatingchar.app.plist`) for standalone SwiftPM builds.
  - Menu bar agent app (`LSUIElement`) with custom vector template logo, detachable floating translucent Inspector window, and a **Settings** tab showing live CPU%, physical memory (MB), GPU ms/frame, live FPS, and version number.

---

## Performance & Memory Benchmarks

Measured in release mode on Apple Silicon with a dual-display setup (`3440×1440` + `1540×720`) using `TASK_VM_INFO.phys_footprint` (matching macOS Activity Monitor):

| Scenario | RAM Bank / Pipeline | Total Process RAM |
| :--- | :--- | :--- |
| Baseline (`NSApp` + renderer + 2 windows) | — | **10.3 MB** |
| Static 4K photo (`DeadBeauty.jpg`, 2 displays) | `1600×900` | **70.3 MB** |
| Built-in presets (`Sakura`, `Anime`, `Aurora`, `Fireblade`) | Live GPU (`1.19–1.40 ms/frame` @ `1080p`, `#000000` bg) | **< 40 MB** |
| Short HD/4K loops (`8–12s`, `64–96M` isotropic NV12) | `>= 640×360` square pixels (zero vertical squash) | **< 200 MB** |
| Long HD/4K videos (`> budget` at `>= 640×360`) | Automatic full-res zero-copy `VideoFrameProvider` fallback | **< 200 MB** |

> Built-in presets render directly on pure `#000000` black with zero colored cell underlays and explicit `gradient2d(dfdx, dfdy)` mipmap sampling (zero cell-boundary seams). During steady-state video replay (`2560×1440` 10-bit Display P3 @ `30 FPS`, `cellWidth = 7.0`), GPU frame time measured **0.55–0.68 ms/frame** with single-core CPU around **1.7–2.5%**.

---

## Architecture

```mermaid
flowchart TD
    UI["FloatingCharShell / App (MenuBarExtra, Inspector, Settings, SystemMonitor)"]
    Core["FloatingCharCore (Grid Math, Ramps, RAMFrameBankPlanner, PlaybackGovernor)"]
    Media["FloatingCharMedia (StaticPhotoLoader, MediaPreEncoder, VideoFrameProvider, GIFDecodeActor)"]
    Renderer["FloatingCharRenderer (CoreText 2DArray Glyph Atlas, Two-Pass Metal Shader)"]

    UI --> Core
    UI --> Media
    Media -->|"NV12 / RGBA8 2DArray or zero-copy CVPixelBuffer"| Renderer
    Core -->|"Uniforms, ViewportRegion, FPS cap"| Renderer
    Renderer -->|"Double-buffered CAMetalLayer per NSScreen"| UI
```

### Repository Layout

```text
Package.swift                          # Swift 6 / macOS 14+ manifest (zero external deps)
Sources/
  FloatingCharCore/                    # Pure ASCII math, ramps, BuiltInWallpaperPreset, RAM planner, PlaybackGovernor
  FloatingCharRenderer/                # CoreText glyph atlas, ASCIIRenderer, Fireblade3DRenderer (3D CBR1000RR-R)
    Resources/ASCIIShader.metal        # Two-pass ASCII, procedural presets & 3D Fireblade shaders
    Resources/anime_open.png           # Pixel-aligned blinking Anime Girl portrait (open eyes, #000000 bg)
    Resources/anime_closed.png         # Pixel-aligned blinking Anime Girl portrait (closed eyes, #000000 bg)
  FloatingCharMedia/                   # StaticPhotoLoader, MediaPreEncoder, VideoFrameProvider, GIFDecodeActor
  FloatingCharShell/                   # DesktopWindowController, LockScreenWallpaperSync, LaunchAtLoginManager,
                                       # SystemMonitor, PerformanceMonitor, WallpaperCoordinator, SwiftUI views
  FloatingCharApp/                     # @main LSUIElement MenuBarExtra entrypoint
Tests/
  FloatingCharCoreTests/               # Deterministic unit tests
  FloatingCharRendererTests/           # Headless GPU offscreen render & 10-bit/16-bit tests
  FloatingCharMediaTests/              # PNG/GIF/MOV fixture integration & error tests
  FloatingCharShellTests/              # Window spec, popover layout, Lock Screen sync & coordinator tests
docs/                                  # Shared engineering journal & architecture docs
```

---

## Requirements

- **macOS 14.0+** (Sonoma or newer)
- **Swift 6.0+** (Xcode 16+ or Swift toolchain)
- Apple Silicon or Metal-capable Mac

---

## Download & Install (`.dmg`)

1. Download **`Floating-Char-1.11.1.dmg`** from [GitHub Releases](https://github.com/JuhilKBhatt/Floating-Char/releases).
2. Open the `.dmg` and drag **Floating-Char.app** into **Applications**.
3. Launch **Floating-Char** from Applications (appears in the top menu bar).

> **First-launch note (ad-hoc signed build):** If macOS says the developer cannot be verified, open **System Settings → Privacy & Security** and click **Open Anyway** (or run `xattr -cr /Applications/Floating-Char.app`).

---

## Build from Source & Package `.app` / `.dmg`

```bash
# Clone the repository
git clone https://github.com/JuhilKBhatt/Floating-Char.git
cd Floating-Char

# Build and run the full automated test suite (58 tests)
swift build && swift test

# Run the menu bar desktop wallpaper app directly
swift run FloatingCharApp

# Package standalone Floating-Char.app and Floating-Char-<version>.dmg into dist/
./scripts/build-dmg.sh
```

> To sign with a Developer ID certificate instead of ad-hoc signing, pass `CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./scripts/build-dmg.sh`.

### Lock Screen Note

macOS hides third-party desktop windows while locked and during boot. Floating-Char automatically syncs a static Display P3 ASCII snapshot to your system wallpaper so it remains visible there.

> If you have a separate **Screen Saver** configured in **System Settings → Wallpaper / Screen Saver** (such as *Macintosh* or an *Aerial* override), macOS displays that screen saver instead of the synced desktop wallpaper. Switch away from the separate Screen Saver override and click **Sync Now** in **Settings → System & Lock Screen** to show the ASCII wallpaper on the Lock Screen.

---

## Testing

Every core feature ships with automated tests covering grid math, playback throttling, RAM budgeting, GPU offscreen rendering, media decoding, multi-display lifecycle, popover sizing, LaunchAgent management, and Lock Screen snapshot sync:

```bash
swift test
```

Optionally drop local `.png`, `.jpg`, `.gif`, `.mp4`, or `.mov` wallpapers into `Tests/Fixtures/` (gitignored) to include them in integration decode-and-render tests.

---

## Documentation

- [`docs/JOURNAL.md`](docs/JOURNAL.md) — Shared goals, architectural decisions, and chronological progress log
- [`docs/architecture-and-roadmap.md`](docs/architecture-and-roadmap.md) — Feature list, architecture overview, and roadmap
- [`AGENTS.md`](AGENTS.md) — Engineering guidelines, performance constraints, and Gitflow conventions

---

## License

Licensed under the [Apache License 2.0](LICENSE).
