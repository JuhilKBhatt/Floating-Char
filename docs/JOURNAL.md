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
- [ ] **Project Scaffold & Test Harness**: Initialize the macOS app / Swift package structure with a fast, automated test suite.
- [ ] **ASCII Conversion Engine**: Pure, tested luminance/color sampling, cell aspect-ratio scaling, and configurable character ramps.
- [ ] **Media Decoding Pipeline**: Support static photos, animated GIFs (frame delays/looping), and video streams with graceful error handling.
- [ ] **macOS Desktop Wallpaper Renderer**: Render live ASCII output at the desktop background window level across displays and Spaces with low CPU/GPU overhead.
- [ ] **Power & Visibility Throttling**: Reuse frame buffers, cap FPS, and pause rendering on display sleep, screen lock, or full desktop occlusion.
- [ ] **App Shell & Controls**: Menu bar control / preferences UI to pick media sources, adjust character density/style, and toggle playback.

---

## Current Focus

- Initialize the macOS project structure and test target, then implement and unit-test the core ASCII conversion engine.

---

## Key Decisions

- **Native-first stack**: Prefer standard macOS frameworks (`AppKit`, `SwiftUI`, `AVFoundation`, `ImageIO`, `CoreGraphics`, `Metal` / `CoreText`) over third-party dependencies to keep the app small and efficient.
- **Strict layer separation**: Keep Media Decoding and the ASCII Engine decoupled from `NSWindow` / UI code so every feature can be verified with deterministic automated tests.
- **Mandatory tests**: No feature or bug fix is complete without automated test coverage passing cleanly.

---

## Progress Log

### 2026-12-20 — Repository & Shared Journal Setup
- **Completed**:
  - Added `.gitignore` with baseline OS, editor, log, secret, and temp-file exclusions.
  - Authored `AGENTS.md` defining clean-code principles, performance constraints, mandatory testing, and git push workflow.
  - Created `docs/` with `docs/README.md` and `docs/JOURNAL.md` to track project goals, architectural decisions, and session progress alongside technical documentation.
- **Next**:
  - Set up the Swift / macOS build & test scaffold and update `AGENTS.md` and `.gitignore` with exact build/test commands and Swift/Xcode artifacts.
