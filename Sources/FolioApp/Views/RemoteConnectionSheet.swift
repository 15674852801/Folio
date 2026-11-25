import SwiftUI
import AppKit
import FolioCore
import FolioDesignSystem

public struct RemoteConnectionSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let editingBookmark: RemoteBookmark?
    private let onSave: (RemoteBookmark, String?) -> Void
    private let onDelete: ((RemoteBookmark) -> Void)?

    @State private var name: String
    @State private var protocolType: RemoteProtocol
    @State private var host: String
    @State private var portText: String
    @State private var username: String
    @State private var secret: String
    @State private var basePath: String
    @State private var useTLS: Bool
    @State private var bucket: String
    @State private var region: String
    @State private var endpointURL: String
    @State private var sshKeyPath: String
    @State private var shareName: String
    @State private var validationError: String?

    public init(
        bookmark: RemoteBookmark? = nil,
        onSave: @escaping (RemoteBookmark, String?) -> Void,
        onDelete: ((RemoteBookmark) -> Void)? = nil
    ) {
        self.editingBookmark = bookmark
        self.onSave = onSave
        self.onDelete = onDelete

        _name = State(initialValue: bookmark?.name ?? "")
        _protocolType = State(initialValue: bookmark?.protocolType ?? .sftp)
        _host = State(initialValue: bookmark?.host ?? "")
        _portText = State(initialValue: bookmark?.port.map(String.init) ?? "")
        _username = State(initialValue: bookmark?.username ?? "")
        _secret = State(initialValue: bookmark.flatMap { RemoteBookmarkStore.shared.secret(for: $0) } ?? "")
        _basePath = State(initialValue: bookmark?.basePath ?? "/")
        _useTLS = State(initialValue: bookmark?.useTLS ?? true)
        _bucket = State(initialValue: bookmark?.bucket ?? "")
        _region = State(initialValue: bookmark?.region ?? "us-east-1")
        _endpointURL = State(initialValue: bookmark?.endpointURL ?? "")
        _sshKeyPath = State(initialValue: bookmark?.sshKeyPath ?? "")
        _shareName = State(initialValue: bookmark?.shareName ?? "")
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: FolioIcons.symbolName(for: protocolType.fileScheme))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(FolioColors.remoteBadge)
                    Text(editingBookmark == nil ? "新建远程连接 (VFS)" : "编辑远程连接")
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

            // Protocol Segmented Picker
            Picker("协议类型", selection: $protocolType) {
                ForEach(RemoteProtocol.allCases) { proto in
                    Text(proto.displayName).tag(proto)
                }
            }
            .pickerStyle(.segmented)

            Form {
                TextField("书签名称", text: $name, prompt: Text("例如：生产服务器 / 家庭 NAS"))
                TextField(hostLabel, text: $host, prompt: Text(hostPlaceholder))

                HStack {
                    TextField("端口（默认 \(protocolType.defaultPort)）", text: $portText)
                        .frame(width: 170)
                    if protocolType == .webdav || protocolType == .s3 {
                        Toggle("使用 HTTPS / TLS", isOn: $useTLS)
                    }
                }

                if protocolType == .s3 {
                    TextField("Bucket 名称", text: $bucket, prompt: Text("my-assets-bucket"))
                    TextField("Region 区域", text: $region, prompt: Text("us-east-1 / oss-cn-hangzhou"))
                    TextField("自定义 Endpoint（可选）", text: $endpointURL, prompt: Text("https://oss-cn-hangzhou.aliyuncs.com"))
                    TextField("Access Key ID", text: $username)
                    SecureField("Secret Access Key（存入 macOS 钥匙串）", text: $secret)
                } else {
                    TextField("用户名", text: $username, prompt: Text("root / admin"))
                    SecureField(
                        protocolType == .sftp ? "密码 / 私钥口令（存入钥匙串）" : "密码（存入 macOS 钥匙串）",
                        text: $secret
                    )
                }

                if protocolType == .sftp {
                    HStack {
                        TextField("SSH 私钥路径（可选）", text: $sshKeyPath, prompt: Text("~/.ssh/id_ed25519"))
                        Button("选择…") {
                            pickSSHKeyFile()
                        }
                    }
                }

                if protocolType == .smb {
                    TextField("共享名称 (Share)", text: $shareName, prompt: Text("Public / Media"))
                }

                TextField("初始目录路径", text: $basePath, prompt: Text("/"))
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
            }

            HStack {
                if let existing = editingBookmark, let onDelete {
                    Button("删除此连接", role: .destructive) {
                        onDelete(existing)
                        dismiss()
                    }
                }

                Label("凭据通过 macOS Keychain 加密保存", systemImage: "lock.shield.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(FolioColors.textTertiary)

                Spacer()

                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(editingBookmark == nil ? "保存并连接" : "保存修改") {
                    saveBookmark()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 520)
        .background(FolioColors.canvas)
    }

    private var hostLabel: String {
        protocolType == .s3 ? "主机名 / 域名" : "服务器地址"
    }

    private var hostPlaceholder: String {
        switch protocolType {
        case .sftp: return "192.168.1.10 或 prod.example.com"
        case .webdav: return "nas.local 或 dav.example.com"
        case .s3: return "s3.amazonaws.com 或 oss-cn-hangzhou.aliyuncs.com"
        case .smb: return "192.168.1.20 或 nas.local"
        }
    }

    private func pickSSHKeyFile() {
        let panel = NSOpenPanel()
        panel.showsHiddenFiles = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if panel.runModal() == .OK, let url = panel.url {
            sshKeyPath = url.path
        }
    }

    private func saveBookmark() {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            validationError = "请输入服务器地址或主机名"
            return
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = trimmedName.isEmpty ? trimmedHost : trimmedName
        let parsedPort = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines))

        let bookmark = RemoteBookmark(
            id: editingBookmark?.id ?? UUID(),
            name: effectiveName,
            protocolType: protocolType,
            host: trimmedHost,
            port: parsedPort,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            basePath: basePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "/" : basePath.trimmingCharacters(in: .whitespacesAndNewlines),
            useTLS: useTLS,
            bucket: bucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : bucket.trimmingCharacters(in: .whitespacesAndNewlines),
            region: region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : region.trimmingCharacters(in: .whitespacesAndNewlines),
            endpointURL: endpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : endpointURL.trimmingCharacters(in: .whitespacesAndNewlines),
            sshKeyPath: sshKeyPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : sshKeyPath.trimmingCharacters(in: .whitespacesAndNewlines),
            shareName: shareName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : shareName.trimmingCharacters(in: .whitespacesAndNewlines)
        )

        onSave(bookmark, secret.isEmpty ? nil : secret)
        dismiss()
    }
}
