# 更新日志（Changelog）

本文档记录 **Folio** macOS 原生文件管理器的全部正式版本更新内容。版本号遵循 [Semantic Versioning](https://semver.org/) 规范。

---

## v1.0.0 (2026-11-25)

**Folio 首个正式版本发布！** 一款采用纯 Swift 6 + SwiftUI & AppKit 混合架构、零第三方 Swift 依赖的现代原生 macOS 文件管理器（支持 macOS 15 Sequoia 及以上）。

### ✨ 核心亮点概览
- **原生极致流畅**：UI 骨架由 SwiftUI 驱动，核心大目录文件渲染由 AppKit 原生虚拟化视图承接，零 Electron 负担，响应跟手。
- **零第三方依赖**：100% 基于 macOS 原生框架（Foundation、AppKit、SwiftUI、CryptoKit、Security、QuickLookUI、QuickLookThumbnailing、CoreServices、Carbon、Darwin）构建。
- **高对比现代视觉**：明净浅色与丝绒深色自适应双主题、标准/紧凑双密度、饱和高对比选中态、等宽数字（Tabular Figures）元数据严格对齐。

### 🗂️ 多级树状列表与经典三视图
- **Windows 风格多级树状详情列表（`HierarchicalListView`）**：
  - 基于 AppKit `NSOutlineView` 异步懒加载无限级原位展开文件夹，内置 1px 清晰树状层级引导线（`├─` / `└─`），悬停与选中时动态提亮；
  - 支持「文件夹置顶」、可折叠类型分组（`文件夹 · N` / `文件 · N`）、表头列宽自适应与一键全部展开/全部折叠；
  - 精致选区焦点条、原地元数据无闪烁更新与滚动位置保护（后台刷新、Git 探测或展开子目录绝不跳顶）。
- **图标网格视图（`IconGridView`）**：基于 `NSCollectionView` + `QLThumbnailGenerator` 二级缩略图缓存（滚动复用即时取消），支持状态栏 `48pt ~ 160pt` 实时缩放滑块与 Finder 风格蓝底白字选中药丸。
- **分栏视图（`MillerColumnsView`）**：多列横向级联浏览、可拖拽列宽（双击自适应）与右侧预览联动。
- **原生 Quick Look**：选中本地、压缩包内或远程文件按 `Space` 直接呼出 macOS 原生 `QLPreviewPanel` 快速查看。

### 🪟 单/双栏与现代工作区体验
- **一体化顶栏与多标签页**：浮动玻璃岛分组、丝滑弹簧切换的视图滑块与多标签栏（支持 `⌘T` 新建、`⌘W` 关闭、`⌘⇧T` 恢复最近关闭标签）。
- **一键左右双栏（`⌘\`）**：顶部 2pt 强调色焦点指示条清晰标明激活窗格，支持跨窗格拖拽移动/拷贝与右键「在双栏另一侧打开」。
- **大气可调宽左侧栏**：默认 `256pt`（支持 `210pt ~ 360pt` 拖拽调宽、双击复原），集成可展开目录树、收藏夹、外置卷宗与安全推出、iCloud Drive、远程连接书签与原生彩色标签筛选。
- **清爽紧凑面包屑栏**：点击任意路径段即时跳转、精致 `>` 同级目录快速切换菜单、`⌘L` / `⌘⇧G` 切换可编辑等宽路径输入框，右侧集成 4 个紧凑层级控制按钮与当前目录瞬时过滤。
- **右侧可折叠 Inspector（`⌘⌥I`）**：高清图片/代码/Markdown/PDF 预览、一键复制绝对路径、单行原生彩色标签点选器、POSIX 权限信息与异步 SHA-256 哈希计算。
- **高频一级右键菜单**：将「复制绝对路径（`⌘⌥C`）」「复制 Shell 转义路径」「在新标签页中打开」「在双栏另一侧打开」「在终端/编辑器中打开」「新建文件模板」「单行彩色标签点选」全部提至一级直出。

### ⚡ 完整文件操作闭环与事务安全
- **真正 `⌘X` 剪切（`CutboardState`）**：被剪切项呈现 50% 透明幽灵态 + 虚线强调色轮廓，状态栏实时提示，支持 `Esc` 随时取消，同时兼容 macOS 系统剪贴板跨应用粘贴。
- **独立并发传输任务队列（`TransferQueueEngine`）**：支持本地跨卷、压缩包与远程服务器间的统一流式拷贝/移动，实时显示总进度、单任务速率与 ETA，支持暂停、继续、取消及历史记录。
- **可视化冲突对比（`ConflictResolver`）**：同名冲突时并排展示双方大小与修改日期，支持跳过 / 替换 / 保留两者 / 合并文件夹，并可勾选「对剩余冲突全部应用」。
- **专业批量重命名引擎（`BatchRenameEngine`，`⌘⇧R`）**：支持查找替换、正则表达式捕获组、前后缀、8 种命名风格大小写转换、自定义序号递增、日期与父目录变量模板，改前改后实时 Diff 预览并提前拦截重名冲突。
- **原子撤销 / 重做栈（`UndoTransactionManager`）**：重命名、批量重命名、移动、新建文件/文件夹与移至废纸篓均支持 `⌘Z` / `⌘⇧Z` 安全撤回。

### 🌐 统一虚拟文件系统（Unified VFS）
- **本地与系统生态（`file://`）**：预取 `URLResourceKey` 极速目录枚举、精准直系子项 `FSEvents` 实时监听、外置盘挂载监听与安全推出、iCloud Drive 状态徽标及按需下载/释放本地副本、原生 Finder 彩色标签读写、LRU 异步文件夹大小计算与 Spotlight 全局检索（`⌘⇧F`）。
- **压缩包虚拟直读（`archive://`）**：基于系统 `bsdtar`（libarchive）免解压直接浏览 `.zip` / `.tar` / `.tar.gz` / `.tgz` / `.bz2` / `.xz` / `.7z` 内部层级，预览或拖出时仅按需流式提取单个文件至临时缓存，并支持右键「压缩为 ZIP」与「解压到此处」。
- **远程协议直连（`sftp://` · `webdav://` · `s3://` · `smb://`）**：内置纯 `CryptoKit` AWS SigV4 签名直连 AWS S3 / 阿里云 OSS / Cloudflare R2 / MinIO、WebDAV 全操作、SFTP 批处理通道与 macOS SMB 卷宗集成；所有密码与密钥统一加密存储于 **macOS Keychain**。

### 💻 底部双向同步 PTY 终端与开发者联动
- **内嵌交互式 `zsh` 终端（`⌘J` / ``⌃` ``）**：基于 Darwin `forkpty()` 真实 PTY 与 ANSI SGR 渲染，利用 `tcgetpgrp` 检测空闲状态安全同步目录，并通过零侵入临时 `ZDOTDIR` 注入 OSC 7 钩子实现终端 `cd` 反向同步文件窗格（绝不修改 `~/.zshrc`）。
- **Git 仓库状态感知**：异步探测当前分支、领先/落后提交数与文件变更徽标（`M` / `A` / `D` / `?` 等），超大仓库自动优雅降级。
- **外部工具与快捷键**：自动扫描本机终端（Terminal / iTerm2 / Warp / Ghostty / Kitty / Alacritty）与编辑器（Cursor / VS Code / Xcode / Zed / Sublime Text）；提供 `⌘K` 全局模糊命令面板、快捷键自定义录制与「`Enter` 重命名 vs `Enter` 打开」一键预设切换。

### 🔄 内置 GitHub 自动更新与版本说明
- **零依赖原生更新引擎**：应用内直接检查 GitHub Releases 最新版本（支持自动检查、手动检查、跳过指定版本与查看历史版本日志）。
- **安全校验与原地热替换重启**：下载 `.zip` / `.dmg` 后自动拉取 `SHA256SUMS.txt` 进行严格流式 SHA-256 校验，校验通过后支持一键安全备份旧版、原子替换并自动重启至新版本（写入 `/Applications` 时自动调用原生管理员授权，失败自动回滚）。

### 🛡️ 系统级接管与安装说明
- **默认查看器接管**：在「设置 → 系统集成」中支持一键注册为系统默认 `NSFileViewer`（使第三方应用的「在访达中显示」直接打开 Folio），并随时支持一键安全还原 Apple Finder。
- **权限与快捷入口**：内置完全磁盘访问权限（Full Disk Access）非破坏性检测与一键跳转系统设置、可配置全局呼出热键及菜单栏快捷启动器。
- **安装提示**：从 GitHub Releases 下载 `Folio-v1.0.0-macos-arm64.dmg` 并将 `Folio.app` 拖入「应用程序（`/Applications`）」。由于本开源版本暂未使用 Apple Developer ID 公证，首次打开若遇 macOS 安全拦截，请在终端运行以下命令解除隔离属性后重新打开：
  ```bash
  xattr -dr com.apple.quarantine /Applications/Folio.app
  ```
