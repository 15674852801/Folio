<div align="center">

<img src="docs/assets/app-icon.png" alt="Folio App Icon" width="116" height="116" />

# Folio

**为 macOS 重塑的现代原生文件管理器 — 如果 Apple 为重度效率用户打造一款「Finder Pro」**

*纯 Swift 6 + SwiftUI & AppKit 混合架构 · 零第三方依赖 · 单/双栏 · 树状引导线 · 真正 `⌘X` 剪切 · 统一 VFS · 内嵌双向同步终端*

<p>
  <a href="https://github.com/15674852801/Folio/releases/latest"><img src="https://img.shields.io/badge/Release-v1.4.1-0A84FF?style=for-the-badge&logo=github&logoColor=white" alt="Release v1.4.1" /></a>
  <a href="https://www.apple.com/macos/"><img src="https://img.shields.io/badge/macOS-15.0%2B-000000?style=for-the-badge&logo=apple&logoColor=white" alt="macOS 15+" /></a>
  <a href="https://www.swift.org/"><img src="https://img.shields.io/badge/Swift-6.0-F05138?style=for-the-badge&logo=swift&logoColor=white" alt="Swift 6.0" /></a>
  <img src="https://img.shields.io/badge/Dependencies-Zero-6366F1?style=for-the-badge" alt="Zero Dependencies" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-22C55E?style=for-the-badge" alt="MIT License" /></a>
</p>

<p>
  <strong>简体中文</strong> · <a href="README_EN.md">English</a> · <a href="CHANGELOG.md">更新日志</a>
</p>

<p>
  <a href="#-下载与安装">下载与安装</a> ·
  <a href="#-界面预览">界面预览</a> ·
  <a href="#-为什么选择-folio">vs Finder</a> ·
  <a href="#-核心特性">核心特性</a> ·
  <a href="#-快捷键速查">快捷键</a> ·
  <a href="#-架构设计">架构设计</a> ·
  <a href="#-从源码构建">从源码构建</a> ·
  <a href="#-开发路线图">路线图</a>
</p>

<br />

<img src="docs/assets/hero-showcase.jpg" alt="Folio Hero Showcase — Adaptive Light & Dark Mode" width="100%" />

</div>

<br />

> [!TIP]
> **🎉 Folio `v1.4.1` 现已正式发布！** 全新自研**零依赖原生 ZIP 读取引擎（`ZIPArchiveReader` + `ArchiveFilenameDecoder`）**，彻底解决打开 ZIP 压缩包出现八进制/十六进制转义与 Windows GBK 中文文件名乱码问题，并支持**逐包编码自动检测与工具栏一键切换**、同名/大小写折叠冲突安全消歧、可暂停与快速取消解压，同时完成**全仓文件传输、撤销/重做、远程存储（SFTP / WebDAV / S3 / SMB）、应用内更新门禁与多架构发布脚本**全面安全加固（全量 1,061 项自动化测试通过）。前往 [GitHub Releases](https://github.com/15674852801/Folio/releases/latest) 下载 `Folio-v1.4.1-macos-arm64.dmg`（或直接在旧版内使用内置 GitHub 自动更新一键升级），详情见 [更新日志（CHANGELOG）](CHANGELOG.md)。

---

## ✨ 为什么选择 Folio？

macOS 原生 Finder 足够优雅，但面对日常高频整理、跨盘迁移与开发工作流时，长期存在令人抓狂的效率断层。**Folio** 尊重 Apple 原生交互直觉与肌肉记忆，以纯原生 SwiftUI + AppKit 打造无 Electron 负担的高颜值体验，并把重度用户最迫切的能力一次补齐：

| 核心能力 | Apple Finder | **Folio** |
| :--- | :---: | :---: |
| 真正的 `⌘X` 剪切（半透明幽灵态 + `Esc` 取消 + `⌘Z` 撤销） | ❌ 仅隐藏 `⌘⌥V` | ✅ **原生支持** |
| 一键切换单栏 / 左右双栏（`⌘\` + 焦点发光条 + 跨栏拖拽） | ❌ 不支持 | ✅ **原生支持** |
| Windows 风格 1px 多级树状层级引导线（`├─` / `└─`） | ❌ 不支持 | ✅ **原生支持** |
| 右键一级菜单直出：**复制绝对路径 / Shell 转义路径 / 新建文件模板 / 终端 & 编辑器打开** | ❌ 藏在深层或缺失 | ✅ **一级直出** |
| 独立传输任务队列（实时速率、暂停/继续/取消、同名冲突对比、完整 Undo/Redo） | ⚠️ 简陋弹窗 | ✅ **独立引擎** |
| 压缩包虚拟直读（ZIP 原生中央目录解析；TAR / GZ / BZ2 / XZ / 7z 经 `bsdtar`；无需整包解压即可浏览与单文件预览；外部打开/编辑使用独立临时副本） | ❌ 仅整包解压 | ✅ **VFS 直读** |
| 远程协议统一接入（**SFTP / WebDAV / S3 / 阿里云 OSS / Cloudflare R2 / SMB** + Keychain） | ⚠️ 仅基础 SMB | ✅ **统一 VFS** |
| 底部内嵌真实 `zsh` PTY 终端（与文件区通过 `tcgetpgrp` + OSC 7 双向静默同步目录） | ❌ 不支持 | ✅ **双向联动** |
| 可视化批量重命名（正则 / 大小写 / 序号 / 日期变量 / 实时 Diff / 冲突检测 / 一键撤销） | ⚠️ 仅基础替换 | ✅ **专业引擎** |
| 全局模糊命令面板（`⌘K`）与 `Enter` 键策略切换（重命名 / 打开一键互换） | ❌ 不支持 | ✅ **完整支持** |
| 一键接管系统默认文件查看器（`NSFileViewer`）与一键安全还原 Finder | — | ✅ **零风险切换** |

---

## 🖼️ 界面预览

<table>
  <tr>
    <td width="50%">
      <img src="docs/assets/preview-tree-inspector.jpg" alt="多级树状层级与右侧增强 Inspector" width="100%" />
      <p align="center"><b>多级树状层级 & 增强 Inspector</b><br/><sub>1px 树状引导线 · 代码预览 · SHA-256 校验 · 一键复制绝对路径</sub></p>
    </td>
    <td width="50%">
      <img src="docs/assets/preview-dual-pane.jpg" alt="一键左右双栏模式与跨窗格拖拽" width="100%" />
      <p align="center"><b>一键左右双栏 & 跨窗格拖拽</b><br/><sub>按 <code>⌘\</code> 秒切双栏 · 2pt 蓝光焦点指示条 · 无缝双向整理</sub></p>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <img src="docs/assets/preview-transfer-queue.jpg" alt="独立传输任务队列" width="100%" />
      <p align="center"><b>真正 <code>⌘X</code> 剪切 & 独立传输队列</b><br/><sub>幽灵态视觉反馈 · 暂停/继续/取消 · 跨源流式传输与冲突对比</sub></p>
    </td>
    <td width="50%">
      <img src="docs/assets/preview-batch-rename.jpg" alt="可视化批量重命名引擎" width="100%" />
      <p align="center"><b>可视化批量重命名 & 实时 Diff</b><br/><sub>正则捕获 · 序号递增 · 日期模板 · 冲突校验与 <code>⌘Z</code> 整批撤销</sub></p>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <img src="docs/assets/preview-terminal.jpg" alt="底部内嵌双向同步 zsh 终端" width="100%" />
      <p align="center"><b>内嵌双向同步 PTY 终端</b><br/><sub>真实 <code>zsh</code> 会话 · 仅空闲时自动 <code>cd</code> 跟随 · 支持 ANSI 色彩</sub></p>
    </td>
    <td width="50%">
      <img src="docs/assets/preview-remote-vfs.jpg" alt="统一 VFS 远程直连" width="100%" />
      <p align="center"><b>统一 VFS：SFTP / S3 / WebDAV / SMB</b><br/><sub>Keychain 凭据托管 · 本地与云端完全一致的浏览与双栏拖拽体验</sub></p>
    </td>
  </tr>
</table>

---

## 🚀 核心特性

### 1. 极致流畅的原生三视图与现代界面
- **SwiftUI + AppKit 混合架构**：顶栏一体化浮动玻璃岛（Glass Islands）、多标签页、左右侧边栏与弹窗由 SwiftUI 构建；核心文件渲染交由 AppKit `NSOutlineView`（树状列表）、`NSCollectionView`（图标网格 + 48~160pt 实时缩放滑块）与 `MillerColumnsView`（分栏）承接，轻松驾驭大目录高帧率滚动。
- **精细排版与双密度**：全界面数字采用等宽数字（Tabular Figures）严格对齐，支持浅色 / 深色 / 跟随系统、标准 / 紧凑双密度、文件夹置顶、按类型分组及扩展名微弱化显示。
- **原生生态无缝衔接**：`Space` 原生 `QLPreviewPanel` 快速查看、`FSEvents` 增量目录监听、后台异步文件夹大小计算、iCloud 同步状态徽标、外置卷安全推出与单行原生彩色标签点选器。

### 2. 完整的文件操作闭环与事务安全
- **真正的 `⌘X` 剪切（`CutboardState`）**：剪切项立即呈现 50% 透明幽灵态并同步底部状态提示，按 `Esc` 随时取消；同时兼容 `NSPasteboard`，无缝粘贴至其他 macOS 应用。
- **独立传输队列（`TransferQueueEngine`）**：支持跨卷、压缩包与远程服务器间的统一流式传输，实时展示总进度胶囊与单任务速率，支持暂停 / 继续 / 取消。
- **冲突对比 & 原子撤销栈**：遇同名文件弹出可视化对比窗口（跳过 / 替换 / 保留两者 / 合并文件夹 / 对剩余全部应用）；重命名、批量重命名、移动、新建、移至废纸篓均纳入 `UndoTransactionManager`，支持 `⌘Z` / `⌘⇧Z` 安全撤回。
- **专业批量重命名（`BatchRenameEngine`）**：支持查找替换、正则表达式、8 种大小写与命名风格转换（`camelCase` / `snake_case` / `kebab-case` 等）、前后缀与自定义序号、日期与路径变量（`{YYYY}` `{date}` `{name}` `{parent}` `{seq}`），改前改后实时 Diff 并提前拦截盘上重名冲突。

### 3. 统一虚拟文件系统（Unified VFS）
所有数据源共享同一套 `FileURI` 与 `FileSystemProvider` 异步流协议，界面交互与跨源拖拽完全一致：
- **本地与云盘（`file://`）**：本地磁盘、外置移动硬盘、iCloud Drive、原生 Finder 彩色标签、Spotlight 全局检索与当前目录瞬时过滤。
- **压缩包虚拟直读（`archive://`）**：`.zip` 由内置原生 ZIP 读取器直接解析中央目录（含 ZIP64 与归档注释，无需解压即可浏览），支持文件名编码自动识别（UTF-8 优先、旧编码严格往返校验、归档级共识与 Info-ZIP Unicode Path 扩展）及按归档手动切换编码（自动 / UTF-8 / GB18030(GBK) / Big5 / Shift-JIS / EUC-KR / CP437，手动选择同时作用于浏览与完整解压）；`stored` / `deflate` 条目由原生读取器流式解压并校验大小与 CRC32。混合压缩方式的 ZIP 仍由原生读取器统一处理：仅对不支持的压缩方式（如 bzip2 等）按中央目录索引或唯一原始成员名精确提取单个成员，校验大小与 CRC32 后再放回既定路径，不会因为个别条目把整个归档交给 `bsdtar`；结构损坏或使用不支持归档特性的 ZIP 直接报错，加密 ZIP 条目明确报错不支持。`.tar` / `.tar.gz` / `.tgz` / `.bz2` / `.xz` / `.7z` 等其他格式由系统 `bsdtar`（libarchive）索引并提取。Quick Look 预览、拖出等单文件场景按需将成员提取到临时缓存（按归档身份 + 条目路径 + 编码选择 + 条目序号隔离，并用附属 SHA-256 校验缓存完整性，大归档无需整体解压）；远程压缩包或嵌套压缩包会先物化到 `TMPDIR/FolioArchiveWorkspaces/` 下的临时工作区（活动工作区受保护，过期或超量时回收）。右键支持压缩为 ZIP 与解压（ZIP 走上述原生/精确单成员流程，其他格式由 `bsdtar` 处理；均采用暂存目录与原子提交，不覆盖既有目标）。
- **独立工作副本（外部打开 / 编辑器）**：本地文件直接按原路径交给外部应用；压缩包成员与远程文件在打开前会流式生成独立可写临时副本（`TMPDIR/FolioWorkingCopies/<uuid>/<name>`，与只读预览缓存 `FolioArchiveCache` 分离），成功打开后提示「已以临时副本打开（修改不会写回原压缩包）」。外部应用或编辑器保存副本时不会回写原压缩包或远程文件；旧副本在启动与打开后按数量/时限回收（默认保留 30 份、7 天）：本次会话中已打开的活动副本会登记并随活跃副本集合一并传入清理，因此始终受保护，近期副本同样受保护；被外部应用改动过的副本不参与数量淘汰，仅在超过极端时限（默认约 7 天）且非活动时回收。
- **远程协议直连（`sftp://` · `webdav://` · `s3://` · `smb://`）**：所有密码与密钥口令统一存入 **macOS Keychain**。`s3://` 使用内置纯 `CryptoKit` 实现的 AWS Signature V4 签名器（直连 AWS S3、阿里云 OSS、Cloudflare R2、MinIO），列表按 `ListObjectsV2` 分页并校验续页令牌；`webdav://` 通过 `URLSession` 发送 `PROPFIND` / `GET` / `PUT` / `MKCOL` / `MOVE` / `DELETE`（Basic 认证，并校验 `207 Multi-Status` 中的逐项失败）；`sftp://` 通过系统 `/usr/bin/sftp` 批处理命令（`ls` / `get` / `put` / `mkdir` / `rename` / `rm`）执行，支持密码或 SSH 密钥；`smb://` 复用 macOS 原生 SMB 卷宗挂载。读取时，SFTP / WebDAV / S3 由提供方下载到按书签隔离的临时目录（`FolioSFTPCache` / `FolioRemoteTemp`），再包装为关闭或释放时自动删除的读取流；写入时先落到本地临时文件，提交时从磁盘上传（WebDAV `PUT` / S3 `PUT`，S3 上传前增量计算文件 SHA-256 作为 SigV4 负载哈希，避免将整包载入内存）。断开连接时会关闭对应会话并清理其临时缓存。

### 4. 为开发者量身定制的效率联动
- **内嵌双向同步终端（`PTYTerminalSession`）**：基于 Darwin `forkpty()` 启动真实交互式 `zsh` 与自研 ANSI 解析器，通过 `tcgetpgrp` 检测前台进程空闲状态避免打断运行中的服务，并借助零侵入临时 `ZDOTDIR` 注入 OSC 7 钩子，实现「文件区 ↔ 终端」双向静默同步（绝不修改你的 `~/.zshrc`）。
- **右键外部工具自动探测**：自动扫描本机已安装的终端（**Terminal / iTerm2 / Warp / Ghostty / Kitty / Alacritty**）与代码编辑器（**Cursor / VS Code / Xcode / Zed / Sublime Text**），右键或命令面板一键直达。
- **Git 仓库状态实时感知**：路径栏展示当前分支与变更数量，文件行内轻量呈现 `M` / `A` / `?` 等 Git 状态徽标。
- **全局命令面板 & 快捷键自定义**：`⌘K` 模糊直达所有动作与书签；设置页内置快捷键录制器与「`Enter` 重命名 vs `Enter` 打开」一键切换预设。

### 5. 零风险系统级集成
- **一键接管默认查看器**：通过设置页写入 `NSFileViewer = com.folio.filemanager`，从 Chrome、VS Code、Raycast 等应用点击「在访达中显示」即可拉起 Folio；同时提供一键安全还原 Apple Finder。
- **权限检测与全局唤起**：非破坏性检测「完全磁盘访问权限（Full Disk Access）」并一键跳转系统设置；支持全局呼出热键，关闭窗口后保持像原生 Finder 一样在 Dock 驻留，点击 Dock 或按热键即可秒开窗口（不在顶部状态栏占用冗余图标）。

---

## ⌨️ 快捷键速查

<details>
<summary><b>点击展开完整默认快捷键表（支持在 <code>⌘,</code> 设置中自由录制与切换 Enter 预设）</b></summary>

<br />

| 分类 | 功能动作 | 默认快捷键 |
| :--- | :--- | :--- |
| **窗口与标签** | 新建标签页 / 关闭标签页 / 恢复已关闭标签 | `⌘T` / `⌘W` / `⌘⇧T` |
| | 上一个标签 / 下一个标签 | `⌘⇧[` / `⌘⇧]` |
| | 一键切换单栏 / 左右双栏 | `⌘\` |
| **视图与面板** | 列表视图 / 图标网格 / 分栏 (Miller Columns) | `⌘⌥1` / `⌘⌥2` / `⌘⌥3` |
| | 显示或隐藏左侧栏 / 右侧 Inspector | `⌘⌥S` / `⌘⌥I` |
| | 展开或收起底部内嵌同步终端 | `⌘J`（或 ``⌃` ``） |
| | 打开全局命令面板 / 连接远程服务器 | `⌘K` / `⌘⇧K` |
| | 显示或隐藏点文件（隐藏文件） | `⌘⇧.` |
| **导航与检索** | 后退 / 前进 / 返回上级目录 | `⌘[` / `⌘]` / `⌘↑` |
| | 编辑地址栏路径 / 前往文件夹 | `⌘L` / `⌘⇧G` |
| | 当前目录瞬时过滤 / Spotlight 全局检索 | `⌘F` / `⌘⇧F` |
| | 快速跳转：个人目录 / 桌面 / 下载 | `⌘⇧H` / `⌘⇧D` / `⌘⌥L` |
| **文件操作** | 真正剪切 / 复制 / 粘贴 / 取消剪切 | `⌘X` / `⌘C` / `⌘V` / `Esc` |
| | 复制绝对路径 / 复制 Shell 转义路径 | `⌘⌥C` / `⌘⌥⇧C` |
| | 新建文件夹 / 快速新建 Markdown | `⌘⇧N` / `⌘⌥N` |
| | 打开 / 显示简介 / 制作副本 / 批量重命名 | `⌘O` / `⌘I` / `⌘D` / `⌘⇧R` |
| | Quick Look 快速查看 | `Space` |
| | 移至废纸篓 / 撤销 / 重做 | `⌘⌫` / `⌘Z` / `⌘⇧Z` |

</details>

---

## 🧱 架构设计

Folio 采用 **纯 Swift 6.0 模块化 Swift Package 架构**，**零任何第三方 Swift 依赖包**，UI 表现层、传输事务层、系统集成层与统一 VFS 彻底解耦：

```mermaid
flowchart TB
    App["FolioApp<br/>主窗口 · 多标签 · 双栏状态机 · Inspector · 设置 · 菜单栏"]

    Views["FolioBrowserViews<br/>NSOutlineView 列表 · NSCollectionView 网格<br/>Miller Columns · Quick Look · 右键菜单"]
    TermSys["FolioTerminalAndSystem<br/>forkpty zsh 终端 · ANSI 解析 · 外部工具探测<br/>快捷键管理 · 全局热键 · NSFileViewer 接管"]
    Transfer["FolioTransfer<br/>幽灵剪切板 · 传输队列 · 冲突解决<br/>Undo/Redo 事务 · 批量重命名引擎"]
    DS["FolioDesignSystem<br/>语义色彩 · 等宽数字排版 · 双密度<br/>Glass Island 表面系统 · 弹性动效"]
    Core["FolioCore (Unified VFS)<br/>FileURI · FileSystemProvider · VFSRouter<br/>LocalFS · ArchiveFS · RemoteFS (SFTP/WebDAV/S3/SMB)"]

    App --> Views & TermSys & Transfer & DS & Core
    Views --> DS & Transfer & Core
    TermSys --> DS & Core
    Transfer --> Core
    DS --> Core
```

### 模块一览

| 模块目录 | 职责说明 |
| :--- | :--- |
| [`Sources/FolioCore`](Sources/FolioCore) | 统一 VFS 协议与路由，涵盖本地盘/FSEvents/iCloud/Git 状态、压缩包虚拟文件系统与远程 SFTP/WebDAV/S3/SMB 实现 |
| [`Sources/FolioDesignSystem`](Sources/FolioDesignSystem) | 色彩/字体/密度 Token、弹性动效预设、浮动玻璃岛表面组件与语义徽标 |
| [`Sources/FolioTransfer`](Sources/FolioTransfer) | 真正 `⌘X` 剪切板、流式传输队列引擎、冲突决议器、原子 Undo/Redo 栈与批量重命名引擎 |
| [`Sources/FolioBrowserViews`](Sources/FolioBrowserViews) | AppKit 高性能三视图封装、1px 树状引导线绘制、二级缩略图缓存、Quick Look 与一级右键菜单构造器 |
| [`Sources/FolioTerminalAndSystem`](Sources/FolioTerminalAndSystem) | `forkpty` 内嵌双向同步终端、ANSI 转义解析、外部终端/编辑器探测、快捷键与 `NSFileViewer` 系统接管 |
| [`Sources/FolioApp`](Sources/FolioApp) | 主应用入口、`WorkspaceViewModel` / `PaneViewModel` 协调层与全部功能界面视图 |
| [`Tests/`](Tests) | 基于 Swift Testing 的测试套件：`FolioCoreTests`、`FolioTransferTests`、`FolioTerminalAndSystemTests`、`FolioBrowserViewsTests`、`FolioAppTests` |
| [`docs/`](docs) | 详细产品架构文档、设计系统规范、分期路线图与交互式 HTML 原型 |
| [`promo-video/`](promo-video) | 基于 Remotion 制作的产品宣传片工程源码 |

---

## 📥 下载与安装

### 1. 下载正式版安装包（推荐）
1. 前往 [**GitHub Releases（Latest）**](https://github.com/15674852801/Folio/releases/latest) 下载 `Folio-v1.4.1-macos-arm64.dmg`（或供原地热更新使用的 `.zip` 及校验文件 `SHA256SUMS.txt`）。
2. 双击打开 DMG，将 `Folio.app` 拖入右侧的 **`/Applications`（应用程序）** 文件夹。
3. **首次打开说明（非公证开源版）**：由于本开源发行版暂未使用 Apple Developer ID 公证，若首次启动遇到 macOS Gatekeeper 提示「无法验证开发者 / 已损坏」，请在终端执行一次以下命令解除隔离属性后重新打开：
   ```bash
   xattr -dr com.apple.quarantine /Applications/Folio.app
   ```

### 2. 内置 GitHub 一键自动更新
Folio 内置零依赖原生更新引擎（位于 **「设置 → 关于与更新」** 或菜单栏 **「检查更新…」**）：
- 自动拉取 GitHub Releases 最新版本与发行说明，支持跳过指定版本与查看历史更新日志；
- 下载更新包后自动结合 `SHA256SUMS.txt` 执行流式 **SHA-256 严格校验**；
- 校验通过后一键安全备份旧版、原地原子替换并自动重启至新版本（失败自动回滚）。

---

## 🛠️ 从源码构建

### 环境要求
- **操作系统**：macOS 15.0 (Sequoia) 及以上（Apple Silicon / Intel 均可）
- **编译工具**：Swift 6.0+（Xcode Command Line Tools 或完整版 Xcode 16+）

### 克隆并一键构建本地 `.app`

```bash
git clone https://github.com/15674852801/Folio.git
cd Folio

# 构建 Debug 版（生成非沙盒 build/Folio.app 并自动生成多分辨率 AppIcon.icns）
./scripts/build-app.sh

# 或构建 Release 优化版
./scripts/build-app.sh release

# 启动应用
open build/Folio.app
```

### Developer ID 签名与 Apple 公证发布

项目已内置完整的 Hardened Runtime 权限配置（[`scripts/Folio.entitlements`](scripts/Folio.entitlements)）、签名环境自检脚本与公证打包流水线：

```bash
# 1. 检查本机 Developer ID Application 证书与 notarytool 凭据状态
./scripts/check-signing.sh

# 2. 打包并执行正式 Developer ID 签名 + Apple Notarization 公证 + Stapler 装订（含 Gatekeeper 校验）
./scripts/package-release.sh --notarize 1.4.1 9

# 可选：构建 Apple Silicon + Intel 通用包（Universal Binary）并签名公证
./scripts/package-release.sh --notarize --universal 1.4.1 9
```

> [!NOTE]
> 发布脚本会先对 `Folio.app` 完成公证与票据装订（`stapler`），再生成用于应用内热更新的 `.zip` 与 `.dmg`，随后对 `.dmg` 再次签名、公证、装订并执行 `spctl` Gatekeeper 校验，最后生成与最终产物一致的 `SHA256SUMS.txt`。上述打包、签名、公证、装订、DMG 生成与 `spctl` 校验全部在隔离的临时暂存目录中完成；仅当所有步骤都成功后，才把当前架构的 `.dmg`/`.zip` 与按全部架构重新计算的 `SHA256SUMS.txt` 原子提交到 `dist/v<VERSION>/`。默认保留同版本其他架构的产物；`--clean` 只在提交成功时移除其他架构产物，任一环节失败都不会删除或改动已有产物与校验文件。

### 运行单元测试

> [!TIP]
> 单元测试使用 Swift Testing 框架，需确保已安装 Xcode 并同意许可协议（`sudo xcodebuild -license accept`）。

```bash
# 运行全部 5 个测试目标：FolioCoreTests / FolioTransferTests / FolioTerminalAndSystemTests / FolioBrowserViewsTests / FolioAppTests
swift test

# 或仅运行某个测试目标 / 套件（例如发布脚本测试）
swift test --filter FolioCoreTests
swift test --filter ReleaseScriptsTests
```

---

## 🗺️ 开发路线图

- [x] **核心框架与现代界面**：Swift 6 零依赖多模块架构、浅/深色自适应、标准/紧凑双密度、一体化玻璃岛顶栏
- [x] **三视图与单双栏**：树状层级详情列表（1px 引导线 + 分组）、网格视图、Miller 分栏、多标签与 `⌘\` 左右双栏
- [x] **高效文件操作**：幽灵态 `⌘X` 剪切、独立传输队列、冲突对比弹窗、原子 Undo/Redo 与可视化批量重命名
- [x] **开发者与终端深度联动**：`⌘K` 命令面板、内嵌双向同步 `zsh` PTY 终端、Git 状态标注、外部终端/编辑器自动探测
- [x] **统一 VFS 引擎**：ZIP/TAR/7z 压缩包直读 + SFTP / WebDAV / S3 / OSS / R2 / SMB 远程直连（Keychain 托管）
- [x] **系统集成能力**：`NSFileViewer` 一键接管与还原、完全磁盘访问检测与全局呼出热键
- [x] **正式版 v1.0.0 发布与内置更新**：自动化 DMG / ZIP / `SHA256SUMS.txt` 打包流水线、内置 GitHub Releases 自动检查更新（SHA-256 校验 + 原地无缝重启升级）
- [ ] **视觉与交互持续精修**：更多大目录极限压测、动效细节微调、更多右键模板与多语言本地化（English / 简体中文）
- [ ] **生态分发拓展**：Developer ID 签名与 Apple Notarization 公证、Universal Binary 及 Homebrew Cask

---

## 📚 设计文档与资料

想深入了解 Folio 的设计思考与技术细节，可查阅 [`docs/`](docs) 目录：
- [产品规划与系统架构设计](docs/01-product-and-architecture.md)
- [视觉设计系统与交互规范](docs/02-design-system-and-ui.md)
- [分期开发路线图与工程组织方案](docs/03-roadmap-and-project-structure.md)

---

## 📄 开源协议

本项目基于 [MIT License](LICENSE) 开源，欢迎 Star、Fork 与提交 Issue / PR。

<div align="center">
  <br />
  <sub>Crafted with pure Swift for macOS · Built for people who live in their file system.</sub>
</div>
