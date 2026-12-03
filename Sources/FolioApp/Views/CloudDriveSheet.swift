import SwiftUI
import AppKit
import FolioCore
import FolioDesignSystem

/// Native macOS sheet for adding or editing a custom cloud drive / sync folder in「位置与云盘」.
public struct CloudDriveSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let editingDrive: CloudDriveItem?
    private let hiddenSystemDrives: [CloudDriveItem]
    private let onRestoreSystemDrive: ((CloudDriveItem) -> Void)?
    private let onSave: (CloudDriveItem) -> Void
    private let onDelete: ((CloudDriveItem) -> Void)?

    @State private var name: String
    @State private var pathText: String
    @State private var selectedKind: CloudDriveKind
    @State private var symbolName: String
    @State private var validationError: String?

    private static let presetKinds: [CloudDriveKind] = [
        .googleDrive,
        .oneDrive,
        .dropbox,
        .cloud115,
        .aliyunDrive,
        .baiduNetdisk,
        .jianguoyun,
        .custom
    ]

    private static let iconOptions: [(symbol: String, label: String)] = [
        ("cloud.fill", "云盘"),
        ("icloud.fill", "云同步"),
        ("externaldrive.connected.to.line.below.fill", "挂载盘"),
        ("externaldrive.fill", "存储卷"),
        ("folder.fill", "文件夹"),
        ("shippingbox.fill", "同步盒"),
        ("cube.box.fill", "空间"),
        ("globe", "网络")
    ]

    public init(
        drive: CloudDriveItem? = nil,
        hiddenSystemDrives: [CloudDriveItem] = [],
        onRestoreSystemDrive: ((CloudDriveItem) -> Void)? = nil,
        onSave: @escaping (CloudDriveItem) -> Void,
        onDelete: ((CloudDriveItem) -> Void)? = nil
    ) {
        self.editingDrive = drive
        self.hiddenSystemDrives = hiddenSystemDrives
        self.onRestoreSystemDrive = onRestoreSystemDrive
        self.onSave = onSave
        self.onDelete = onDelete

        _name = State(initialValue: drive?.name ?? "")
        _pathText = State(initialValue: drive?.uri.displayPath ?? "")
        _selectedKind = State(initialValue: drive?.kind ?? .googleDrive)
        _symbolName = State(initialValue: drive?.symbolName ?? CloudDriveKind.googleDrive.defaultSymbolName)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: symbolName)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(FolioColors.accent)
                    Text(editingDrive == nil ? "添加自定义云盘 / 同步目录" : "编辑自定义云盘")
                        .font(.system(size: 15, weight: .semibold))
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(FolioColors.textTertiary)
                }
                .buttonStyle(.plain)
            }

            // Hidden system drives one-click restore strip
            if editingDrive == nil && !hiddenSystemDrives.isEmpty, let onRestoreSystemDrive {
                VStack(alignment: .leading, spacing: 6) {
                    Text("已隐藏的系统云盘（点击恢复到侧边栏）")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(FolioColors.textSecondary)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(hiddenSystemDrives) { hidden in
                                Button {
                                    onRestoreSystemDrive(hidden)
                                    dismiss()
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "plus.circle.fill")
                                            .font(.system(size: 11))
                                            .foregroundStyle(FolioColors.accent)
                                        Text("恢复 \(hidden.name)")
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(FolioColors.textPrimary)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(FolioColors.accentSoft)
                                    )
                                }
                                .buttonStyle(.plain)
                                .help(hidden.uri.displayPath)
                            }
                        }
                        .padding(.vertical, 1)
                    }
                }
            }

            // Quick cloud service presets
            VStack(alignment: .leading, spacing: 6) {
                Text("快捷预设")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(FolioColors.textSecondary)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Self.presetKinds) { kind in
                            let isSelected = selectedKind == kind
                            Button {
                                applyPreset(kind)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: kind.defaultSymbolName)
                                        .font(.system(size: 11))
                                    Text(kind.displayName)
                                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                                }
                                .foregroundStyle(isSelected ? Color.white : FolioColors.textPrimary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(isSelected ? FolioColors.accent : FolioColors.hover)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 1)
                }
            }

            Form {
                TextField("显示名称", text: $name, prompt: Text("例如：Google Drive / 115网盘 / 工作云盘"))

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("本地挂载或同步路径", text: $pathText, prompt: Text("~/Library/CloudStorage/GoogleDrive-… 或 /Volumes/…"))
                            .font(FolioTypography.monoPath(12))
                        Button("选择文件夹…") {
                            pickDirectory(initialURL: suggestedInitialDirectory())
                        }
                    }

                    HStack(spacing: 8) {
                        let cloudStorageURL = CloudDriveManager.cloudStorageDirectoryURL()
                        if FileManager.default.fileExists(atPath: cloudStorageURL.path) {
                            Button {
                                pickDirectory(initialURL: cloudStorageURL)
                            } label: {
                                Label("从系统 CloudStorage 选择…", systemImage: "icloud.and.arrow.down")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.link)
                        }

                        Button {
                            pickDirectory(initialURL: URL(fileURLWithPath: "/Volumes"))
                        } label: {
                            Label("从 /Volumes 挂载点选择…", systemImage: "externaldrive")
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.link)
                    }
                }

                LabeledContent("侧边栏图标") {
                    HStack(spacing: 6) {
                        ForEach(Self.iconOptions, id: \.symbol) { option in
                            let isChosen = symbolName == option.symbol
                            Button {
                                symbolName = option.symbol
                            } label: {
                                Image(systemName: option.symbol)
                                    .font(.system(size: 13))
                                    .foregroundStyle(isChosen ? Color.white : FolioColors.textSecondary)
                                    .frame(width: 28, height: 24)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(isChosen ? FolioColors.accent : FolioColors.hover)
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(option.label)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            if let error = validationError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(FolioColors.gitDeleted)
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(FolioColors.gitDeleted)
                }
                .padding(.horizontal, 4)
            } else {
                Label("支持 Google Drive、OneDrive、Dropbox、115、rclone mount 及任意本地同步文件夹", systemImage: "info.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(FolioColors.textTertiary)
                    .padding(.horizontal, 4)
            }

            HStack {
                if let existing = editingDrive, let onDelete {
                    Button("移除此云盘", role: .destructive) {
                        onDelete(existing)
                        dismiss()
                    }
                }

                Spacer()

                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(editingDrive == nil ? "添加到侧边栏" : "保存修改") {
                    saveDrive()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 540)
        .background(FolioColors.canvas)
    }

    private func applyPreset(_ kind: CloudDriveKind) {
        selectedKind = kind
        symbolName = kind.defaultSymbolName
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || Self.presetKinds.contains(where: { $0.displayName == name }) {
            name = kind == .custom ? "" : kind.displayName
        }
        // Auto-fill path if the user hasn't chosen one yet and a matching system drive exists.
        if pathText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let detected = CloudDriveManager.discoverSystemCloudDrives()
            if let match = detected.first(where: { $0.kind == kind }) {
                pathText = match.uri.displayPath
            }
        }
    }

    private func suggestedInitialDirectory() -> URL {
        let trimmed = pathText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let expanded = (trimmed as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                return URL(fileURLWithPath: expanded)
            }
        }
        let cloudStorage = CloudDriveManager.cloudStorageDirectoryURL()
        if FileManager.default.fileExists(atPath: cloudStorage.path) {
            return cloudStorage
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    private func pickDirectory(initialURL: URL) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = initialURL
        panel.prompt = "选择目录"
        panel.message = "请选择云盘同步目录或本地挂载点（如 ~/Library/CloudStorage/GoogleDrive-…）"

        if panel.runModal() == .OK, let url = panel.url {
            pathText = url.path
            validationError = nil

            let inferred = CloudDriveManager.parseCloudStorageFolderName(url.lastPathComponent)
            if inferred.kind != .custom {
                selectedKind = inferred.kind
                symbolName = inferred.kind.defaultSymbolName
            }
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                name = inferred.kind != .custom ? inferred.baseName : url.lastPathComponent
            }
        }
    }

    private func saveDrive() {
        let trimmedPath = pathText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else {
            validationError = "请选择或输入云盘目录路径"
            return
        }

        let expanded = trimmedPath.hasPrefix("~")
            ? (trimmedPath as NSString).expandingTildeInPath
            : trimmedPath
        guard expanded.hasPrefix("/") else {
            validationError = "请输入以 / 或 ~ 开头的有效本地路径"
            return
        }

        let uri = FileURI.file(expanded)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: uri.path, isDirectory: &isDir), !isDir.boolValue {
            validationError = "所选路径是文件而非文件夹，请选择目录路径"
            return
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName: String
        if !trimmedName.isEmpty {
            effectiveName = trimmedName
        } else {
            let inferred = CloudDriveManager.parseCloudStorageFolderName(uri.lastPathComponent)
            effectiveName = inferred.kind != .custom ? inferred.baseName : uri.lastPathComponent
        }

        let finalKind = selectedKind == .custom
            ? CloudDriveManager.inferCloudDriveKind(from: effectiveName)
            : selectedKind

        let drive = CloudDriveItem(
            id: editingDrive?.id ?? "custom:\(UUID().uuidString)",
            name: effectiveName,
            uri: uri,
            kind: finalKind,
            source: .custom,
            symbolName: symbolName
        )
        onSave(drive)
        dismiss()
    }
}
