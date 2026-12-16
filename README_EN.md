<div align="center">

<img src="docs/assets/app-icon.png" alt="Folio App Icon" width="116" height="116" />

# Folio

**A Modern Native macOS File Manager — Built Like an Official "Finder Pro" for Power Users**

*Pure Swift 6 · SwiftUI + AppKit Hybrid · Zero Third-Party Dependencies · Dual-Pane · Tree Guides · True `⌘X` Cut · Unified VFS · Synced PTY Terminal*

<p>
  <a href="https://github.com/15674852801/Folio/releases/latest"><img src="https://img.shields.io/badge/Release-v1.4.1-0A84FF?style=for-the-badge&logo=github&logoColor=white" alt="Release v1.4.1" /></a>
  <a href="https://www.apple.com/macos/"><img src="https://img.shields.io/badge/macOS-15.0%2B-000000?style=for-the-badge&logo=apple&logoColor=white" alt="macOS 15+" /></a>
  <a href="https://www.swift.org/"><img src="https://img.shields.io/badge/Swift-6.0-F05138?style=for-the-badge&logo=swift&logoColor=white" alt="Swift 6.0" /></a>
  <img src="https://img.shields.io/badge/Dependencies-Zero-6366F1?style=for-the-badge" alt="Zero Dependencies" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-22C55E?style=for-the-badge" alt="MIT License" /></a>
</p>

<p>
  <a href="README.md">简体中文</a> · <strong>English</strong> · <a href="CHANGELOG.md">Changelog</a>
</p>

<p>
  <a href="#-download--install">Download &amp; Install</a> ·
  <a href="#-preview">Preview</a> ·
  <a href="#-folio-vs-apple-finder">vs Finder</a> ·
  <a href="#-key-features">Features</a> ·
  <a href="#-keyboard-shortcuts">Shortcuts</a> ·
  <a href="#-architecture">Architecture</a> ·
  <a href="#-build-from-source">Build from Source</a> ·
  <a href="#-roadmap">Roadmap</a>
</p>

<br />

<img src="docs/assets/hero-showcase.jpg" alt="Folio Hero Showcase — Adaptive Light & Dark Mode" width="100%" />

</div>

<br />

> [!TIP]
> **🎉 Folio `v1.4.1` is out!** Ships a brand-new **zero-dependency native ZIP reader & filename decoder (`ZIPArchiveReader` + `ArchiveFilenameDecoder`)** that eliminates octal/hex-escaped and Windows GBK/CJK garbled ZIP filenames, adds **auto-detection + per-archive toolbar encoding override**, safe duplicate & case-folding disambiguation, and pausable/cancellable extraction, alongside a **full-codebase reliability & data-safety overhaul** across local/remote transfers, atomic undo/redo, SFTP/WebDAV/S3/SMB providers, update relaunch gating, and transactional release packaging (1,061 automated tests passing). Grab `Folio-v1.4.1-macos-arm64.dmg` from [GitHub Releases](https://github.com/15674852801/Folio/releases/latest) (or update in-app via the built-in GitHub auto-updater) and read the full [Changelog](CHANGELOG.md).

---

## ✨ Folio vs. Apple Finder

Folio preserves macOS muscle memory and native smoothness without Electron bloat, while solving the everyday power-user gaps Finder has left open for years:

| Feature | Apple Finder | **Folio** |
| :--- | :---: | :---: |
| True `⌘X` Cut (50% Ghost State + `Esc` to cancel + `⌘Z` Undo) | ❌ Hidden `⌘⌥V` only | ✅ **Native** |
| Instant Single / Dual-Pane Split (`⌘\` + Focus Glow Bar + Cross-Pane Drag) | ❌ No | ✅ **Native** |
| Windows-style 1px Multi-Level Tree Guide Lines (`├─` / `└─`) | ❌ No | ✅ **Native** |
| Level-1 Context Menu: Copy Path / Shell-Escaped Path / New File / Terminal & Editor | ❌ Buried or missing | ✅ **1st-Level Direct** |
| Dedicated Transfer Queue (Live Speed, Pause/Resume/Cancel, Conflict Diff, Undo/Redo) | ⚠️ Basic dialog | ✅ **Dedicated Engine** |
| Virtual Archive Browsing (native ZIP central-directory reader; TAR / GZ / BZ2 / XZ / 7z via `bsdtar`; browse & preview without extracting; external opens use independent working copies) | ❌ Extract only | ✅ **Unified VFS** |
| Remote Protocols (**SFTP / WebDAV / S3 / Aliyun OSS / Cloudflare R2 / SMB** + Keychain) | ⚠️ Basic SMB only | ✅ **Unified VFS** |
| Embedded Interactive `zsh` PTY Terminal (`tcgetpgrp` + OSC 7 Bidirectional Sync) | ❌ No | ✅ **Built-in** |
| Visual Batch Rename (Regex, Case Styles, Sequences, Date Tokens, Live Diff, Undo) | ⚠️ Basic replace | ✅ **Full Engine** |
| Global Fuzzy Command Palette (`⌘K`) & Custom `Enter` Key Preset (Rename vs. Open) | ❌ No | ✅ **Full Support** |
| One-Click Default File Viewer Takeover (`NSFileViewer`) & Instant Finder Restore | — | ✅ **Safe Toggle** |

---

## 🖼️ Preview

<table>
  <tr>
    <td width="50%">
      <img src="docs/assets/preview-tree-inspector.jpg" alt="Hierarchical Tree & Enhanced Inspector" width="100%" />
      <p align="center"><b>Hierarchical Tree & Enhanced Inspector</b><br/><sub>1px tree guides · code preview · SHA-256 checksum · 1-click path copy</sub></p>
    </td>
    <td width="50%">
      <img src="docs/assets/preview-dual-pane.jpg" alt="Instant Dual-Pane & Cross-Pane Drag" width="100%" />
      <p align="center"><b>Instant Dual-Pane & Cross-Pane Drag</b><br/><sub>Toggle with <code>⌘\</code> · 2pt accent focus bar · effortless file triage</sub></p>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <img src="docs/assets/preview-transfer-queue.jpg" alt="Dedicated Transfer Queue" width="100%" />
      <p align="center"><b>True <code>⌘X</code> Cut & Transfer Queue</b><br/><sub>Ghost cut feedback · pause/resume/cancel · cross-VFS streaming</sub></p>
    </td>
    <td width="50%">
      <img src="docs/assets/preview-batch-rename.jpg" alt="Visual Batch Rename" width="100%" />
      <p align="center"><b>Visual Batch Rename & Live Diff</b><br/><sub>Regex · sequences · date tokens · collision checks & <code>⌘Z</code> undo</sub></p>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <img src="docs/assets/preview-terminal.jpg" alt="Embedded Synced PTY Terminal" width="100%" />
      <p align="center"><b>Embedded Synced PTY Terminal</b><br/><sub>Live <code>zsh</code> session · idle-safe auto <code>cd</code> · ANSI color rendering</sub></p>
    </td>
    <td width="50%">
      <img src="docs/assets/preview-remote-vfs.jpg" alt="Unified Remote VFS" width="100%" />
      <p align="center"><b>Unified VFS: SFTP / S3 / WebDAV / SMB</b><br/><sub>macOS Keychain credentials · same dual-pane workflow across local & cloud</sub></p>
    </td>
  </tr>
</table>

---

## 🚀 Key Features

- **Native Hybrid Performance (`SwiftUI` + `AppKit`)**: Modern floating glass-island chrome, fluid multi-tab strip, sidebar, inspector, and sheets in SwiftUI; high-density virtualized browsing powered by AppKit `NSOutlineView` (expandable tree + 1px guide lines), `NSCollectionView` (grid + 48–160pt live zoom slider), `MillerColumnsView`, and native `QLPreviewPanel`.
- **Complete File Operations Loop**: True `⌘X` ghost cut (`CutboardState` + `NSPasteboard` interop), concurrent streaming `TransferQueueEngine`, side-by-side `ConflictResolver`, atomic `UndoTransactionManager` (`⌘Z` / `⌘⇧Z`), and pure-functional `BatchRenameEngine`.
- **Unified Virtual File System (VFS)**: Consistent `FileURI` & `AsyncThrowingStream` interface across local disks (`file://`), virtual read-only archives (`archive://`), and remote servers (`sftp://`, `webdav://`, `s3://` with pure-`CryptoKit` AWS SigV4 for S3/OSS/R2, and `smb://`) with Keychain credential storage.
- **Archive Parsing (Native ZIP + `bsdtar`)**: `.zip` files are read natively from the central directory (ZIP64 and archive comments included) without extracting, with multi-encoding filename auto-detection (UTF-8 first, legacy round-trip validation, archive-level consensus, Info-ZIP Unicode Path extras) and a per-archive manual encoding switch (Auto / UTF-8 / GB18030(GBK) / Big5 / Shift-JIS / EUC-KR / CP437) that also applies to full extraction. Stored and deflated entries are streamed out natively with size and CRC32 validation. Mixed-compression-method ZIPs are still driven by the native reader: only members using an unsupported compression method (e.g. bzip2) are extracted individually by central-directory index or unique raw member name, validated against the declared size and CRC32, and placed at their planned path; an individual exotic member never hands the whole archive back to `bsdtar`. Encrypted ZIP entries are rejected with a clear error, and structurally damaged ZIPs or unsupported archive features fail explicitly instead of being retried as non-ZIP archives. TAR / GZ / BZ2 / XZ / 7z and other formats are indexed and extracted by the system `bsdtar` (libarchive). Single-file materialization for Quick Look or drag-out extracts on demand into a temp cache keyed by archive identity + entry path + encoding override + entry index and validated against a sidecar SHA-256, so large archives never need full extraction; remote or nested archives are first materialized into a temporary workspace under `TMPDIR/FolioArchiveWorkspaces/` (active workspaces are protected; expired or over-capacity ones are reclaimed). Right-click compress/extract is also supported (native/precise single-member flow for ZIP; `bsdtar` for other formats; always staged and committed atomically without overwriting existing destinations).
- **Independent Working Copies (External Open / Editors)**: Local files are handed to external apps from their original path. Archive members and remote files are streamed into an independent, writable temporary working copy (`TMPDIR/FolioWorkingCopies/<uuid>/<name>`, separate from the read-only preview cache `FolioArchiveCache`) before opening; a successful open shows the notice "已以临时副本打开（修改不会写回原压缩包）". Saving in the external app or editor only changes that temporary copy; edits never write back to the original archive or remote file. Old copies are reclaimed at launch and after opens with count and age limits (defaults: 30 copies, 7 days): copies opened during the session are registered as active and passed to cleanup, so active copies (like recent ones) are always protected; externally modified copies are never capacity-evicted and are only reclaimed once they are non-active and older than an extreme age limit (default ~7 days).
- **Remote I/O Model**: WebDAV (`PROPFIND`/`GET`/`PUT`/`MKCOL`/`MOVE`/`DELETE` via `URLSession`, Basic auth, `207 Multi-Status` per-entry validation) and S3/OSS/R2 (`ListObjectsV2` pagination with continuation-token validation + SigV4 signing) downloads stream into per-bookmark temp directories (`FolioRemoteTemp`) and are then exposed as read streams that delete their temp file on close/deinit; uploads stage locally to a temp file and stream from disk (S3 computes the payload SHA-256 incrementally for SigV4 so the whole body is never loaded into memory). SFTP uses `/usr/bin/sftp` batch commands (`ls`/`get`/`put`/`mkdir`/`rename`/`rm`) with password or SSH-key auth and a per-bookmark temp cache (`FolioSFTPCache`); SMB uses native macOS volume mounts. Credentials are stored in the macOS Keychain, and disconnecting closes the per-bookmark session and purges its temporary caches.
- **Developer-First Workflow**: Built-in `forkpty` interactive `zsh` drawer with `tcgetpgrp` idle detection and zero-touch temporary `ZDOTDIR` OSC 7 hooks (never edits your `~/.zshrc`), inline Git status badges, 1st-level Copy Path / Shell-Escaped Path, `⌘K` Command Palette, and auto-detection for **Terminal, iTerm2, Warp, Ghostty, Kitty, Alacritty, Cursor, VS Code, Xcode, Zed, and Sublime Text**.
- **Safe System Integration**: One-click `NSFileViewer` takeover & Apple Finder restore, non-destructive Full Disk Access status probe, configurable global hotkey, and custom New File templates (clean Finder-like Dock presence without cluttering the menu bar).

---

## ⌨️ Keyboard Shortcuts

<details>
<summary><b>Expand Default Keyboard Shortcuts (fully customizable in <code>⌘,</code> Settings)</b></summary>

<br />

| Category | Action | Default Shortcut |
| :--- | :--- | :--- |
| **Tabs & Panes** | New Tab / Close Tab / Reopen Closed Tab | `⌘T` / `⌘W` / `⌘⇧T` |
| | Previous / Next Tab | `⌘⇧[` / `⌘⇧]` |
| | Toggle Single / Dual-Pane Mode | `⌘\` |
| **Views & Panels** | List / Icon Grid / Miller Columns | `⌘⌥1` / `⌘⌥2` / `⌘⌥3` |
| | Toggle Sidebar / Right Inspector | `⌘⌥S` / `⌘⌥I` |
| | Toggle Embedded Synced Terminal | `⌘J` (or ``⌃` ``) |
| | Global Command Palette / Connect Remote Server | `⌘K` / `⌘⇧K` |
| | Show / Hide Hidden Dotfiles | `⌘⇧.` |
| **Navigation** | Back / Forward / Enclosing Folder | `⌘[` / `⌘]` / `⌘↑` |
| | Edit Path Bar / Go to Folder | `⌘L` / `⌘⇧G` |
| | Instant Filter / Global Spotlight Search | `⌘F` / `⌘⇧F` |
| **File Operations** | True Cut / Copy / Paste / Cancel Cut | `⌘X` / `⌘C` / `⌘V` / `Esc` |
| | Copy Absolute Path / Copy Shell-Escaped Path | `⌘⌥C` / `⌘⌥⇧C` |
| | New Folder / New Markdown File | `⌘⇧N` / `⌘⌥N` |
| | Open / Show Inspector / Duplicate / Batch Rename | `⌘O` / `⌘I` / `⌘D` / `⌘⇧R` |
| | Quick Look Preview | `Space` |
| | Move to Trash / Undo / Redo | `⌘⌫` / `⌘Z` / `⌘⇧Z` |

</details>

---

## 🧱 Architecture

Folio is structured as a modular **Swift 6.0 Package** with **zero external Swift dependencies**, cleanly separating UI, transfer transactions, system integration, and VFS storage backends:

```mermaid
flowchart TB
    App["FolioApp<br/>Main Window · Multi-Tab · Dual-Pane State · Inspector · Settings · MenuBar"]

    Views["FolioBrowserViews<br/>NSOutlineView Tree · NSCollectionView Grid<br/>Miller Columns · Quick Look · Context Menu"]
    TermSys["FolioTerminalAndSystem<br/>forkpty zsh PTY · ANSI Parser · External Tools<br/>Shortcuts · Global Hotkey · NSFileViewer"]
    Transfer["FolioTransfer<br/>Ghost Cutboard · Transfer Queue · Conflict Resolver<br/>Undo/Redo Transactions · Batch Rename Engine"]
    DS["FolioDesignSystem<br/>Semantic Colors · Tabular Typography · Dual Density<br/>Glass Island Surfaces · Spring Motion"]
    Core["FolioCore (Unified VFS)<br/>FileURI · FileSystemProvider · VFSRouter<br/>LocalFS · ArchiveFS · RemoteFS (SFTP/WebDAV/S3/SMB)"]

    App --> Views & TermSys & Transfer & DS & Core
    Views --> DS & Transfer & Core
    TermSys --> DS & Core
    Transfer --> Core
    DS --> Core
```

---

## 📥 Download & Install

### 1. Download Official Release (Recommended)
1. Grab `Folio-v1.4.1-macos-arm64.dmg` (or the `.zip` archive & `SHA256SUMS.txt`) from [**GitHub Releases (Latest)**](https://github.com/15674852801/Folio/releases/latest).
2. Open the DMG and drag `Folio.app` into **`/Applications`**.
3. **First-launch note (non-notarized open-source build)**: Because this release is ad-hoc signed rather than notarized with a paid Apple Developer ID, macOS Gatekeeper may warn on first launch. Clear the quarantine attribute once and open Folio normally:
   ```bash
   xattr -dr com.apple.quarantine /Applications/Folio.app
   ```

### 2. Built-In GitHub Auto-Updater
Folio ships with a pure-native, zero-dependency update engine under **Settings → About & Updates** (or **Check for Updates…** in the menu bar):
- Checks GitHub Releases automatically or on demand, displays full release notes, and lets you skip specific versions.
- Verifies downloaded archives strictly against `SHA256SUMS.txt` using streaming `CryptoKit` SHA-256.
- Safely backs up the current bundle, atomically replaces it in place (with automatic rollback on error), and relaunches into the new version.

---

## 🛠️ Build from Source

### Requirements
- **macOS 15.0 (Sequoia)** or later
- **Swift 6.0+** (Xcode Command Line Tools or Xcode 16+)

### Clone & Build Local `.app` Bundle

```bash
git clone https://github.com/15674852801/Folio.git
cd Folio

# Build Debug non-sandboxed bundle (outputs build/Folio.app with generated AppIcon.icns)
./scripts/build-app.sh

# Or build Release optimized bundle
./scripts/build-app.sh release

# Launch Folio
open build/Folio.app
```

### Developer ID Signing & Apple Notarization

Folio includes Hardened Runtime entitlements ([`scripts/Folio.entitlements`](scripts/Folio.entitlements)), a signing readiness checker, and an end-to-end notarized release pipeline:

```bash
# 1. Verify Developer ID Application certificate and notarytool Keychain profile
./scripts/check-signing.sh

# 2. Build, Developer ID sign, notarize, staple, and Gatekeeper-verify release artifacts
./scripts/package-release.sh --notarize 1.4.1 9

# Optional: build a Universal Binary (arm64 + x86_64) notarized release
./scripts/package-release.sh --notarize --universal 1.4.1 9
```

> [!NOTE]
> The release script notarizes and staples `Folio.app` first so both offline `.zip` auto-updates and `.dmg` installs carry stapled tickets, then signs, notarizes, staples, and Gatekeeper-assesses (`spctl`) the `.dmg` before generating `SHA256SUMS.txt`. Every packaging, signing, notarization, stapling, DMG-creation, and `spctl` step runs inside an isolated temporary staging directory; only after all checks succeed are the current architecture's `.dmg`/`.zip` and a `SHA256SUMS.txt` recomputed across every architecture atomically committed into `dist/v<VERSION>/`. Other architectures' artifacts for the same version are preserved by default; `--clean` removes them only on a successful commit, and any failure leaves every existing artifact and checksum untouched.

### Run Unit Tests

The Swift Testing suites are split across five targets: `FolioCoreTests`, `FolioTransferTests`, `FolioTerminalAndSystemTests`, `FolioBrowserViewsTests`, and `FolioAppTests`.

```bash
# Run all five test targets (requires Xcode with Swift Testing support)
swift test

# Or run one test target / suite (for example, the release-script suite)
swift test --filter FolioCoreTests
swift test --filter ReleaseScriptsTests
```

---

## 🗺️ Roadmap

- [x] **Native Core & UI System**: Zero-dependency Swift 6 architecture, Light/Dark modes, Standard/Compact density, Glass Island chrome
- [x] **Three Views & Dual-Pane**: Tree guide list, zoomable icon grid, Miller Columns, multi-tab strip, instant `⌘\` split
- [x] **File Operations Engine**: Ghost `⌘X` cut, streaming transfer queue, conflict diff sheet, atomic Undo/Redo, visual batch rename
- [x] **Developer Integration**: `⌘K` Command Palette, bidirectional synced `zsh` PTY drawer, Git badges, external terminals & editors
- [x] **Unified VFS**: Virtual archive browsing (ZIP/TAR/7z) + SFTP / WebDAV / S3 / OSS / R2 / SMB with macOS Keychain
- [x] **macOS System Integration**: `NSFileViewer` takeover & restore, Full Disk Access detector, global hotkey
- [x] **v1.0.0 Release & Built-In Updater**: Automated DMG / ZIP / `SHA256SUMS.txt` release packaging + zero-dependency GitHub Releases auto-updater with SHA-256 verification and in-place relaunch
- [ ] **Ongoing Polish**: Performance tuning on 100k+ item directories, micro-interaction refinement, full English UI localization
- [ ] **Distribution Expansion**: Developer ID signing, Apple Notarization, Universal Binary & Homebrew Cask

---

## 📄 License

Released under the [MIT License](LICENSE). Contributions, issues, and feature requests are welcome!
