# 分期开发路线图与工程组织方案

为了避免“一口吃成胖子”导致项目烂尾，我们把整套架构拆成 **4 个清晰可交付的里程碑**——**Phase 1 完成时你就能在日常主力使用它替代本地 Finder**，后续每个阶段像搭积木一样平滑叠加，绝不推翻重来。

---

## 1. 四期迭代路线图

```mermaid
flowchart LR
    P1["Phase 1: 主力核心 MVP<br/>单/双栏 · 三视图 · 多标签<br/>剪切/队列 · 路径复制 · Quick Look"]
    P2["Phase 2: 效率与开发者增强<br/>Cmd+K · 批量重命名 · Git 状态<br/>内嵌同步终端 · 外部工具联动"]
    P3["Phase 3: 统一 VFS 全家桶<br/>ZIP/7z/RAR 压缩包直读<br/>SFTP/WebDAV/SMB/S3 直连"]
    P4["Phase 4: 系统接管与发布打磨<br/>NSFileViewer 接管 · 权限引导<br/>菜单栏/热键 · 公证与自动更新"]

    P1 --> P2 --> P3 --> P4
```

### Phase 1：高颜值主力核心 MVP（先做到日常能顺手用！）
- **核心骨架**：SwiftUI + AppKit 混合工程搭建，实现 `FolioSurface` 材质渐进层（macOS 26/27 Liquid Glass + macOS 15 毛玻璃降级）与浅/深色、标准/紧凑双密度切换。
- **窗口与导航**：一体化多标签页、一键切换单/左右双栏、可点击/可编辑路径面包屑、左侧栏（收藏/外置卷/安全弹出/iCloud Drive/彩色标签）、右侧可折叠 Inspector。
- **三视图打磨**：`NSOutlineView` 列表视图（树状展开 + 文件夹置顶）、`NSCollectionView` 图标网格视图（异步缩略图 + 尺寸滑块）、分栏视图（Miller Columns）。
- **刚需操作闭环**：
  - 真正 `Cmd+X` 剪切（含幽灵态与 `Esc` 取消）、复制/移动/删除/撤销栈；
  - 独立传输任务队列（暂停/速率/冲突策略弹窗）；
  - **右键一级菜单直出：完整复制绝对路径、新标签页打开、双栏另一侧打开、新建文件模板**；
  - 原生空格 `QLPreviewPanel` 快速查看 + 实时目录监听（`FSEvents`）+ 后台异步文件夹大小计算；
  - 基础瞬时过滤 + Spotlight 检索。

### Phase 2：效率飞升与开发者深度联动
- **全局命令面板（`Cmd+K`）**：模糊检索所有菜单命令、快速跳转收藏/最近目录、切换主题密度与打开外部工具。
- **可视化批量重命名引擎**：支持查找替换、正则捕获组、递增序列、大小写转换、插入日期/元数据，并提供修改前后左右实时 Diff 预览与一键 `Cmd+Z` 整批撤回。
- **右键外部工具生态**：自动扫描本机已安装的终端（Terminal / iTerm2 / Warp / Ghostty）与编辑器（VS Code / Cursor / Xcode / Zed），一键打开当前目录或文件。
- **增强右侧预览**：代码语法高亮预览、Markdown 渲染预览、音视频快捷播放条、哈希计算（MD5/SHA-256）与 POSIX 权限可视化编辑。
- **Git 状态增强**：异步检测仓库分支与文件修改/新增状态标记。
- **底部内嵌同步终端**：集成 `SwiftTerm` + PTY，实现与当前活动窗格的智能目录双向同步。
- **快捷键自定义面板**：包含「Enter 打开 vs Enter 重命名」一键预设开关。

### Phase 3：统一 VFS 进阶——压缩包直读 & 远程直连
- **压缩包直读（`ArchiveFileProvider`）**：集成 `libarchive` 等解码器，将 `.zip` / `.tar.*` / `.7z` / `.rar` 当普通目录打开、预览、搜索，并支持单文件直接拖拽释放。
- **远程协议直连（`RemoteFileProvider`）**：
  - 左侧栏新增「远程连接」管理分组，凭据统一加密托管于 macOS Keychain；
  - 首批落地 **SFTP**（`Citadel` / SwiftNIO）与 **WebDAV / S3 / OSS**；
  - 结合原生挂载与连接管理支持 **SMB / FTP**；
  - 支持本地 ↔ 远程、远程 ↔ 远程的双栏拖拽与断点续传。

### Phase 4：系统深度接管与公开发布准备
- **一键替代系统默认查看器**：安全封装 `NSFileViewer` 与 LaunchServices 设置及一键还原机制。
- **权限与引导体验**：精美的首次启动引导流程（完全磁盘访问权限检测、快捷键偏好选择、导入 Finder 侧边栏收藏）。
- **常驻与快捷入口**：全局热键唤醒、可选轻量菜单栏图标、macOS 右键「服务」扩展（在任意位置呼出 Folio）。
- **发布工程化**：Developer ID 签名脚本、Apple Notarization 公证流水线、Sparkle 2 自动更新、性能基准测试（10 万文件目录打开 < 300ms、空闲内存 < 80MB）。

---

## 2. 推荐模块化工程目录结构

采用 **Xcode App Target + 本地 Swift Package 多模块解耦**，清晰隔离 UI、VFS 与系统能力，方便单元测试与多人/多 Agent 并行开发：

```text
filework/
├── docs/                                # 产品规划、设计规范与 UI 原型
│   ├── 01-product-and-architecture.md
│   ├── 02-design-system-and-ui.md
│   ├── 03-roadmap-and-project-structure.md
│   └── ui-prototype.html
├── App/                                 # macOS 主应用入口（AppDelegate / Scenes / Assets）
│   ├── FolioApp.swift
│   ├── Info.plist
│   └── Folio.entitlements               # 非沙盒配置（关闭 App Sandbox）
└── Packages/                            # 本地 Swift Packages（核心逻辑解耦）
    ├── FolioDesignSystem/               # 色彩/排版/密度 Token + macOS 15~27 材质渐进层
    ├── FolioVFS/                        # FileURI、FileItem、FileSystemProvider 协议与路由
    ├── FolioLocalFS/                    # 本地盘、FSEvents、iCloud、彩色标签、外置卷管理
    ├── FolioArchiveFS/                  # Phase 3: ZIP/TAR/7z/RAR 虚拟文件系统
    ├── FolioRemoteFS/                   # Phase 3: SFTP/WebDAV/SMB/S3 协议实现 + Keychain
    ├── FolioTransferEngine/             # 传输任务队列、冲突策略、幽灵剪切板、Undo/Redo 事务
    ├── FolioBrowserViews/               # AppKit 桥接高性能三视图 + Quick Look + 缩略图管道
    ├── FolioTerminal/                   # Phase 2: SwiftTerm PTY 同步终端抽屉
    └── FolioSystemIntegration/          # NSFileViewer 接管、全局热键、外部 App 探测与联动
```

---

## 3. 核心外部依赖选型（克制精简，全部原生生态）

| 能力 | 推荐方案 / 库 | 说明 |
| :--- | :--- | :--- |
| 内嵌终端 | `SwiftTerm` | 纯 Swift、高性能 macOS 原生终端控件，无外部二进制烦恼 |
| SFTP 协议 | `Citadel` (基于 Apple `swift-nio-ssh`) | 苹果官方 SwiftNIO 生态，并发稳定 |
| 压缩包直读 | `libarchive`（系统/XCFramework）+ 7z/unrar 按需封装 | 行业标准，流式单文件读取性能极佳 |
| 语法高亮预览 | `Highlightr` 或 `Tree-sitter`（Swift 绑定） | 支持百种编程语言，与浅/深色主题自动匹配 |
| 全局热键 | `KeyboardShortcuts` (sindresorhus) | macOS 原生开源事实标准，支持用户自由录制键位 |
| 自动更新 | `Sparkle` 2.x | macOS 非沙盒应用自动更新黄金标准 |

---

## 4. 动手编码前的环境准备备忘

在检测你的开发机环境时发现一个小前置项：
- **本机环境**：macOS 27.0.1 + Xcode 27.2 已安装就绪。
- **需提前执行一步**：当前 `xcodebuild` 提示尚未同意新版 Xcode 许可协议。开工编译 Swift 项目前，只需在终端执行一次：
  ```bash
  sudo xcodebuild -license accept
  ```
- 如果未来要公证分发给他人，再准备 Apple Developer Program 证书即可；个人开发与本地运行阶段完全免费，无需付费账号。
