# 产品规划与系统架构设计

> 目标：打造一款能真正替代 macOS Finder 的现代原生文件管理器——**高颜值、原生直觉、极致流畅、功能完整**。

---

## 1. 产品定位与命名建议

### 核心定位
**现代效率增强版 Finder**：视觉上像 Apple 官方出品的「Finder Pro」，交互上完全尊重 macOS 原生肌肉记忆，同时精准补齐 Finder 长期缺失的核心效率痛点（真正 `Cmd+X` 剪切、多标签、一键双栏、右键直出复制绝对路径、可编辑面包屑、压缩包直读、远程协议直连、内嵌同步终端与开发联动）。

### 备选命名建议
你可以根据气质偏好选一个，或者自定义：

| 候选名称 | 寓意与气质 | 推荐度 |
| :--- | :--- | :--- |
| **Folio** | 原意“对开页/文件夹册”，简短优雅，苹果原生审美感极强 | ★★★★★ |
| **Kova** | 极简北欧感短词，易读易记，现代效率工具辨识度高 | ★★★★☆ |
| **PrismFiles / Lume** | 呼应 Liquid Glass 液态玻璃通透质感与光影折射 | ★★★★☆ |
| **Vela** | 船帆座，寓意在文件海洋中快速穿梭，干净利落 | ★★★★☆ |

*(下文暂以 **Folio** 作为项目代号，后续可一键全局替换)*

---

## 2. 核心设计决策总览

| 维度 | 最终选型 | 关键考量 |
| :--- | :--- | :--- |
| **产品形态** | 现代效率增强版 Finder | 颜值与直觉优先，精准解决效率痛点 |
| **技术栈** | **Swift（SwiftUI + AppKit 混合）** | SwiftUI 打造高颜值框架与样式，AppKit 承接十万级文件视图与原生系统桥接 |
| **最低系统版本** | **macOS 15 Sequoia+** | 向上渐进增强 macOS 26/27 Liquid Glass，macOS 15 自动降级优雅毛玻璃 |
| **布局形态** | 单栏为主 + 一键左右双栏 | 顶栏一体式标签/工具栏 + 左侧栏 + 右侧可折叠 Inspector + 底部可折叠同步终端 |
| **核心视图** | 经典三视图（列表 / 图标网格 / 分栏 Miller Columns） | 列表支持树状展开与文件夹置顶；大图翻看由右侧 Inspector 承接 |
| **存储与生态** | 本地 + 外置卷 + iCloud + 压缩包直读 + 远程协议（SFTP/FTP/WebDAV/SMB/S3/OSS） | 底层统一 VFS 虚拟文件系统抽象，界面交互完全一致 |
| **开发者与效率联动** | 外部终端/编辑器联动 + Git 状态 + 底部内嵌同步终端 + 右键直出复制绝对路径与多标签打开 | 兼顾日常文件管理与高频开发工作流 |
| **系统接管与分发** | 非沙盒独立 DMG/公证分发 | 引导授予完全磁盘访问权限；支持注册为默认 `NSFileViewer`；不强行接管桌面壁纸层 |

---

## 3. 整体分层架构

为了同时支撑**本地十万级文件、压缩包虚拟目录、远程 SFTP/S3/WebDAV/SMB** 以及**独立传输任务队列与撤销栈**，从第一天起必须将 **UI 视图层** 与 **文件系统访问层（VFS）** 彻底解耦。

```mermaid
flowchart TB
    subgraph UI["表现层 (SwiftUI + AppKit 混合)"]
        Win["主窗口骨架 (SwiftUI)<br/>一体顶栏 / 多标签 / 单双栏容器"]
        Side["左侧栏 & 右侧 Inspector (SwiftUI)<br/>收藏 / 卷 / 远程书签 / 增强预览"]
        Term["底部同步终端抽屉<br/>SwiftTerm (PTY)"]
        CmdK["全局命令面板 (Cmd+K) & 批量重命名弹窗"]
        Views["核心文件视图 (AppKit 桥接)<br/>NSOutlineView 列表 / NSCollectionView 网格 / NSBrowser 分栏"]
    end

    subgraph AppCore["应用协调层 (Swift 6 Actors & Observation)"]
        TabMgr["Tab & Pane 状态引擎<br/>双栏同步 / 历史栈 / 多选状态"]
        Ops["传输任务队列与事务引擎<br/>暂停/限速/冲突策略/Undo-Redo"]
        Search["极速检索与过滤引擎<br/>瞬时过滤 + NSMetadataQuery Spotlight"]
        Git["Git 状态异步探测 Actor<br/>分支/脏状态/忽略缓存"]
        KeyMgr["快捷键与右键菜单策略器<br/>Enter 策略 / 幽灵剪切板 / 路径复制"]
    end

    subgraph VFS["统一虚拟文件系统层 (VFS Protocol)"]
        Router["VFS Router (按 URI Scheme 路由)"]
        LocalFS["LocalFileProvider<br/>FileManager + FSEvents + iCloud + Tags"]
        ArchiveFS["ArchiveFileProvider<br/>ZIP / TAR / 7z / RAR 虚拟只读与单文件解压"]
        RemoteFS["RemoteFileProvider<br/>SFTP / WebDAV / SMB / S3 / OSS"]
    end

    subgraph Sys["macOS 系统集成层"]
        QL["Quick Look (QLPreviewPanel / QLThumbnailGenerator)"]
        Vol["DiskArbitration & NSWorkspace<br/>外置盘挂载/安全弹出/默认 App 打开"]
        Viewer["NSFileViewer 默认查看器注册 & 全局快捷键"]
    end

    UI --> AppCore
    AppCore --> VFS
    UI --> QL
    LocalFS --> Vol
    AppCore --> Viewer
```

---

## 4. 关键子系统技术方案

### 4.1 统一虚拟文件系统抽象（VFS）

所有文件来源统一用标准 URI 标识：
- 本地文件 / 外置盘 / iCloud：`file:///Users/name/Projects/...`
- 压缩包内部：`archive:///Users/name/demo.zip!/src/main.swift`
- 远程服务器：`sftp://prod-server/var/log/`、`webdav://nas/docs/`、`s3://bucket-name/assets/`

核心协议 `FileSystemProvider`（基于 Swift 6 `Sendable` 与 `AsyncStream`）：

```swift
public protocol FileSystemProvider: Sendable {
    var scheme: String { get }
    var capabilities: ProviderCapabilities { get } // 是否支持写、重命名、废纸篓、实时监听、随机读

    /// 流式列出目录（支持超大目录分批吐出，避免首屏卡顿）
    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error>
    func metadata(for uri: FileURI) async throws -> FileItem
    func watchDirectory(at uri: FileURI) -> AsyncStream<FileSystemEvent>

    /// 传输流接口（支撑跨源拷贝，例如 S3 -> 本地、ZIP 内单文件 -> 桌面）
    func openReadStream(at uri: FileURI) async throws -> FileReadStream
    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> FileWriteStream

    func createDirectory(at uri: FileURI) async throws
    func move(from source: FileURI, to destination: FileURI) async throws
    func trash(itemAt uri: FileURI) async throws
    func deletePermanently(itemAt uri: FileURI) async throws
}
```

**跨源操作的优雅之处**：
当用户在左侧打开 `sftp://server/logs`、右侧打开 `file:///Users/me/Desktop` 并拖拽文件时，传输引擎只需从源 Provider 拉取 `FileReadStream`、向目标 Provider 写入 `FileWriteStream`，即可自动获得实时速率统计、暂停/恢复、校验和进度通知——完全不需要为每两种源写两两组合代码！

---

### 4.2 SwiftUI + AppKit 混合渲染策略

为什么不纯用 SwiftUI 的 `Table` / `LazyVGrid`？因为当一个目录包含 5 万个 `node_modules` 或素材文件时，纯 SwiftUI 列表的 Diff、框选（Marquee Rubber-Band Selection）、多选拖拽、实时键盘 Type-Ahead 与首帧滚动都会出现掉帧。

| 区域 | 采用技术 | 原因 |
| :--- | :--- | :--- |
| 窗口外壳、一体标题栏、多标签栏、工具栏、侧边栏、右侧 Inspector、设置页、命令面板、批量重命名弹窗 | **SwiftUI** | 极速迭代高颜值 UI，完美享受 Liquid Glass / Material、微动效与响应式数据流 |
| **列表视图（含树状展开）** | **AppKit `NSOutlineView`**（封装为 `NSViewRepresentable`） | 原生虚拟化行复用、平滑 120Hz ProMotion 滚动、丝滑列宽拖拽与原生框选 |
| **图标网格视图** | **AppKit `NSCollectionView` + CompositionalLayout** | 支持流畅橡皮筋框选、异步高清缩略图取消与复用、即时缩放尺寸滑块 |
| **分栏视图（Miller Columns）** | **自定义横向多列 `NSOutlineView` 协同容器**（比老旧 `NSBrowser` 样式可控得多） | 原生支持单/双栏内嵌、高颜值 Liquid Glass 选中态、精准列宽拖拽与末列预览衔接 |
| **空格预览 & 缩略图** | **`QLPreviewPanel` + `QLThumbnailGenerator`** | 100% 原生 Quick Look 体验，兼容系统已安装的全部插件（PSD、Blender、代码高亮等） |
| **底部内嵌同步终端** | **`SwiftTerm` (`LocalProcessTerminalView`)** | 原生 Metal/CoreText 渲染、完整 PTY + zsh/bash/fish 支持、零 Electron 负担 |

---

### 4.3 高性能数据管道与异步目录计算

1. **首屏 16ms 响应保障**：
   - 本地目录枚举使用底层 `URLResourceKey` 预取（`isDirectoryKey`, `fileSizeKey`, `contentModificationDateKey`, `ubiquitousItemDownloadingStatusKey`, `tagNamesKey`），避免逐项重复 `stat()` 系统调用。
   - 使用 `FSEvents` / `DispatchSourceFileSystemObject` 监听当前打开目录的变更，增量局部刷新，而不是整表重刷。
2. **异步计算文件夹真实大小**：
   - 单独维护低优先级后台 `FolderSizeActor`（带 LRU 缓存 + `FSEvents` 失效标记），只计算当前可视区域内文件夹的大小，切走目录时立即通过 Swift Structured Concurrency `Task.cancel()` 中断，绝不拖慢磁盘 I/O。
3. **缩略图与大目录内存控制**：
   - 使用 `QLThumbnailGenerator` + 二级缓存（内存 `NSCache` 限额 150MB + 磁盘临时缓存），滚动出可视区立即取消对应 `QLThumbnailGenerator.Request`。
4. **Git 状态探测不卡 UI**：
   - 仅当检测到当前目录或其祖先存在 `.git` 时，触发 `GitStatusActor`（debounce 150ms），通过轻量 `git status --porcelain=v2 -z --branch --untracked-files=normal` 一次性批量解析，避免为每个文件单独查询；对超大仓库（如文件数 > 20,000）自动降级为只显示分支名。

---

### 4.4 传输任务引擎与真正「剪切」机制

- **真正意义上的 `Cmd+X` 剪切**：
  - 内部维护应用级 `CutboardState`（记录待移动的 `FileURI` 列表），同时兼容写入标准 `NSPasteboard`（允许把文件直接粘贴到其他 macOS 应用作为复制）。
  - 被剪切项在所有视图中渲染为 **50% 透明度 + 虚线微轮廓的“幽灵态”**；按下 `Esc` 或重新复制/剪切自动取消幽灵态。
  - 在目标目录按 `Cmd+V` 时：若同卷本地移动，直接原子 `rename` 毫秒完成；若跨卷或跨协议（如外置盘/SFTP），走传输队列「复制完成后校验并删除源」。
- **独立任务队列与冲突解决**：
  - 顶栏右侧呈现紧凑的「环形进度胶囊」，点击展开悬浮传输面板：支持多任务并发/排队、单个任务暂停/继续/取消、实时 MB/s 速率曲线。
  - 遇同名文件冲突时弹出清晰对比弹窗（展示双方大小、修改时间、缩略图），提供：**跳过 / 替换 / 保留两者 / 合并文件夹**，并可勾选「对剩余冲突全部应用」。
- **完整撤销栈（Undo / Redo）**：
  - 本地重命名、批量重命名、移动、新建文件/文件夹、移至废纸篓均记录逆向事务，支持 `Cmd+Z` / `Cmd+Shift+Z` 安全撤回。

---

### 4.5 压缩包直读与远程协议引擎

- **压缩包直读（`ArchiveFileProvider`）**：
  - 底层集成 **libarchive**（通过 XCFramework / C-interop）+ **7z/RAR 扩展解码支持**。
  - 双击 `.zip` / `.tar.gz` / `.7z` / `.rar` 时（可在设置切换：双击直读浏览 vs 双击直接解压），直接在当前标签页进入虚拟路径 `archive:///path/demo.zip!/`，面包屑栏以特殊胶囊徽标高亮当前处于压缩包内。
  - 选中包内文件按空格预览或拖出到桌面时，仅按需流式解压该单个文件到临时缓存目录，大压缩包也能秒开。
- **远程连接器（`RemoteFileProvider`）**：
  - 书签密码与 SSH 私钥口令全部存入 **macOS Keychain**，绝不明文落盘。
  - 协议栈规划：
    - **SFTP**：`Citadel`（基于 Apple `SwiftNIO` + `NIOSSH`，纯 Swift 高性能、支持 SSH Config 与代理跳转）
    - **WebDAV / S3 / 阿里云 OSS / Cloudflare R2**：基于原生 `URLSession` + AWS SigV4 签名实现，零重量级依赖
    - **SMB / FTP**：优先复用系统 `NetFS` 挂载能力 + 按需轻量客户端封装（SMB 在 macOS 下结合原生 SMBClient 稳定性最高，同时提供应用内凭据管理与侧边栏书签统一入口）
  - 断点续传：大文件传输记录已写入字节偏移量，支持网络波动后自动重试与继续传输。

---

### 4.6 底部内嵌同步终端

- 使用 `SwiftTerm` 在主窗口底部提供可折叠终端抽屉（快捷键 `Ctrl+~` 或 `Cmd+J`）。
- **双向路径联动**：
  - 文件区切换目录时，如果当前终端处于空闲提示符状态（通过 OSC 7 / 进程组前台检测确认没有正在运行的命令），自动静默切换终端工作目录（避免打断正在跑的 `npm run dev` 或 `ssh` 会话）。
  - 终端内执行 `cd` 切换目录时，通过 Shell Integration（OSC 7 转义序列）可选反向同步文件区目录，真正做到「图形 + 命令行合二为一」。

---

### 4.7 macOS 系统级「替代 Finder」方案与权限引导

由于 macOS SIP（系统完整性保护）禁止卸载 `/System/Library/CoreServices/Finder.app`，业界最稳定、零风险的“深度替代”组合策略如下：

1. **一键接管默认文件夹查看器（`NSFileViewer`）**：
   - 在应用设置中提供开关，自动执行等效操作：
     ```bash
     defaults write -g NSFileViewer -string "com.yourorg.folio"
     defaults write com.apple.LaunchServices/com.apple.launchservices.secure LSHandlers -array-add '{LSHandlerContentType="public.folder";LSHandlerRoleAll="com.yourorg.folio";}'
     ```
   - 效果：从 Chrome、VS Code、Raycast、微信、Slack 点击「在访达中显示」时，系统自动拉起 Folio 并精准高亮选中该文件！同时提供一键「恢复系统默认 Finder」按钮，零心理负担。
2. **首次启动权限引导流（非沙盒）**：
   - 清晰、体面的分步引导卡片：检测是否已获得 **完全磁盘访问权限（Full Disk Access）**（用于读取 `~/Library`、外置卷、废纸篓与全盘文件），一键直达 `x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles`。
   - 自动化权限（Automation，可选）：用于与 Terminal/iTerm2 等外部工具通信。
3. **全局热键与菜单栏常驻**：
   - 支持配置全局呼出快捷键（如 `Option+Space` 或 `Cmd+Shift+E`）瞬间唤起主窗口或新建标签页。
   - 可选菜单栏轻量图标，点击快速访问收藏目录、近期挂载盘、传输进度与远程书签。
4. **分发与更新**：
   - 通过 Developer ID Application 证书签名 + Apple 公证（Notarization），生成精美 DMG 与 Homebrew Cask，集成 **Sparkle 2** 实现原生无感自动更新。
