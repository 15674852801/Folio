<div align="center">

<img src="docs/assets/app-icon.png" alt="Folio App Icon" width="116" height="116" />

# Folio

**A Modern Native macOS File Manager — Built Like an Official "Finder Pro" for Power Users**

*Pure Swift 6 · SwiftUI + AppKit Hybrid · Zero Third-Party Dependencies · Dual-Pane · Tree Guides · True `⌘X` Cut · Unified VFS · Synced PTY Terminal*

<p>
  <a href="https://github.com/15674852801/Folio/releases/latest"><img src="https://img.shields.io/badge/Release-v1.4.0-0A84FF?style=for-the-badge&logo=github&logoColor=white" alt="Release v1.4.0" /></a>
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
> **🎉 Folio `v1.4.0` is out!** Introduces a centered Liquid Glass **Go-To-Path floating overlay (`GoToPathOverlayView`)** unified across **4 entry points (`⌘⇧G`/`⌘L`, bottom path bar button & blank-area click, pane top toolbar button, and `⌘K` direct path jump)**, with **clipboard path detection**, **smart path cleaning (quotes, shell escapes, `file://`, `:line:col`, `~`, relative & remote VFS URIs)**, **strict file-reveal semantics (archives `.zip` & `.app` bundles reveal & highlight in parent folder without entering, auto-show hidden files, APFS case normalization, and one-click nearest existing ancestor fallback)**, plus **3-view (List / Grid / Columns) centered scrolling, focus restoration, and a ~1.1s locate highlight pulse**. Grab `Folio-v1.4.0-macos-arm64.dmg` from [GitHub Releases](https://github.com/15674852801/Folio/releases/latest) (or update in-app via the built-in GitHub auto-updater) and read the full [Changelog](CHANGELOG.md).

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
| Virtual Archive Browsing (ZIP / TAR / GZ / BZ2 / XZ / 7z without extracting) | ❌ Extract only | ✅ **Unified VFS** |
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
- **Unified Virtual File System (VFS)**: Consistent `FileURI` & `AsyncThrowingStream` interface across local disks (`file://`), virtual read-only archives (`archive://` via `bsdtar` for ZIP/TAR/GZ/BZ2/XZ/7z), and remote servers (`sftp://`, `webdav://`, `s3://` with pure-`CryptoKit` AWS SigV4 for S3/OSS/R2, and `smb://`) with Keychain credential storage.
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
1. Grab `Folio-v1.4.0-macos-arm64.dmg` (or the `.zip` archive & `SHA256SUMS.txt`) from [**GitHub Releases (Latest)**](https://github.com/15674852801/Folio/releases/latest).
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

### Run Unit Tests

```bash
# Requires Xcode with Swift Testing support
swift test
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
