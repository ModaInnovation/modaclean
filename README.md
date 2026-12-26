<div align="center">
  <img src="Resources/modaClean.png" width="84" alt="modaClean app icon" />
  <h1>modaClean</h1>
  <p>
    <strong>Free, open-source macOS disk cleaner built for developers &amp; AI coding workflows</strong><br />
    Cleans leftover git worktrees, scratch copies, duplicate dependencies, and caches left by Claude Code, Codex, Cursor, and more.
  </p>
  <p>
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-Apache_2.0-blue.svg" alt="License: Apache 2.0" /></a>
    <a href="#requirements--installation"><img src="https://img.shields.io/badge/macOS-15%2B_Apple_Silicon-black.svg" alt="macOS 15+ Apple Silicon" /></a>
    <a href="https://modainnovation.com/downloads/modaclean"><img src="https://img.shields.io/badge/Download-macOS_App-2ea44f.svg" alt="Download modaClean for macOS" /></a>
  </p>
  <p>
    <a href="https://modainnovation.com/downloads/modaclean"><strong>Download for Mac</strong></a> ·
    <a href="https://modainnovation.com/modaclean">Product Page</a> ·
    <a href="https://modainnovation.com/guides/clean-up-agent-worktrees">Agent Worktree Cleanup Guide</a> ·
    <a href="README.zh-CN.md" lang="zh-CN">简体中文</a>
  </p>
</div>

---

**modaClean** is a native Swift/SwiftUI macOS disk cleaner and free, open-source **CleanMyMac alternative** designed for software engineers and AI-assisted development. It runs read-only scans on demand (with optional auto-scan on launch in **General**), explains why every item is safe or risky to remove, and never deletes unsaved Git work without your confirmation.

## Why modaClean

Standard Mac cleaners are built around consumer caches and system logs. When you run AI coding agents and parallel build toolchains all day, disk bloat looks different—and deleting the wrong folder can destroy hours of work:

- **Generic cleaners do not understand Git worktrees or unsaved code.** Removing an agent's temporary workspace or linked worktree blindly can wipe uncommitted edits, untracked files, Git stashes, or unpushed local commits. `modaClean` runs read-only Git inspections (with hooks and `fsmonitor` disabled) before classifying any repository or worktree.
- **Duplicate dependencies pile up across agent sandboxes.** Parallel worktrees and scratch copies each pull their own `node_modules`, `.venv`, Rust `target`, Swift `.build`, and framework caches. `modaClean` identifies project-backed build outputs alongside package caches, Xcode data, and local AI model weights.
- **Agent-aware and process-aware.** `modaClean` recognizes workspaces and leftovers under `.claude`, `.codex`, `.cursor`, `.gemini`, `/private/tmp`, and Claude Code / Codex session logs and Orca workspaces—without reading file contents or chat transcripts—and marks directories currently open in a running process as **In use**.
- **Verified backup before cleaning unsaved work.** When a worktree or scratch copy still contains uncommitted or unpushed changes, **Save the work, then clean** archives the folder (excluding rebuildable artifacts), extracts and SHA-256 verifies every file against the original, flushes the archive to disk, and only then moves the original to the Trash.

## Key Features

### AI Agent & Developer Cleanup (`Dev & AI` mode)

- **AI coding workspaces & worktrees**: Finds linked Git worktrees, scratch/temp copies (`scratch`, `tmp`, `temp`, `/private/tmp`, and known tool leftovers like `go-build*` / `bunx-*`), browser code-signing clones, and agent directories (`.claude`, `.codex`, `.cursor`, `.gemini`).
- **Project-verified build artifacts & dependencies**: Detects `node_modules`, `.next`, `.nuxt`, `.turbo`, `.svelte-kit`, `.parcel-cache`, `.venv`/`venv`, Rust `target`, Swift `.build`, and `.gradle` only when the matching project manifest (`package.json`, `pyproject.toml`, `requirements.txt`, `setup.py`, `Cargo.toml`, `Package.swift`, `build.gradle*`) is present—and checks inside them for Git-tracked files or nested editable repositories.
- **Toolchain caches, Xcode data & local AI models**:
  - **Package & build caches**: Go (`go-build`, `go/pkg/mod`), Bun, npm, pnpm, Yarn, pip, Poetry, uv, Cargo, Gradle, Homebrew, CocoaPods, SwiftPM, Xcode DerivedData, and Playwright browsers.
  - **Xcode data**: Previews, CoreSimulator caches, XCTest Devices, iOS/watchOS/visionOS/tvOS DeviceSupport, and Archives.
  - **Local AI models**: Hugging Face Hub (`~/.cache/huggingface/hub`), LM Studio, Ollama (`~/.ollama/models`, with shared-blob awareness), and PyTorch Hub.

### Verdicts, Safety & Restoration

- **Four verdicts with explicit reasons**:
  - **Safe to clean**: Rebuildable artifacts and caches, worktrees where all work is pushed or merged, known tool leftovers, eligible app/browser caches, logs, and installers older than 7 days.
  - **Needs a look**: Non-Git folders, loose files outside repositories, recently changed items (< 24 hours), costly-to-redownload caches or AI models, Xcode data, ignored files, and locked worktrees.
  - **Has unsaved work**: Uncommitted changes, untracked files, unpushed local commits, stashes, hidden changes (`assume-unchanged` / `skip-worktree`), repositories without a remote, repositories with attached worktrees, or repositories lending Git objects via `alternates`.
  - **In use**: Folders with an active process working directory or open file descriptor, or caches/logs tied to a running app or browser.
- **Save the work, then clean**: Packs unsaved work into a compressed Apple Archive (`.aar`) in `~/Library/Application Support/modaClean/Rescued`, unpacks and verifies every file's path, permissions, symlink target, and SHA-256 digest before moving the original to the Trash.
- **Worktree-safe detach & reconnect**: Pins dangling commits and locks worktree state when saving, detaches branches so they can be checked out elsewhere, and reconnects/unlocks worktrees on restore.
- **Pre-clean re-verification & APFS-true sizes**: Re-checks every target's inode, symlink ancestors, Git status, and process activity right before acting—skipping anything that changed since the scan. Space shared via APFS clones or hard links is counted only when every copy referencing it is removed together.
- **Unified History**: Same-volume rebuildable outputs are deleted directly, Trash items in System Junk require explicit confirmation and are permanently deleted (not restorable from **History**), and everything else—including cross-volume rebuildable outputs—moves to the Trash. Restore trashed items, saved archives, or uninstalled app batches directly from **History**.

### Space Insight, Apps & Mac Cleanup

- **Overview space map**: Interactive treemap visualizing how much space each item frees—hover for path and size, click any tile to inspect it.
- **Folder Sizes**: View-only, largest-first breakdown across your Home folder and `/Applications` (with optional Full Disk Access guidance for protected Library containers).
- **Apps & Related-File Uninstaller**: Adds up each installed app's true footprint (app bundle + caches/logs + Library data across `Application Support`, `Containers`, `Group Containers`, `Preferences`, `HTTPStorages`, `WebKit`, `Saved Application State`, and `LaunchAgents`), lists unclaimed Library leftovers, cleans app caches, or moves an app and its sole-owned Library files to the Trash together—skipping shared files, Apple system apps, root-owned apps, and running apps—with batch restore in **History**.
- **Mac cleanup mode**:
  - **System Junk**: App caches, strict cache-only browser directories (Safari, Chrome, Arc, Brave, Edge, Firefox `cache2` only, Vivaldi, Opera—never cookies or logins; hard denylist protects Apple system caches, cloud sync clients, 1Password, and JetBrains), app logs (skipping logs touched in the last 5 minutes), old `.dmg`/`.pkg` installers in Downloads (> 7 days), and Trash review.
  - **Large & Old Files**: Finds files 50 MB+ filterable by size, age, and category, while protecting tracked or unsaved files inside Git repositories.
  - **Custom Folder**: Inspect any user-selected folder—including external volumes under `/Volumes`—with full Git, artifact, and large-file analysis while blocking protected system roots.
- **Read-only CLI scanner**: Run headless scans for `dev`, `mac`, or a custom folder with optional `--json` output.

## Comparison

| Capability | modaClean | Commercial Mac Cleaners (e.g. CleanMyMac) | Manual CLI (`git worktree` / `rm`) |
| :--- | :--- | :--- | :--- |
| **Price & License** | Free & open source (Apache 2.0) | Paid subscription or license (closed source) | Free (built-in tools) |
| **AI agent & worktree awareness** | Built-in detection for `.claude`, `.codex`, `.cursor`, `.gemini`, linked worktrees, scratch copies & local AI models | Focused on general macOS caches and apps; no native AI coding worktree model | Manual discovery per tool and directory |
| **Unsaved Git work protection** | Checks uncommitted edits, untracked files, stashes, local commits & object alternates; SHA-256 verified backup before removal | Treats dev/temp folders as generic files | Manual `git status` per repo; `rm -rf` is irreversible |
| **APFS clone & hard-link accuracy** | Counts shared data only when all copies are removed together | Varies by tool | Standard `du` double-counts APFS clones |
| **App footprint & uninstall** | App + caches + Library data, sole-owned related files moved to Trash with History restore | Supported (varies by product) | Manual hunting in `~/Library` |
| **Privacy & telemetry** | 100% local, zero telemetry, no account required | Vendor telemetry & account/licensing vary | 100% local |
| **Platform** | macOS 15+ (Apple Silicon), native Swift/SwiftUI | macOS (version/architecture support varies) | Cross-platform terminal |

## Requirements & Installation

- **System requirements**: **macOS 15 (Sequoia) or later** on **Apple Silicon** (M1 or newer).
- **Git recommended**: `modaClean` uses your local Git binary (Xcode Command Line Tools or Homebrew Git) to check for unsaved work. If Git is not installed, repositories are left untouched.

### Standalone Download

1. Download the latest release from the [modaClean Download Page](https://modainnovation.com/downloads/modaclean) (or [direct DMG](https://modainnovation.com/modaclean/download)).
2. Open the `.dmg` and drag **modaClean** to **Applications**.
3. Launch **modaClean** from **Applications**.

### Install via Moda Hub

Prefer one place to install and update all Moda apps? Download [Moda Hub](https://modainnovation.com/modahub/download) or browse all releases at [modainnovation.com/downloads](https://modainnovation.com/downloads).

### Known Limits

- Detecting unsaved work requires Git; without it, every repository is left alone.
- Cross-repository Git object borrowing (`alternates`) is detected only when both repositories are within the scanned folders.
- Saving a linked worktree leaves a locked worktree record in its main repository; restoring it from **History** unlocks and reconnects it.

## Build from Source & Contributing

Requires **Xcode 26.3 or later** on macOS 15+ (Apple Silicon).

```bash
# Run the test suite
bash Tests/run.sh

# Build the release binary
swift build -c release
```

### Headless CLI Scan (Read-Only)

```bash
swift run -c release modaClean scan [--mode dev|mac] [--folder <path>] [--large-min-mb <n>] [--json] [--all]
```

### Developer & UI Testing Helpers

```bash
# Export screenshots of every page for visual review
MODACLEAN_RENDER=/tmp/shots swift test --filter testRenderPages
```

In debug builds, setting `MODACLEAN_SANDBOX=<folder>` restricts scanning and cleaning to `home` and `tmp` inside that folder.

### Privacy & Security

- **Local-first, zero telemetry**: `modaClean` requires no account and collects no analytics.
- **No content inspection**: Scanning never reads source file contents or AI conversation transcripts (only the `"cwd"` path header in Claude Code / Codex session logs is read to map workspace folders).
- **Conservative defaults**: `Desktop`, `Documents`, and `Downloads` are skipped until you opt in, and iCloud/dataless file materialization is disabled so scanning never triggers cloud downloads. Full Disk Access is optional and only needed to measure protected Library containers in **Folder Sizes** / **Apps** or inspect the Trash.
- **Optional update checks**: The only network request is Sparkle update checking (with system profiling disabled), which can be turned off in **Updates**.

### Contributing

Bug reports and pull requests are welcome. Verdict rules live in [`Sources/CleanCore/Judge.swift`](Sources/CleanCore/Judge.swift) and hard safety boundaries live in [`Sources/CleanCore/SafetyPolicy.swift`](Sources/CleanCore/SafetyPolicy.swift). When changing classification rules, add tests in `Tests/CleanCoreTests` covering cases that must **not** be marked safe to clean.

### License

Licensed under the [Apache License 2.0](LICENSE).

## Part of the Moda Innovation Suite

**modaClean** is part of [Moda Innovation](https://modainnovation.com) — a free, open-source suite of native Apple Silicon macOS utilities, installable individually or together via [Moda Hub](https://modainnovation.com/modahub/download).

| App | What it does | Links |
| :--- | :--- | :--- |
| **modaClean** | Developer & AI coding disk cleaner, folder size map, and related-file app uninstaller | [Website](https://modainnovation.com/modaclean) · [GitHub](https://github.com/ModaInnovation/modaclean) |
| **modaBar** | Menu bar icon manager with search, notch support, and multi-display handling | [Website](https://modainnovation.com/modabar) · [GitHub](https://github.com/ModaInnovation/modabar) |
| **modaShot** | Native screenshot, scrolling capture, annotation, OCR, GIF, and screen recording tool | [Website](https://modainnovation.com/modashot) · [GitHub](https://github.com/ModaInnovation/modashot) |
| **modaTile** | Window manager with drag snapping, keyboard shortcuts, custom layouts, and window groups | [Website](https://modainnovation.com/modatile) · [GitHub](https://github.com/ModaInnovation/modatile) |
| **modaPaste** | Local-first clipboard manager with searchable history, pinned items, and quick paste | [Website](https://modainnovation.com/modapaste) · [GitHub](https://github.com/ModaInnovation/modapaste) |
| **modaNitor** | Mac system monitor that explains why your Mac is slow, won't sleep, or lacks power | [Website](https://modainnovation.com/modanitor) · [GitHub](https://github.com/ModaInnovation/modanitor) |

---

<sub>Other product names are trademarks of their respective owners. Moda Innovation is not affiliated with them.</sub>
