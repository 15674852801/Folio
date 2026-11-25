import SwiftUI
import FolioCore
import FolioDesignSystem

public struct PaletteCommand: Identifiable {
    public let id: String
    public let title: String
    public let subtitle: String?
    public let category: String
    public let symbolName: String
    public let shortcutHint: String?
    public let action: @MainActor () -> Void

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        category: String = "操作",
        symbolName: String = "command",
        shortcutHint: String? = nil,
        action: @escaping @MainActor () -> Void
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.category = category
        self.symbolName = symbolName
        self.shortcutHint = shortcutHint
        self.action = action
    }
}

/// Global Cmd+K Fuzzy Command & Quick-Jump Palette.
public struct CommandPaletteView: View {
    public let commands: [PaletteCommand]
    public let onDismiss: () -> Void

    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @FocusState private var isSearchFocused: Bool

    public init(commands: [PaletteCommand], onDismiss: @escaping () -> Void) {
        self.commands = commands
        self.onDismiss = onDismiss
    }

    private var filteredCommands: [PaletteCommand] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return commands }
        let needle = trimmed.lowercased()
        let scored: [(cmd: PaletteCommand, score: Int)] = commands.compactMap { cmd in
            let titleLower = cmd.title.lowercased()
            let subLower = (cmd.subtitle ?? "").lowercased()
            let catLower = cmd.category.lowercased()
            let keyLower = (cmd.shortcutHint ?? "").lowercased()

            if titleLower.hasPrefix(needle) {
                return (cmd, 120)
            } else if titleLower.contains(needle) {
                return (cmd, 90)
            } else if subLower.contains(needle) || catLower.contains(needle) || keyLower.contains(needle) {
                return (cmd, 65)
            } else if fuzzyMatches(needle: needle, haystack: titleLower) {
                return (cmd, 45)
            } else if !subLower.isEmpty && fuzzyMatches(needle: needle, haystack: subLower) {
                return (cmd, 30)
            }
            return nil
        }
        return scored.sorted { $0.score > $1.score }.map(\.cmd)
    }

    public var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .onTapGesture {
                    onDismiss()
                }

            VStack(spacing: 0) {
                // Search Header
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(FolioColors.textSecondary)

                    TextField("搜索命令、快速跳转收藏/远程目录、切换视图或外观…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .foregroundStyle(FolioColors.textPrimary)
                        .focused($isSearchFocused)
                        .onSubmit {
                            executeSelected()
                        }

                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(FolioColors.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }

                    Text("ESC")
                        .font(FolioTypography.monoPath(10))
                        .foregroundStyle(FolioColors.textTertiary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(FolioColors.hover))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(FolioColors.borderSubtle)
                        .frame(height: 1)
                }

                // Results List
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 2) {
                            if filteredCommands.isEmpty {
                                VStack(spacing: 6) {
                                    Image(systemName: "command")
                                        .font(.system(size: 22))
                                        .foregroundStyle(FolioColors.textTertiary)
                                    Text("没有匹配的命令或路径")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(FolioColors.textTertiary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 34)
                            } else {
                                ForEach(Array(filteredCommands.enumerated()), id: \.element.id) { idx, cmd in
                                    let isSelected = idx == selectedIndex
                                    Button {
                                        onDismiss()
                                        cmd.action()
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: cmd.symbolName)
                                                .font(.system(size: 13.5))
                                                .foregroundStyle(isSelected ? FolioColors.accent : FolioColors.textSecondary)
                                                .frame(width: 22)

                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(cmd.title)
                                                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                                                    .foregroundStyle(FolioColors.textPrimary)
                                                    .lineLimit(1)
                                                if let sub = cmd.subtitle, !sub.isEmpty {
                                                    Text(sub)
                                                        .font(FolioTypography.monoPath(10.5))
                                                        .foregroundStyle(FolioColors.textTertiary)
                                                        .lineLimit(1)
                                                        .truncationMode(.middle)
                                                }
                                            }

                                            Spacer(minLength: 8)

                                            Text(cmd.category)
                                                .font(.system(size: 10, weight: .medium))
                                                .foregroundStyle(FolioColors.textTertiary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Capsule().fill(FolioColors.hover))

                                            if let shortcut = cmd.shortcutHint, !shortcut.isEmpty {
                                                Text(shortcut)
                                                    .font(FolioTypography.monoPath(10.5))
                                                    .foregroundStyle(isSelected ? FolioColors.accent : FolioColors.textSecondary)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(
                                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                            .fill(isSelected ? FolioColors.accentSoft : FolioColors.hover)
                                                    )
                                            }
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 7)
                                        .background(
                                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                .fill(isSelected ? FolioColors.selectedActive : Color.clear)
                                                .overlay {
                                                    if isSelected {
                                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                            .strokeBorder(FolioColors.selectedActiveBorder, lineWidth: 0.75)
                                                    }
                                                }
                                        )
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .id(cmd.id)
                                    .onHover { hovering in
                                        if hovering {
                                            selectedIndex = idx
                                        }
                                    }
                                }
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 340)
                    .onChange(of: selectedIndex) { _, newIdx in
                        if filteredCommands.indices.contains(newIdx) {
                            proxy.scrollTo(filteredCommands[newIdx].id, anchor: .center)
                        }
                    }
                }

                // Footer Hints
                HStack(spacing: 14) {
                    Label("↑↓ 移动选择", systemImage: "arrow.up.arrow.down")
                    Label("↵ 执行命令", systemImage: "return")
                    Spacer()
                    Text("共 \(filteredCommands.count) 条命令")
                        .monospacedDigit()
                }
                .font(.system(size: 10.5))
                .foregroundStyle(FolioColors.textTertiary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(FolioColors.canvasAlt)
                .overlay(alignment: .top) {
                    Rectangle().fill(FolioColors.borderSubtle).frame(height: 1)
                }
            }
            .frame(width: 560)
            .folioSurface(.popoverPanel, cornerRadius: 16)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.top, 64)
        }
        .onAppear {
            isSearchFocused = true
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onKeyPress(.upArrow) {
            if !filteredCommands.isEmpty {
                selectedIndex = (selectedIndex - 1 + filteredCommands.count) % filteredCommands.count
            }
            return .handled
        }
        .onKeyPress(.downArrow) {
            if !filteredCommands.isEmpty {
                selectedIndex = (selectedIndex + 1) % filteredCommands.count
            }
            return .handled
        }
        .onKeyPress(.escape) {
            onDismiss()
            return .handled
        }
    }

    private func executeSelected() {
        guard filteredCommands.indices.contains(selectedIndex) else { return }
        let cmd = filteredCommands[selectedIndex]
        onDismiss()
        cmd.action()
    }

    private func fuzzyMatches(needle: String, haystack: String) -> Bool {
        var idx = haystack.startIndex
        for ch in needle {
            guard let found = haystack[idx...].firstIndex(of: ch) else {
                return false
            }
            idx = haystack.index(after: found)
        }
        return true
    }
}
