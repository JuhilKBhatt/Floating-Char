# AGENTS.md

## Project Overview

**Floating-Char** is a macOS live desktop background application that converts photos, GIFs, and videos into real-time ASCII art rendered on the desktop wallpaper layer.

---

## Core Engineering Guidelines

### 1. Clean, Minimal Code
- Favor simple, readable, idiomatic code over clever or deeply layered abstractions.
- Do not introduce speculative interfaces, unused configuration hooks, or dead code.
- Prefer native macOS / standard frameworks (e.g., `AppKit`, `SwiftUI`, `AVFoundation`, `ImageIO`, `CoreGraphics`, `Metal` / `CoreText`) over third-party dependencies unless an external package clearly saves significant complexity.
- Keep responsibilities separated:
  - **Media Decoding**: Extracting frames and timing from static images, animated GIFs, and video streams.
  - **ASCII Engine**: Luminance/color sampling, aspect-ratio cell scaling, and character-ramp mapping (pure, deterministic, and UI-independent).
  - **Desktop Renderer & App Shell**: macOS desktop-level `NSWindow` management (multi-display, Spaces), playback loop, and menu bar / preferences UI.
- Handle invalid, corrupt, or unsupported media gracefully without crashing.

### 2. Live Background Performance
- Because a live desktop background runs continuously, treat CPU, GPU, memory, and battery impact as first-class constraints.
- Reuse frame/character buffers inside tight playback loops instead of allocating per frame.
- Cap frame rates sensibly (matching source media FPS or user limits) and pause or throttle rendering when displays sleep, the session locks, or the desktop is not visible.

---

## Mandatory Testing Policy

- **Every new feature, pipeline stage, or bug fix MUST include automated tests** that verify the behavior. A feature is not complete without test coverage.
- Keep core ASCII conversion, grid sizing, character-ramp mapping, frame timing, and media decoding logic decoupled from `NSWindow` display state so they can be exercised via fast, deterministic unit and integration tests.
- Always run the full build and test suite and ensure **all tests pass** before considering a task done or pushing changes.

---

## Git & Repository Workflow

- **Free to Use Git & Push**: Agents are authorized to stage, commit, branch, and push (`git push`) directly to the remote repository without asking for confirmation each time.
- **Verify Before Pushing**: Run the build and test suite before committing and pushing so `main` stays green.
- **Commit Hygiene**: Keep commits focused and atomic with clear, descriptive messages explaining what changed and why.
- **Safety Boundary**: Avoid destructive history operations (such as `git push --force` or `git reset --hard` on shared branches) unless explicitly requested by the user.
- **Secrets & Media Bloat**: Never commit secrets, credentials, signing certificates, or large unoptimized test videos unless explicitly intended as tracked test fixtures.

---

## Documentation & Shared Journal (`docs/`)

The `docs/` directory holds project documentation and a shared engineering journal so sessions never lose track of goals or past decisions:

- **Read First**: At the start of every session or multi-step task, read `docs/JOURNAL.md` (and `docs/README.md` as needed) to align with the north-star goals, current focus, and prior architectural decisions.
- **Update Before Finishing**: When completing a feature, milestone, or significant architectural decision, update `docs/JOURNAL.md` (check off milestones, refresh **Current Focus**, and prepend a brief dated entry to **Progress Log**).
- **Technical Documentation**: Store durable architecture, pipeline, and feature docs in `docs/` and keep `docs/README.md` indexed and up to date with code changes.

---

## Keeping This File Current

When initializing or updating the build system (e.g., Swift Package Manager `Package.swift` or Xcode project), document the exact build, run, and test commands (such as `swift test` or `xcodebuild test`) and top-level directory layout in this file so future agent sessions have accurate one-command verification steps.
