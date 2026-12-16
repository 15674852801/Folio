import SwiftUI
import FolioCore
import FolioDesignSystem
import FolioTransfer

/// Interactive visual Batch Rename sheet wired directly to `BatchRenameEngine` and `UndoTransactionManager`.
public struct BatchRenameSheet: View {
    @Environment(\.dismiss) private var dismiss

    public let items: [FileItem]
    public let router: VFSRouter
    public let undoManager: UndoTransactionManager
    public let onCompleted: ([RenamePair]) -> Void

    @State private var spec = BatchRenameSpec()
    @State private var plan: BatchRenamePlan
    @State private var isExecuting = false
    @State private var executionError: String?
    @State private var sequenceRangeError: String?

    /// Sane bounds for user-entered sequence start/step values. This keeps interactive input far
    /// away from `Int` overflow; the engine additionally guards programmatic specs against overflow.
    private static let sequenceValueLimit = 1_000_000_000

    public init(
        items: [FileItem],
        router: VFSRouter = .shared,
        undoManager: UndoTransactionManager = .shared,
        onCompleted: @escaping ([RenamePair]) -> Void
    ) {
        self.items = items
        self.router = router
        self.undoManager = undoManager
        self.onCompleted = onCompleted
        let initialSpec = BatchRenameSpec()
        _spec = State(initialValue: initialSpec)
        _plan = State(initialValue: BatchRenameEngine.preview(items: items, spec: initialSpec))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "pencil.and.list.clipboard")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(FolioColors.accent)
                    Text("可视化批量重命名")
                        .font(.system(size: 15, weight: .semibold))
                    Text("共 \(items.count) 项")
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(FolioColors.textSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(FolioColors.hover))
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

            // Rules Configuration Grid
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("作用范围")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(FolioColors.textTertiary)
                        Picker("", selection: $spec.scope) {
                            ForEach(NameTargetScope.allCases) { scope in
                                Text(scope.localizedTitle).tag(scope)
                            }
                        }
                        .labelsHidden()
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("大小写转换")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(FolioColors.textTertiary)
                        Picker("", selection: $spec.caseTransform) {
                            ForEach(CaseTransform.allCases) { t in
                                Text(t.localizedTitle).tag(t)
                            }
                        }
                        .labelsHidden()
                    }
                }

                HStack(spacing: 10) {
                    labeledField("添加前缀", placeholder: "例如 {date}_ 或 2026_", text: $spec.prefix)
                    labeledField("添加后缀", placeholder: "例如 _v2", text: $spec.suffix)
                }

                HStack(spacing: 10) {
                    labeledField(spec.useRegex ? "正则查找 (支持捕获组)" : "查找文本", placeholder: spec.useRegex ? "例如 (\\d+)_(.*)" : "要替换的文字", text: $spec.findText)
                    labeledField(spec.useRegex ? "正则替换模板 ($1, $2)" : "替换为", placeholder: spec.useRegex ? "$2_$1" : "替换后的文字", text: $spec.replaceText)
                }

                HStack(spacing: 16) {
                    Toggle("启用正则表达式", isOn: $spec.useRegex)
                    Toggle("区分大小写", isOn: $spec.caseSensitive)
                    Toggle("展开日期/元数据变量", isOn: $spec.enableDateTokens)
                }
                .font(.system(size: 12))

                // Sequence Numbering Strip
                HStack(spacing: 10) {
                    Picker("序号", selection: $spec.sequence.placement) {
                        ForEach(SequencePlacement.allCases) { p in
                            Text(p.localizedTitle).tag(p)
                        }
                    }
                    .frame(width: 170)
                    .onChange(of: spec.sequence.placement) { _, newPlacement in
                        if newPlacement == .none {
                            sequenceRangeError = nil
                        }
                    }

                    if spec.sequence.placement != .none {
                        HStack(spacing: 4) {
                            Text("起始")
                            TextField("", value: startBinding, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 48)
                        }
                        HStack(spacing: 4) {
                            Text("步长")
                            TextField("", value: stepBinding, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 44)
                        }
                        HStack(spacing: 4) {
                            Text("位数")
                            Stepper(
                                "\(spec.sequence.padding)",
                                value: $spec.sequence.padding,
                                in: SequenceOptions.paddingRange
                            )
                                .frame(width: 78)
                        }
                        HStack(spacing: 4) {
                            Text("分隔符")
                            TextField("", text: $spec.sequence.separator)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 36)
                        }
                    }
                }
                .font(.system(size: 11.5))

                if let sequenceRangeError, spec.sequence.placement != .none {
                    Text(sequenceRangeError)
                        .font(.system(size: 10.5))
                        .foregroundStyle(FolioColors.gitDeleted)
                }

                // Token Quick Insert Buttons
                HStack(spacing: 6) {
                    Text("插入变量:")
                        .font(.system(size: 11))
                        .foregroundStyle(FolioColors.textTertiary)
                    ForEach(["{date}", "{YYYY}", "{MM}", "{DD}", "{seq}", "{parent}"], id: \.self) { token in
                        Button(token) {
                            spec.prefix += token
                        }
                        .font(FolioTypography.monoPath(10.5))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    Spacer()
                    Picker("日期源", selection: $spec.dateTokenSource) {
                        ForEach(DateTokenSource.allCases) { src in
                            Text(src.localizedTitle).tag(src)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 96)
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(FolioColors.canvasAlt)
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(FolioColors.borderSubtle, lineWidth: 1)
                    )
            )

            // Live Diff Preview Header
            HStack {
                Text("实时变更预览（改前 → 改后）")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(FolioColors.textSecondary)
                Spacer()
                Text("将变更 \(plan.changedCount) 项")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(FolioColors.accent)
                if plan.errorCount > 0 {
                    Text("· \(plan.errorCount) 项冲突或无效")
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(FolioColors.gitDeleted)
                }
            }

            if let regexErr = plan.regexValidationError {
                Text("正则表达式语法错误：\(regexErr)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(FolioColors.gitDeleted)
            }

            if let overflowMessage = plan.sequenceOverflowMessage {
                Text("序号溢出：\(overflowMessage)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(FolioColors.gitDeleted)
            }

            // Live Diff Table
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(spacing: 4) {
                    ForEach(plan.items) { entry in
                        HStack(spacing: 10) {
                            Text(entry.originalName)
                                .font(FolioTypography.monoPath(11.5))
                                .foregroundStyle(FolioColors.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            Image(systemName: "arrow.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(entry.isChanged ? FolioColors.accent : FolioColors.textTertiary)

                            HStack(spacing: 6) {
                                Text(entry.proposedName)
                                    .font(FolioTypography.monoPath(11.5))
                                    .foregroundStyle(
                                        entry.status.isError
                                            ? FolioColors.gitDeleted
                                            : (entry.isChanged ? FolioColors.accent : FolioColors.textTertiary)
                                    )
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                if let msg = entry.status.localizedMessage, entry.status.isError {
                                    Text(msg)
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(Capsule().fill(FolioColors.gitDeleted))
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(entry.status.isError ? FolioColors.gitDeleted.opacity(0.08) : FolioColors.hover.opacity(0.45))
                        )
                    }
                }
                .padding(6)
            }
            .frame(minHeight: 160, maxHeight: 240)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(FolioColors.canvas)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(FolioColors.borderSubtle, lineWidth: 1)
                    )
            )

            if let executionError {
                Text(executionError)
                    .font(.system(size: 12))
                    .foregroundStyle(FolioColors.gitDeleted)
            }

            // Footer Actions
            HStack {
                Button("重置规则") {
                    spec = BatchRenameSpec()
                    sequenceRangeError = nil
                }
                Spacer()
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    applyRename()
                } label: {
                    if isExecuting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("应用重命名（支持 ⌘Z 整批撤销）")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!plan.canExecute || isExecuting)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 680)
        .background(FolioColors.canvas)
        .task(id: spec) {
            plan = BatchRenameEngine.preview(items: items, spec: spec)
            let checked = await BatchRenameEngine.previewCheckingDisk(items: items, spec: spec, router: router)
            if !Task.isCancelled {
                plan = checked
            }
        }
    }

    private func labeledField(_ title: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(FolioColors.textTertiary)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .font(FolioTypography.monoPath(12))
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Sequence Input Validation

    private var startBinding: Binding<Int> {
        Binding(
            get: { spec.sequence.start },
            set: { newValue in
                let clamped = Self.clampSequenceValue(newValue)
                spec.sequence.start = clamped
                sequenceRangeError = clamped == newValue
                    ? nil
                    : "起始值需在 -1,000,000,000 ~ 1,000,000,000 之间，已自动调整为 \(clamped)"
            }
        )
    }

    private var stepBinding: Binding<Int> {
        Binding(
            get: { spec.sequence.step },
            set: { newValue in
                let clamped = Self.clampSequenceValue(newValue)
                spec.sequence.step = clamped
                sequenceRangeError = clamped == newValue
                    ? nil
                    : "步长需在 -1,000,000,000 ~ 1,000,000,000 之间，已自动调整为 \(clamped)"
            }
        )
    }

    private static func clampSequenceValue(_ value: Int) -> Int {
        min(max(value, -sequenceValueLimit), sequenceValueLimit)
    }

    private func applyRename() {
        isExecuting = true
        executionError = nil
        let currentPlan = plan
        Task {
            do {
                let pairs = try await BatchRenameEngine.execute(plan: currentPlan, router: router, undoManager: undoManager)
                await MainActor.run {
                    isExecuting = false
                    onCompleted(pairs)
                    dismiss()
                }
            } catch {
                await MainActor.run {
                    isExecuting = false
                    executionError = error.localizedDescription
                }
            }
        }
    }
}
