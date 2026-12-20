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

- **v1.0 MVP Complete**: All 4 SwiftPM modules, `FloatingCharApp` menu-bar shell, and 20 automated tests are green and promoted to `main`.
- Next candidates (Post-v1 roadmap): per-display independent media, Launch at Login (`SMAppService`), preset library & custom font picker, drag-and-drop playlists, and notarized `.dmg` / Homebrew distribution.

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
