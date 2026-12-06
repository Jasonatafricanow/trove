import AppKit
import SwiftUI

// MARK: - 1. Batch Rename Sheet

private struct BatchRenameSavedPreset: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    let modeRaw: String
    let prefix: String
    let suffix: String
    let findText: String
    let replaceText: String
    let useRegex: Bool
    let caseSensitive: Bool
    let enableNumbering: Bool
    let startNumber: Int
    let digits: Int
    let template: String
    let caseTransformRaw: String
    let renameDiskFile: Bool

    init(
        id: String,
        name: String,
        modeRaw: String,
        prefix: String,
        suffix: String,
        findText: String,
        replaceText: String,
        useRegex: Bool,
        caseSensitive: Bool = false,
        enableNumbering: Bool,
        startNumber: Int,
        digits: Int,
        template: String,
        caseTransformRaw: String,
        renameDiskFile: Bool = false
    ) {
        self.id = id
        self.name = name
        self.modeRaw = modeRaw
        self.prefix = prefix
        self.suffix = suffix
        self.findText = findText
        self.replaceText = replaceText
        self.useRegex = useRegex
        self.caseSensitive = caseSensitive
        self.enableNumbering = enableNumbering
        self.startNumber = startNumber
        self.digits = digits
        self.template = template
        self.caseTransformRaw = caseTransformRaw
        self.renameDiskFile = renameDiskFile
    }

    enum CodingKeys: String, CodingKey {
        case id, name, modeRaw, prefix, suffix, findText, replaceText, useRegex
        case caseSensitive, enableNumbering, startNumber, digits, template, caseTransformRaw, renameDiskFile
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        modeRaw = try c.decode(String.self, forKey: .modeRaw)
        prefix = try c.decode(String.self, forKey: .prefix)
        suffix = try c.decode(String.self, forKey: .suffix)
        findText = try c.decode(String.self, forKey: .findText)
        replaceText = try c.decode(String.self, forKey: .replaceText)
        useRegex = try c.decode(Bool.self, forKey: .useRegex)
        caseSensitive = (try? c.decodeIfPresent(Bool.self, forKey: .caseSensitive)) ?? false
        enableNumbering = try c.decode(Bool.self, forKey: .enableNumbering)
        startNumber = try c.decode(Int.self, forKey: .startNumber)
        digits = try c.decode(Int.self, forKey: .digits)
        template = try c.decode(String.self, forKey: .template)
        caseTransformRaw = try c.decode(String.self, forKey: .caseTransformRaw)
        renameDiskFile = (try? c.decodeIfPresent(Bool.self, forKey: .renameDiskFile)) ?? false
    }
}

struct BatchRenameSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var libraryOps: LibraryOperationsController
    @Environment(\.dismiss) private var dismiss

    init(appState: AppState) {
        self.appState = appState
        self._libraryOps = ObservedObject(wrappedValue: appState.libraryOps)
    }

    @ViewState private var mode: BatchRenameMode = .affixAndReplace
    @ViewState private var prefix: String = ""
    @ViewState private var suffix: String = ""
    @ViewState private var findText: String = ""
    @ViewState private var replaceText: String = ""
    @ViewState private var useRegex: Bool = false
    @ViewState private var caseSensitive: Bool = false
    @ViewState private var enableNumbering: Bool = false
    @ViewState private var startNumber: Int = 1
    @ViewState private var digits: Int = 3
    @ViewState private var template: String = "{name}_{n}"
    @ViewState private var caseTransform: BatchRenameCaseTransform = .none
    @ViewState private var renameDiskFile: Bool = false

    @ViewState private var savedPresets: [BatchRenameSavedPreset] = BatchRenameSheet.loadSavedPresets()
    @ViewState private var showSavePresetSheet: Bool = false
    @ViewState private var presetNameDraft: String = ""

    @ViewState private var previewRows: [BatchRenamePreviewRow] = []
    @ViewState private var isPreviewing: Bool = false
    @ViewState private var errorMessage: String? = nil

    private var isExecuting: Bool { libraryOps.isRunningBatchRename }

    private static let presetsKey = "trove.v08.batchRenamePresets"

    private static func loadSavedPresets() -> [BatchRenameSavedPreset] {
        guard let data = UserDefaults.standard.data(forKey: presetsKey),
              let list = try? JSONDecoder().decode([BatchRenameSavedPreset].self, from: data)
        else { return [] }
        return list
    }

    private func persistPresets(_ list: [BatchRenameSavedPreset]) {
        savedPresets = list
        if appState.shouldPersistUserPreferences,
           let data = try? JSONEncoder().encode(list)
        {
            UserDefaults.standard.set(data, forKey: Self.presetsKey)
        }
    }

    private var targetIds: [String] {
        appState.selectedItemIds()
    }

    private var currentRequest: BatchRenameRequest {
        let isTemplateMode = (mode == .sequenceTemplate)
        return BatchRenameRequest(
            mode: mode,
            prefix: isTemplateMode ? "" : prefix,
            suffix: isTemplateMode ? "" : suffix,
            findText: isTemplateMode ? "" : findText,
            replaceText: isTemplateMode ? "" : replaceText,
            useRegex: isTemplateMode ? false : useRegex,
            caseSensitive: isTemplateMode ? false : caseSensitive,
            enableNumbering: isTemplateMode ? true : enableNumbering,
            startNumber: startNumber,
            digits: digits,
            template: template,
            renameDiskFile: appState.isInPlaceLibrary ? renameDiskFile : false,
            caseTransform: caseTransform
        )
    }

    private static let previewRowCap: Int = 200

    private var previewTaskKey: String {
        var hasher = Hasher()
        hasher.combine(targetIds.count)
        for iid in targetIds {
            hasher.combine(iid)
        }
        let idsHash = hasher.finalize()
        return "\(targetIds.count)|\(idsHash)|\(mode.rawValue)|\(prefix)|\(suffix)|\(findText)|\(replaceText)|\(useRegex)|\(caseSensitive)|\(enableNumbering)|\(startNumber)|\(digits)|\(template)|\(caseTransform.rawValue)|\(renameDiskFile)"
    }

    private var changedCount: Int {
        previewRows.filter { $0.changed && $0.isValid }.count
    }

    private var conflictCount: Int {
        previewRows.filter { !$0.isValid }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if targetIds.isEmpty {
                TroveEmptyStateView(
                    TroveL10n.t("rename.s2.empty.title", fallback: "未选中需要重命名的素材"),
                    systemImage: "character.cursor.ibeam",
                    description: Text(TroveL10n.t("rename.s2.empty.desc", fallback: "请先在画布中选中一个或多个素材后再使用批量重命名。"))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    if !appState.isWritable {
                        AIWarningBanner(appState.readOnlyReasonMessage)
                            .padding(.horizontal, 20)
                            .padding(.top, 10)
                    }

                    if let err = errorMessage {
                        AIWarningBanner(err)
                            .padding(.horizontal, 20)
                            .padding(.top, 10)
                    }

                    HSplitView {
                        controlsPane
                            .frame(minWidth: 310, idealWidth: 340, maxWidth: 380)
                        previewPane
                            .frame(minWidth: 380)
                    }
                }
            }

            Divider()
            footerBar
        }
        .frame(width: 840, height: 610)
        .sheet(isPresented: $showSavePresetSheet) {
            TextInputSheet(
                title: TroveL10n.t("rename.s2.save_preset.title", fallback: "保存重命名预设"),
                placeholder: TroveL10n.t("rename.s2.save_preset.placeholder", fallback: "预设名称（如：日期_机型_序号）"),
                confirmTitle: TroveL10n.t("rename.s2.common.save", fallback: "保存"),
                width: 320,
                allowEmpty: false,
                text: $presetNameDraft,
                onCancel: { showSavePresetSheet = false },
                onConfirm: {
                    let clean = presetNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !clean.isEmpty else { return }
                    let p = BatchRenameSavedPreset(
                        id: "br_\(UUID().uuidString.prefix(8))",
                        name: clean,
                        modeRaw: mode.rawValue,
                        prefix: prefix,
                        suffix: suffix,
                        findText: findText,
                        replaceText: replaceText,
                        useRegex: useRegex,
                        caseSensitive: caseSensitive,
                        enableNumbering: enableNumbering,
                        startNumber: startNumber,
                        digits: digits,
                        template: template,
                        caseTransformRaw: caseTransform.rawValue,
                        renameDiskFile: renameDiskFile
                    )
                    persistPresets(savedPresets + [p])
                    showSavePresetSheet = false
                }
            )
        }
        .task(id: previewTaskKey) {
            guard !targetIds.isEmpty else {
                previewRows = []
                return
            }
            try? await Task.sleep(nanoseconds: 90_000_000)
            guard !Task.isCancelled else { return }
            isPreviewing = true
            let rows = await appState.previewBatchRename(
                ids: targetIds,
                request: currentRequest,
                maxPreviewCount: Self.previewRowCap
            )
            guard !Task.isCancelled else { return }
            previewRows = rows
            isPreviewing = false
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "pencil.and.list.clipboard")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .symbolRenderingMode(.hierarchical)

            VStack(alignment: .leading, spacing: 2) {
                Text(TroveL10n.t("rename.s2.header.title", fallback: "批量重命名"))
                    .font(.headline)
                Text(TroveL10n.f(
                    "rename.s2.header.subtitle",
                    fallback: "已选中 %@ 项素材 · 支持前后缀、正则替换与序号模板，应用后支持 ⌘Z 撤销",
                    TroveFormat.count(targetIds.count)
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(TroveL10n.t("rename.s2.common.cancel", fallback: "取消")) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var controlsPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Picker(TroveL10n.t("rename.s2.mode.picker", fallback: "命名模式"), selection: $mode) {
                    ForEach(BatchRenameMode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)

                if mode == .affixAndReplace {
                    AISurfaceCard {
                        VStack(alignment: .leading, spacing: 10) {
                            AISectionHeader(TroveL10n.t("rename.s2.affix.header", fallback: "前缀与后缀"))
                            HStack(spacing: 8) {
                                Text(TroveL10n.t("rename.s2.affix.prefix", fallback: "前缀"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 34, alignment: .leading)
                                TextField(TroveL10n.t("rename.s2.affix.prefix_placeholder", fallback: "例如：2026_"), text: $prefix)
                                    .textFieldStyle(.roundedBorder)
                                    .controlSize(.small)
                            }
                            HStack(spacing: 8) {
                                Text(TroveL10n.t("rename.s2.affix.suffix", fallback: "后缀"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 34, alignment: .leading)
                                TextField(TroveL10n.t("rename.s2.affix.suffix_placeholder", fallback: "例如：_final"), text: $suffix)
                                    .textFieldStyle(.roundedBorder)
                                    .controlSize(.small)
                            }
                        }
                    }

                    AISurfaceCard {
                        VStack(alignment: .leading, spacing: 10) {
                            AISectionHeader(TroveL10n.t("rename.s2.replace.header", fallback: "查找与替换"))
                            HStack(spacing: 8) {
                                Text(TroveL10n.t("rename.s2.replace.find", fallback: "查找"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 34, alignment: .leading)
                                TextField(
                                    useRegex
                                        ? TroveL10n.t("rename.s2.replace.find_regex_placeholder", fallback: "正则表达式（如 ^IMG_(\\d+)）")
                                        : TroveL10n.t("rename.s2.replace.find_placeholder", fallback: "要替换的文本"),
                                    text: $findText
                                )
                                    .textFieldStyle(.roundedBorder)
                                    .controlSize(.small)
                            }
                            HStack(spacing: 8) {
                                Text(TroveL10n.t("rename.s2.replace.replace", fallback: "替换"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 34, alignment: .leading)
                                TextField(
                                    useRegex
                                        ? TroveL10n.t("rename.s2.replace.replace_regex_placeholder", fallback: "替换模板（支持 $1）")
                                        : TroveL10n.t("rename.s2.replace.replace_placeholder", fallback: "替换为（留空即删除）"),
                                    text: $replaceText
                                )
                                    .textFieldStyle(.roundedBorder)
                                    .controlSize(.small)
                            }
                            HStack(spacing: 14) {
                                Toggle(TroveL10n.t("rename.s2.replace.regex", fallback: "正则表达式"), isOn: $useRegex)
                                    .toggleStyle(.checkbox)
                                    .font(.caption)
                                Toggle(TroveL10n.t("rename.s2.replace.case_sensitive", fallback: "区分大小写"), isOn: $caseSensitive)
                                    .toggleStyle(.checkbox)
                                    .font(.caption)
                            }
                        }
                    }
                }

                AISurfaceCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(mode == .sequenceTemplate
                                ? TroveL10n.t("rename.s2.seq.template_header", fallback: "序号模板编号")
                                : TroveL10n.t("rename.s2.seq.header", fallback: "序号编号"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if mode == .affixAndReplace {
                                Toggle(TroveL10n.t("rename.s2.seq.enable", fallback: "启用编号"), isOn: $enableNumbering)
                                    .toggleStyle(.switch)
                                    .controlSize(.mini)
                                    .labelsHidden()
                            } else {
                                AIStatusBadge(TroveL10n.t("rename.s2.seq.template_only_badge", fallback: "纯模板模式"), style: .accent)
                            }
                        }

                        if mode == .sequenceTemplate {
                            Text(TroveL10n.t("rename.s2.seq.template_desc", fallback: "直接按下方模板生成新名称（{name} 为原文件名，{n} 为递增序号）；如需保留前后缀或正则替换，请切回「前后缀与查找替换」。"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        if mode == .sequenceTemplate || enableNumbering {
                            HStack(spacing: 12) {
                                HStack(spacing: 6) {
                                    Text(TroveL10n.t("rename.s2.seq.start_number", fallback: "起始号"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    TextField("1", value: $startNumber, format: .number)
                                        .textFieldStyle(.roundedBorder)
                                        .controlSize(.small)
                                        .frame(width: 58)
                                }
                                Stepper(TroveL10n.f("rename.s2.seq.digits", fallback: "位数：%lld", digits), value: $digits, in: 1...6)
                                    .font(.caption)
                            }

                            VStack(alignment: .leading, spacing: 5) {
                                Text(TroveL10n.t("rename.s2.seq.template_hint", fallback: "命名模板（支持 {name} {n} {date} {camera} {w}x{h} {folder} {ext}）"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                TextField("{name}_{n}", text: $template)
                                    .textFieldStyle(.roundedBorder)
                                    .controlSize(.small)
                                FlowLayout(spacing: 5, lineSpacing: 5) {
                                    templatePresetChip("{name}_{n}")
                                    templatePresetChip("{date}_{name}_{n}")
                                    templatePresetChip("{camera}_{date}_{n}")
                                    templatePresetChip("{folder}_{w}x{h}_{n}")
                                }
                                HStack(spacing: 4) {
                                    Text(TroveL10n.t("rename.s2.seq.insert_token", fallback: "插入令牌:"))
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                    ForEach(["{name}", "{n}", "{date}", "{camera}", "{w}x{h}", "{folder}", "{ext}"], id: \.self) { tok in
                                        Button(tok) {
                                            template = template.isEmpty ? tok : "\(template)_\(tok)"
                                        }
                                        .buttonStyle(.borderless)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                        }
                    }
                }

                AISurfaceCard {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            AISectionHeader(TroveL10n.t("rename.s2.case.header", fallback: "大小写转换与预设"))
                            Spacer()
                            Button(TroveL10n.t("rename.s2.case.save_preset", fallback: "存为预设…")) {
                                presetNameDraft = ""
                                showSavePresetSheet = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        Picker(TroveL10n.t("rename.s2.case.picker", fallback: "大小写"), selection: $caseTransform) {
                            ForEach(BatchRenameCaseTransform.allCases) { opt in
                                Text(opt.label).tag(opt)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .accessibilityLabel(TroveL10n.t("rename.s2.case.a11y", fallback: "批量重命名大小写转换"))

                        if !savedPresets.isEmpty {
                            FlowLayout(spacing: 5, lineSpacing: 5) {
                                ForEach(savedPresets) { preset in
                                    HStack(spacing: 3) {
                                        Button(preset.name) {
                                            mode = BatchRenameMode(rawValue: preset.modeRaw) ?? .affixAndReplace
                                            prefix = preset.prefix
                                            suffix = preset.suffix
                                            findText = preset.findText
                                            replaceText = preset.replaceText
                                            useRegex = preset.useRegex
                                            caseSensitive = preset.caseSensitive
                                            enableNumbering = preset.enableNumbering
                                            startNumber = preset.startNumber
                                            digits = preset.digits
                                            template = preset.template
                                            caseTransform = BatchRenameCaseTransform(rawValue: preset.caseTransformRaw) ?? .none
                                            renameDiskFile = preset.renameDiskFile
                                        }
                                        .buttonStyle(.plain)
                                        .font(.caption2)
                                        Button {
                                            persistPresets(savedPresets.filter { $0.id != preset.id })
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 8))
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(TroveL10n.f("rename.s2.preset.delete_a11y", fallback: "删除预设 %@", preset.name))
                                        .help(TroveL10n.f("rename.s2.preset.delete_a11y", fallback: "删除预设 %@", preset.name))
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                }
                            }
                        }
                    }
                }

                if appState.isInPlaceLibrary {
                    AISurfaceCard {
                        VStack(alignment: .leading, spacing: 6) {
                            Toggle(TroveL10n.t("rename.s2.inplace.rename_disk", fallback: "同时重命名磁盘原文件"), isOn: $renameDiskFile)
                                .toggleStyle(.checkbox)
                                .font(.callout)
                            Text(TroveL10n.t("rename.s2.inplace.rename_disk_desc", fallback: "原位模式默认仅修改 Trove 显示标题（不动磁盘文件名）；勾选后将原子重命名物理文件并校验冲突。"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(16)
        }
    }

    private func templatePresetChip(_ tpl: String) -> some View {
        Button(tpl) {
            template = tpl
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
    }

    private var previewPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(TroveL10n.t("rename.s2.preview.header", fallback: "实时命名对照表"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if isPreviewing {
                    ProgressView()
                        .controlSize(.mini)
                }
                Spacer()
                AIStatusBadge(
                    TroveL10n.f("rename.s2.preview.will_change", fallback: "将更改 %lld 项", changedCount),
                    style: changedCount > 0 ? .active : .neutral
                )
                if conflictCount > 0 {
                    AIStatusBadge(
                        TroveL10n.f("rename.s2.preview.conflicts", fallback: "冲突 %lld 项", conflictCount),
                        style: .warning
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.primary.opacity(0.025))

            Divider()

            if targetIds.count > Self.previewRowCap {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(TroveL10n.f(
                        "rename.s2.preview.cap_notice",
                        fallback: "已选中 %@ 项，实时对照表仅预览前 %lld 项；执行时将完整应用于全部选中项。",
                        TroveFormat.count(targetIds.count),
                        Self.previewRowCap
                    ))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.06))
                Divider()
            }

            ScrollView {
                LazyVStack(spacing: 5) {
                    ForEach(previewRows) { row in
                        HStack(spacing: 8) {
                            Text(row.oldName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            Image(systemName: "arrow.right")
                                .font(.caption2)
                                .foregroundStyle(row.changed ? Color.accentColor : Color.secondary.opacity(0.4))

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    Text(row.newName.isEmpty
                                        ? TroveL10n.t("rename.s2.preview.empty_name", fallback: "（空）")
                                        : row.newName)
                                        .font(.caption.weight(row.changed ? .semibold : .regular))
                                        .foregroundStyle(!row.isValid ? Color.red : (row.changed ? Color.primary : Color.secondary))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if !row.ext.isEmpty {
                                        Text(".\(row.ext)")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                if let conflict = row.conflict {
                                    Text(conflict)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            !row.isValid
                                ? Color.red.opacity(0.08)
                                : (row.changed ? Color.accentColor.opacity(0.06) : Color.primary.opacity(0.02)),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                    }
                }
                .padding(12)
            }
        }
    }

    private var footerBar: some View {
        HStack {
            if conflictCount > 0 {
                Label(
                    TroveL10n.f("rename.s2.footer.conflict_warning", fallback: "存在 %lld 项命名冲突或非法名称，请先调整规则", conflictCount),
                    systemImage: "exclamationmark.triangle.fill"
                )
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                Text(TroveL10n.f("rename.s2.footer.summary", fallback: "共 %lld 项，其中 %lld 项将被重命名", previewRows.count, changedCount))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(TroveL10n.f("rename.s2.footer.apply", fallback: "应用重命名 (%lld)", changedCount)) {
                applyRename()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!appState.isWritable || isExecuting || isPreviewing || changedCount == 0 || conflictCount > 0)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func applyRename() {
        let ids = targetIds
        guard !ids.isEmpty, !isExecuting else { return }
        errorMessage = nil
        let req = currentRequest
        libraryOps.runBatchRename(ids: ids, request: req, appState: appState) { ok in
            if ok {
                dismiss()
            } else {
                errorMessage = TroveL10n.t("rename.s2.error.incomplete", fallback: "批量重命名未完成，请检查校验提示或资源库写入权限。")
            }
        }
    }
}

// MARK: - 2. Smart Folder Editor Sheet

struct SmartFolderEditorSheet: View {
    @ObservedObject var appState: AppState
    let editingId: String?
    @Environment(\.dismiss) private var dismiss

    @ViewState private var nameDraft: String = ""
    @ViewState private var iconDraft: String = ""
    @ViewState private var iconColorDraft: String = "blue"
    @ViewState private var groups: [SmartFolderConditionGroup] = [
        SmartFolderConditionGroup(match: "AND", rules: [SmartFolderConditionRule.defaultRule(for: "rating")])
    ]
    @ViewState private var rawSetTexts: [UUID: String] = [:]
    @ViewState private var isSaving: Bool = false
    @ViewState private var showDeleteConfirm: Bool = false
    @ViewState private var errorMessage: String? = nil
    @ViewState private var liveMatchCount: Int? = nil

    private var livePreviewSignature: String {
        let arr = groups.filter { !$0.rules.isEmpty }.map { $0.toJSONObject() }
        guard let data = try? JSONSerialization.data(withJSONObject: arr, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8)
        else { return "" }
        return str
    }

    private static let colorOptions: [(id: String, color: Color)] = [
        ("blue", .blue),
        ("purple", .purple),
        ("pink", .pink),
        ("red", .red),
        ("orange", .orange),
        ("yellow", .yellow),
        ("green", .green),
        ("teal", .teal),
    ]

    private static var typeOptions: [(value: String, label: String)] {
        [
            ("image", TroveL10n.t("rename.s2.sf.type.image", fallback: "图片（全部）")),
            ("video", TroveL10n.t("rename.s2.sf.type.video", fallback: "视频（全部）")),
            ("audio", TroveL10n.t("rename.s2.sf.type.audio", fallback: "音频（全部）")),
            ("raw", TroveL10n.t("rename.s2.sf.type.raw", fallback: "RAW 原始格式")),
            ("office", TroveL10n.t("rename.s2.sf.type.office", fallback: "办公/PDF 文档")),
            ("font", TroveL10n.t("rename.s2.sf.type.font", fallback: "字体")),
            ("png", "PNG"),
            ("jpg", "JPG"),
            ("jpeg", "JPEG"),
            ("webp", "WebP"),
            ("gif", "GIF"),
            ("svg", "SVG"),
            ("psd", "PSD"),
            ("pdf", "PDF"),
            ("tif", "TIFF"),
            ("avif", "AVIF"),
        ]
    }

    private var isEditing: Bool {
        editingId != nil
    }

    private var canSave: Bool {
        !nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && groups.contains(where: { !$0.rules.isEmpty })
            && appState.isWritable
            && !isSaving
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !appState.isWritable {
                        AIWarningBanner(appState.readOnlyReasonMessage)
                    }

                    if let err = errorMessage {
                        AIWarningBanner(err)
                    }

                    basicInfoCard

                    ForEach(Array(groups.enumerated()), id: \.element.id) { gIdx, group in
                        conditionGroupCard(groupId: group.id, displayIndex: gIdx)
                    }

                    HStack {
                        Button {
                            groups.append(
                                SmartFolderConditionGroup(
                                    match: "AND",
                                    rules: [SmartFolderConditionRule.defaultRule(for: "tags")]
                                )
                            )
                        } label: {
                            Label(
                                TroveL10n.t("rename.s2.sf.add_group", fallback: "添加条件组（组间 AND 叠加）"),
                                systemImage: "plus.rectangle.on.rectangle"
                            )
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!appState.isWritable)

                        Spacer()
                    }
                }
                .padding(20)
            }

            Divider()
            footerBar
        }
        .frame(width: 740, height: 600)
        .onAppear {
            loadExistingIfNeeded()
        }
        .task(id: livePreviewSignature) {
            let json = livePreviewSignature
            guard !json.isEmpty, let lib = appState.libHandle else {
                liveMatchCount = nil
                return
            }
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let total = await Task.detached(priority: .userInitiated) {
                lib.queryMatchCount(conditionsJSON: json)
            }.value
            guard !Task.isCancelled else { return }
            liveMatchCount = total
        }
        .alert(TroveL10n.t("rename.s2.sf.delete_alert.title", fallback: "确认删除智能文件夹？"), isPresented: $showDeleteConfirm) {
            Button(TroveL10n.t("rename.s2.common.delete", fallback: "删除"), role: .destructive) {
                performDelete()
            }
            Button(TroveL10n.t("rename.s2.common.cancel", fallback: "取消"), role: .cancel) {}
        } message: {
            Text(TroveL10n.f(
                "rename.s2.sf.delete_alert.message",
                fallback: "仅删除智能文件夹「%@」本身，不会删除任何素材文件（可用 ⌘Z 撤销）。",
                nameDraft
            ))
        }
    }

    private func loadExistingIfNeeded() {
        guard let editingId,
              let existing = appState.smartFolders.first(where: { $0.id == editingId })
        else { return }
        nameDraft = existing.name
        iconDraft = existing.icon ?? ""
        iconColorDraft = existing.iconColor ?? "blue"
        let parsed = existing.conditionGroups
        if !parsed.isEmpty {
            groups = parsed
            var texts: [UUID: String] = [:]
            for g in parsed {
                for r in g.rules where SmartFolderConditionRule.isSetProperty(r.property) {
                    let initial = r.listValues.isEmpty ? r.stringValue : r.listValues.joined(separator: ", ")
                    texts[r.id] = initial
                }
            }
            rawSetTexts = texts
        }
    }

    // MARK: - ID-Based Safe Group & Rule Accessors

    private func group(for id: UUID) -> SmartFolderConditionGroup? {
        groups.first(where: { $0.id == id })
    }

    private func mutateGroup(_ id: UUID, _ body: (inout SmartFolderConditionGroup) -> Void) {
        guard let gi = groups.firstIndex(where: { $0.id == id }) else { return }
        body(&groups[gi])
    }

    private func rule(groupId: UUID, ruleId: UUID) -> SmartFolderConditionRule? {
        groups.first(where: { $0.id == groupId })?.rules.first(where: { $0.id == ruleId })
    }

    private func mutateRule(groupId: UUID, ruleId: UUID, _ body: (inout SmartFolderConditionRule) -> Void) {
        guard let gi = groups.firstIndex(where: { $0.id == groupId }),
              let ri = groups[gi].rules.firstIndex(where: { $0.id == ruleId })
        else { return }
        body(&groups[gi].rules[ri])
    }

    private static func defaultRuleForEditor(property prop: String) -> SmartFolderConditionRule {
        let p = SmartFolderConditionRule.canonicalProperty(prop)
        switch p {
        case "domain":
            return SmartFolderConditionRule(property: "domain", method: "equal", stringValue: AssetDomain.visual2d.wireKey)
        case "representation":
            return SmartFolderConditionRule(property: "representation", method: "equal", stringValue: AssetRepresentation.atomic.wireKey)
        case "compoundKind":
            return SmartFolderConditionRule(property: "compoundKind", method: "equal", stringValue: CompoundKind.rawJpgPair.wireKey)
        case "traits":
            return SmartFolderConditionRule(property: "traits", method: "union", listValues: [])
        case "memberCount":
            return SmartFolderConditionRule(property: "memberCount", method: ">=", numberValue: 2)
        default:
            return SmartFolderConditionRule.defaultRule(for: p)
        }
    }

    private static func dateFromStoredTimestamp(_ raw: Double, fallback: Date = Date()) -> Date {
        guard raw >= 100_000_000_000 else {
            return fallback
        }
        return Date(timeIntervalSince1970: raw / 1000.0)
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(TroveFormat.colorFromName(iconColorDraft) ?? Color.accentColor)
                .symbolRenderingMode(.hierarchical)

            VStack(alignment: .leading, spacing: 2) {
                Text(isEditing
                    ? TroveL10n.t("rename.s2.sf.header.edit", fallback: "编辑智能文件夹")
                    : TroveL10n.t("rename.s2.sf.header.new", fallback: "新建智能文件夹"))
                    .font(.headline)
                Text(TroveL10n.t("rename.s2.sf.header.subtitle", fallback: "支持按标签、扩展名、评分、文件夹、注释、来源 URL 与相机 EXIF 参数动态筛选素材。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(TroveL10n.t("rename.s2.common.cancel", fallback: "取消")) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var basicInfoCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Text(TroveL10n.t("rename.s2.sf.field.name", fallback: "名称"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .leading)
                    TextField(TroveL10n.t("rename.s2.sf.field.name_placeholder", fallback: "例如：5 星人像 RAW、近 30 天高感夜景…"), text: $nameDraft)
                        .textFieldStyle(.roundedBorder)
                        .disabled(!appState.isWritable)
                }

                HStack(spacing: 10) {
                    Text(TroveL10n.t("rename.s2.sf.field.icon_color", fallback: "图标色"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .leading)
                    HStack(spacing: 8) {
                        ForEach(Self.colorOptions, id: \.id) { opt in
                            let isSel = iconColorDraft.lowercased() == opt.id
                            Button {
                                iconColorDraft = opt.id
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(opt.color)
                                        .frame(width: 18, height: 18)
                                    if isSel {
                                        Circle()
                                            .strokeBorder(Color.primary, lineWidth: 1.8)
                                            .frame(width: 23, height: 23)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(!appState.isWritable)
                        }
                    }
                    Spacer()
                }
            }
        }
    }

    @ViewBuilder
    private func conditionGroupCard(groupId: UUID, displayIndex: Int) -> some View {
        if let grp = group(for: groupId) {
            AISurfaceCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text(groups.count > 1
                            ? TroveL10n.f("rename.s2.sf.group.numbered", fallback: "条件组 #%lld", displayIndex + 1)
                            : TroveL10n.t("rename.s2.sf.group.single", fallback: "匹配条件"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        Picker(
                            TroveL10n.t("rename.s2.sf.group.logic_picker", fallback: "匹配逻辑"),
                            selection: Binding(
                                get: { group(for: groupId)?.match ?? "AND" },
                                set: { next in mutateGroup(groupId) { $0.match = next } }
                            )
                        ) {
                            Text(TroveL10n.t("rename.s2.sf.group.match_all", fallback: "满足全部条件 (AND)")).tag("AND")
                            Text(TroveL10n.t("rename.s2.sf.group.match_any", fallback: "满足任一条件 (OR)")).tag("OR")
                        }
                        .labelsHidden()
                        .frame(width: 175)
                        .disabled(!appState.isWritable)

                        Toggle(
                            TroveL10n.t("rename.s2.sf.group.negate", fallback: "取反 (排除)"),
                            isOn: Binding(
                                get: { group(for: groupId)?.negated ?? false },
                                set: { next in mutateGroup(groupId) { $0.negated = next } }
                            )
                        )
                        .toggleStyle(.checkbox)
                        .font(.caption)
                        .disabled(!appState.isWritable)

                        Spacer()

                        if groups.count > 1 {
                            Button(role: .destructive) {
                                let removedRuleIds = group(for: groupId)?.rules.map(\.id) ?? []
                                groups.removeAll { $0.id == groupId }
                                for rid in removedRuleIds {
                                    rawSetTexts.removeValue(forKey: rid)
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .disabled(!appState.isWritable)
                            .help(TroveL10n.t("rename.s2.sf.group.delete_tip", fallback: "删除此条件组"))
                        }
                    }

                    AISurfaceDivider(inset: 0)

                    VStack(spacing: 8) {
                        ForEach(grp.rules) { r in
                            conditionRuleRow(groupId: groupId, ruleId: r.id)
                        }
                    }

                    HStack {
                        Button {
                            mutateGroup(groupId) {
                                $0.rules.append(Self.defaultRuleForEditor(property: "tags"))
                            }
                        } label: {
                            Label(TroveL10n.t("rename.s2.sf.group.add_row", fallback: "添加条件行"), systemImage: "plus")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!appState.isWritable)
                        Spacer()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func conditionRuleRow(groupId: UUID, ruleId: UUID) -> some View {
        if let currentRule = rule(groupId: groupId, ruleId: ruleId) {
            let prop = SmartFolderConditionRule.canonicalProperty(currentRule.property)
            let methods = SmartFolderConditionRule.methods(for: prop)
            let isCustomProp = !SmartFolderConditionRule.supportedProperties.contains(prop)
            let ruleCount = group(for: groupId)?.rules.count ?? 0

            HStack(spacing: 8) {
                Picker(
                    TroveL10n.t("rename.s2.sf.rule.property", fallback: "属性"),
                    selection: Binding(
                        get: {
                            SmartFolderConditionRule.canonicalProperty(rule(groupId: groupId, ruleId: ruleId)?.property ?? prop)
                        },
                        set: { nextProp in
                            var replacement = Self.defaultRuleForEditor(property: nextProp)
                            replacement.id = ruleId
                            rawSetTexts.removeValue(forKey: ruleId)
                            mutateRule(groupId: groupId, ruleId: ruleId) { $0 = replacement }
                        }
                    )
                ) {
                    if isCustomProp {
                        Text(SmartFolderConditionRule.propertyLabel(prop)).tag(prop)
                        Divider()
                    }
                    ForEach(SmartFolderConditionRule.propertyGroups, id: \.title) { grp in
                        Section(grp.title) {
                            ForEach(grp.properties, id: \.self) { p in
                                Text(SmartFolderConditionRule.propertyLabel(p)).tag(p)
                            }
                        }
                    }
                }
                .labelsHidden()
                .frame(width: 142)
                .disabled(!appState.isWritable)

                Picker(
                    TroveL10n.t("rename.s2.sf.rule.operator", fallback: "运算"),
                    selection: Binding(
                        get: {
                            let curMethod = rule(groupId: groupId, ruleId: ruleId)?.method ?? currentRule.method
                            return methods.contains(curMethod) ? curMethod : (methods.first ?? "contain")
                        },
                        set: { nextMethod in
                            mutateRule(groupId: groupId, ruleId: ruleId) { r in
                                let oldMethod = r.method
                                r.method = nextMethod
                                if SmartFolderConditionRule.isDateProperty(prop) {
                                    let nowMs = Date().timeIntervalSince1970 * 1000.0
                                    let thirtyDaysAgoMs = Date().addingTimeInterval(-30.0 * 86400.0).timeIntervalSince1970 * 1000.0
                                    if nextMethod == "within" {
                                        if oldMethod != "within" || r.numberValue > 36500 || r.numberValue <= 0 {
                                            r.numberValue = 30
                                        }
                                        r.numberValueMax = 0
                                    } else if nextMethod == "between" {
                                        if oldMethod == "within" || r.numberValue < 100_000_000_000 {
                                            r.numberValue = thirtyDaysAgoMs
                                        }
                                        if r.numberValueMax < 100_000_000_000 || r.numberValueMax < r.numberValue {
                                            r.numberValueMax = max(r.numberValue, nowMs)
                                        }
                                    } else {
                                        if oldMethod == "within" || r.numberValue < 100_000_000_000 {
                                            r.numberValue = nowMs
                                        }
                                        r.numberValueMax = 0
                                    }
                                } else if SmartFolderConditionRule.isNumericProperty(prop),
                                          nextMethod == "between",
                                          r.numberValueMax < r.numberValue
                                {
                                    r.numberValueMax = r.numberValue
                                }
                            }
                        }
                    )
                ) {
                    ForEach(methods, id: \.self) { m in
                        Text(SmartFolderConditionRule.methodLabel(m)).tag(m)
                    }
                }
                .labelsHidden()
                .frame(width: 112)
                .disabled(!appState.isWritable)

                ruleValueEditor(groupId: groupId, ruleId: ruleId, prop: prop, method: currentRule.method)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    mutateGroup(groupId) { grp in
                        if grp.rules.count > 1 {
                            grp.rules.removeAll { $0.id == ruleId }
                        }
                    }
                    rawSetTexts.removeValue(forKey: ruleId)
                } label: {
                    Image(systemName: "minus.circle")
                        .font(.callout)
                        .foregroundStyle(ruleCount > 1 ? Color.secondary : Color.secondary.opacity(0.3))
                }
                .buttonStyle(.plain)
                .disabled(!appState.isWritable || ruleCount <= 1)
                .accessibilityLabel(TroveL10n.t("rename.s2.sf.rule.remove", fallback: "移除此条件"))
                .help(TroveL10n.t("rename.s2.sf.rule.remove", fallback: "移除此条件"))
            }
        }
    }

    @ViewBuilder
    private func ruleValueEditor(groupId: UUID, ruleId: UUID, prop: String, method: String) -> some View {
        if SmartFolderConditionRule.isNoValueMethod(method) {
            Text(TroveL10n.t("rename.s2.sf.val.no_value", fallback: "无需填写值"))
                .font(.caption)
                .foregroundStyle(.tertiary)
        } else if prop == "rating" {
            Picker(
                TroveL10n.t("rename.s2.sf.val.rating", fallback: "评分"),
                selection: Binding(
                    get: {
                        let s = rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? "5"
                        return ["none", "1", "2", "3", "4", "5"].contains(s) ? s : "5"
                    },
                    set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                )
            ) {
                Text(TroveL10n.t("rename.s2.sf.val.unrated", fallback: "未评分")).tag("none")
                Text("★1").tag("1")
                Text("★★2").tag("2")
                Text("★★★3").tag("3")
                Text("★★★★4").tag("4")
                Text("★★★★★5").tag("5")
            }
            .labelsHidden()
            .frame(width: 130)
            .disabled(!appState.isWritable)
        } else if prop == "domain" {
            let domainOptions: [AssetDomain] = AssetDomain.userFacingDomains + [.unknown]
            Picker(
                TroveL10n.t("rename.s2.sf.val.domain", fallback: "资产域"),
                selection: Binding(
                    get: {
                        let raw = rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? ""
                        return AssetDomain(wireKey: raw)?.wireKey ?? AssetDomain.visual2d.wireKey
                    },
                    set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                )
            ) {
                ForEach(domainOptions) { dom in
                    Text(dom.displayName).tag(dom.wireKey)
                }
            }
            .labelsHidden()
            .frame(width: 165)
            .disabled(!appState.isWritable)
        } else if prop == "representation" {
            Picker(
                TroveL10n.t("rename.s2.sf.val.representation", fallback: "载体形态"),
                selection: Binding(
                    get: {
                        let raw = rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? ""
                        return AssetRepresentation(wireKey: raw)?.wireKey ?? AssetRepresentation.atomic.wireKey
                    },
                    set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                )
            ) {
                ForEach(AssetRepresentation.allCases) { rep in
                    Text(rep.displayName).tag(rep.wireKey)
                }
            }
            .labelsHidden()
            .frame(width: 155)
            .disabled(!appState.isWritable)
        } else if prop == "compoundKind" {
            Picker(
                TroveL10n.t("rename.s2.sf.val.compound_kind", fallback: "复合资产类型"),
                selection: Binding(
                    get: {
                        let raw = rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? ""
                        if let parsed = CompoundKind(wireKey: raw) {
                            return parsed.wireKey
                        }
                        return CompoundKind.rawJpgPair.wireKey
                    },
                    set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                )
            ) {
                ForEach(CompoundKind.allCases) { ck in
                    Text(ck == .none
                        ? TroveL10n.t("rename.s2.sf.val.compound_none", fallback: "无（非复合资产）")
                        : ck.displayName).tag(ck.wireKey)
                }
            }
            .labelsHidden()
            .frame(width: 175)
            .disabled(!appState.isWritable)
        } else if prop == "shape" {
            Picker(
                TroveL10n.t("rename.s2.sf.val.shape", fallback: "形状"),
                selection: Binding(
                    get: {
                        let s = rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? "landscape"
                        return ShapeFilter(rawValue: s) != nil ? s : "landscape"
                    },
                    set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                )
            ) {
                ForEach(ShapeFilter.allCases) { sh in
                    Text(sh.label).tag(sh.rawValue)
                }
            }
            .labelsHidden()
            .frame(width: 150)
            .disabled(!appState.isWritable)
        } else if let enumOpts = SmartFolderConditionRule.enumOptions(for: prop) {
            Picker(
                SmartFolderConditionRule.propertyLabel(prop),
                selection: Binding(
                    get: {
                        let cur = rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? ""
                        return enumOpts.contains(where: { $0.value == cur }) ? cur : (enumOpts.first?.value ?? "")
                    },
                    set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                )
            ) {
                ForEach(enumOpts, id: \.value) { opt in
                    Text(opt.label).tag(opt.value)
                }
            }
            .labelsHidden()
            .frame(width: 165)
            .disabled(!appState.isWritable)
        } else if prop == "traits" || prop == "pbrSlots" || prop == "linkKind" {
            let options: [(value: String, label: String)] = {
                switch prop {
                case "traits": return SmartFolderConditionRule.traitOptions
                case "pbrSlots": return SmartFolderConditionRule.pbrSlotOptions
                default: return SmartFolderConditionRule.linkKindOptions
                }
            }()
            let pickerSymbol: String = {
                switch prop {
                case "traits": return "sparkles"
                case "pbrSlots": return "cube.transparent"
                default: return "link"
                }
            }()
            let emptyLabel: String = {
                switch prop {
                case "traits":
                    return TroveL10n.t("rename.s2.sf.val.pick_traits", fallback: "选择能力特征…")
                case "pbrSlots":
                    return TroveL10n.t("rename.s2.sf.val.pick_pbr_slots", fallback: "选择 PBR 通道…")
                default:
                    return TroveL10n.t("rename.v095.sf.val.pick_link_kind", fallback: "选择血缘关联类型…")
                }
            }()
            let selected = rule(groupId: groupId, ruleId: ruleId)?.listValues ?? []
            let selectedSet = Set(selected.map { $0.lowercased() })
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Menu {
                        ForEach(options, id: \.value) { opt in
                            let isPicked = selectedSet.contains(opt.value.lowercased())
                            Button {
                                mutateRule(groupId: groupId, ruleId: ruleId) { r in
                                    if let idx = r.listValues.firstIndex(where: { $0.caseInsensitiveCompare(opt.value) == .orderedSame }) {
                                        r.listValues.remove(at: idx)
                                    } else {
                                        r.listValues.append(opt.value)
                                    }
                                    r.stringValue = r.listValues.joined(separator: ", ")
                                }
                            } label: {
                                if isPicked {
                                    Label(opt.label, systemImage: "checkmark")
                                } else {
                                    Text(opt.label)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: pickerSymbol)
                                .font(.caption)
                            Text(selected.isEmpty
                                ? emptyLabel
                                : TroveL10n.f("rename.s2.sf.val.selected_count", fallback: "已选 %lld 项", selected.count))
                                .font(.caption)
                        }
                    }
                    .controlSize(.small)
                    .fixedSize()

                    if !selected.isEmpty {
                        Button {
                            mutateRule(groupId: groupId, ruleId: ruleId) { r in
                                r.listValues = []
                                r.stringValue = ""
                            }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(TroveL10n.t("rename.s2.sf.val.clear_selected", fallback: "清空已选"))
                        .help(TroveL10n.t("rename.s2.sf.val.clear_selected", fallback: "清空已选"))
                    }
                }

                if !selected.isEmpty {
                    FlowLayout(spacing: 4, lineSpacing: 4) {
                        ForEach(selected, id: \.self) { val in
                            let lbl = options.first(where: { $0.value.caseInsensitiveCompare(val) == .orderedSame })?.label ?? val
                            Button {
                                mutateRule(groupId: groupId, ruleId: ruleId) { r in
                                    r.listValues.removeAll { $0.caseInsensitiveCompare(val) == .orderedSame }
                                    r.stringValue = r.listValues.joined(separator: ", ")
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Text(lbl)
                                        .font(.caption2)
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8, weight: .bold))
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .disabled(!appState.isWritable)
        } else if prop == "type" {
            let curTypeVal = rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? ""
            HStack(spacing: 6) {
                Menu {
                    ForEach(Self.typeOptions, id: \.value) { opt in
                        Button(opt.label) {
                            mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = opt.value }
                        }
                    }
                } label: {
                    Text(Self.typeOptions.first(where: { $0.value == curTypeVal.lowercased() })?.label
                        ?? TroveL10n.t("rename.s2.sf.val.preset", fallback: "预设"))
                        .font(.caption)
                }
                .controlSize(.small)
                .fixedSize()

                TextField(
                    TroveL10n.t("rename.s2.sf.val.type_placeholder", fallback: "扩展名或类型（如 png / video）"),
                    text: Binding(
                        get: { rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? "" },
                        set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
            }
            .disabled(!appState.isWritable)
        } else if prop == "folders" {
            let selectedIds = rule(groupId: groupId, ruleId: ruleId)?.listValues ?? []
            HStack(spacing: 6) {
                SearchableFolderPicker(
                    folders: appState.flatFolders,
                    checkedFolderIds: Set(selectedIds),
                    isDisabled: !appState.isWritable
                ) { folder in
                    mutateRule(groupId: groupId, ruleId: ruleId) { r in
                        if let idx = r.listValues.firstIndex(of: folder.id) {
                            r.listValues.remove(at: idx)
                        } else {
                            r.listValues.append(folder.id)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "folder")
                            .font(.caption)
                        if selectedIds.isEmpty {
                            Text(TroveL10n.t("rename.s2.sf.val.pick_folder", fallback: "选择文件夹…"))
                        } else {
                            let names = selectedIds.map { fid in
                                appState.flatFolders.first(where: { $0.id == fid })?.name ?? fid
                            }
                            Text(names.joined(separator: ", "))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if !selectedIds.isEmpty {
                    Button {
                        mutateRule(groupId: groupId, ruleId: ruleId) { $0.listValues = [] }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(TroveL10n.t("rename.s2.sf.val.clear_folders", fallback: "清空已选文件夹"))
                    .help(TroveL10n.t("rename.s2.sf.val.clear_folders", fallback: "清空已选文件夹"))
                }
            }
        } else if SmartFolderConditionRule.isSetProperty(prop) {
            let currentRule = rule(groupId: groupId, ruleId: ruleId)
            let rawText = rawSetTexts[ruleId] ?? {
                guard let r = currentRule else { return "" }
                return r.stringValue.isEmpty ? r.listValues.joined(separator: ", ") : r.stringValue
            }()
            VStack(alignment: .leading, spacing: 4) {
                TextField(
                    prop == "tags"
                        ? TroveL10n.t("rename.s2.sf.val.tags_placeholder", fallback: "多个标签用逗号分隔（如 人像, 夜景）")
                        : TroveL10n.t("rename.s2.sf.val.names_placeholder", fallback: "多个名称用逗号分隔"),
                    text: Binding(
                        get: {
                            if let cached = rawSetTexts[ruleId] { return cached }
                            guard let r = rule(groupId: groupId, ruleId: ruleId) else { return "" }
                            return r.stringValue.isEmpty ? r.listValues.joined(separator: ", ") : r.stringValue
                        },
                        set: { raw in
                            rawSetTexts[ruleId] = raw
                            let parsed = TroveFormat.parseTags(raw)
                            mutateRule(groupId: groupId, ruleId: ruleId) { r in
                                r.stringValue = raw
                                r.listValues = parsed
                            }
                        }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .disabled(!appState.isWritable)

                if prop == "tags" && appState.isWritable && !appState.tags.isEmpty {
                    let currentList = currentRule?.listValues ?? []
                    TagAutocompleteSuggestionBar(
                        query: rawText,
                        allTags: appState.tags,
                        excludedTags: Set(currentList),
                        maxSuggestions: 6
                    ) { picked in
                        let trimmedRaw = rawText.trimmingCharacters(in: .whitespaces)
                        let endsWithSep = trimmedRaw.hasSuffix(",") || trimmedRaw.hasSuffix("，")
                        var next: [String]
                        if endsWithSep {
                            next = TroveFormat.parseTags(rawText)
                        } else {
                            // Replace an incomplete trailing fragment if the user was mid-typing the picked tag.
                            var segments = rawText
                                .split(whereSeparator: { $0 == "," || $0 == "，" })
                                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                                .filter { !$0.isEmpty }
                            if let last = segments.last,
                               last.lowercased() != picked.lowercased(),
                               picked.lowercased().contains(last.lowercased())
                            {
                                segments.removeLast()
                            }
                            next = segments
                        }
                        if !next.contains(where: { $0.lowercased() == picked.lowercased() }) {
                            next.append(picked)
                        }
                        let joined = next.joined(separator: ", ")
                        rawSetTexts[ruleId] = joined
                        mutateRule(groupId: groupId, ruleId: ruleId) { r in
                            r.listValues = next
                            r.stringValue = joined
                        }
                    }
                }
            }
        } else if prop == "color" {
            let curHex = rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? "#007AFF"
            HStack(spacing: 6) {
                ColorPicker(
                    "",
                    selection: Binding(
                        get: {
                            Self.swiftUIColor(fromHex: rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? "#007AFF")
                        },
                        set: { newColor in
                            if let hex = Self.hexString(from: newColor) {
                                mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = hex }
                            }
                        }
                    ),
                    supportsOpacity: false
                )
                .labelsHidden()
                .frame(width: 28)
                .accessibilityLabel(TroveL10n.t("rename.s2.sf.val.color_picker_a11y", fallback: "使用系统取色器选择筛选颜色"))

                ForEach(PaletteFilterPreset.presets.filter { !$0.isGrayscale }.prefix(6)) { p in
                    Button {
                        mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = p.hex }
                    } label: {
                        Circle()
                            .fill(p.color)
                            .frame(width: 14, height: 14)
                            .overlay(
                                Circle().strokeBorder(
                                    curHex.uppercased() == p.hex.uppercased()
                                        ? Color.primary
                                        : Color.primary.opacity(0.18),
                                    lineWidth: 1
                                )
                            )
                    }
                    .buttonStyle(.plain)
                }
                TextField(
                    "#007AFF",
                    text: Binding(
                        get: { rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? "" },
                        set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 82)
            }
            .disabled(!appState.isWritable)
        } else if prop == "shutter" {
            HStack(spacing: 6) {
                ShutterFractionField(
                    placeholder: TroveL10n.t("rename.s2.sf.val.shutter_placeholder", fallback: "如 1/250 或 0.5"),
                    seconds: Binding(
                        get: { rule(groupId: groupId, ruleId: ruleId)?.numberValue ?? 0 },
                        set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.numberValue = next } }
                    )
                )
                .frame(width: 96)
                .accessibilityLabel(TroveL10n.t("rename.s2.sf.val.shutter_a11y", fallback: "快门速度，支持分数如 1/250"))

                if method == "between" {
                    Text(TroveL10n.t("rename.s2.sf.val.range_to", fallback: "至"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ShutterFractionField(
                        placeholder: TroveL10n.t("rename.s2.sf.val.shutter_max_placeholder", fallback: "如 1/60"),
                        seconds: Binding(
                            get: { rule(groupId: groupId, ruleId: ruleId)?.numberValueMax ?? 0 },
                            set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.numberValueMax = next } }
                        )
                    )
                    .frame(width: 96)
                }
                Text(TroveL10n.t("rename.s2.sf.val.shutter_unit", fallback: "秒（支持 1/250）"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .disabled(!appState.isWritable)
        } else if SmartFolderConditionRule.isNumericProperty(prop) {
            HStack(spacing: 6) {
                TextField(
                    TroveL10n.t("rename.s2.sf.val.number_placeholder", fallback: "数值"),
                    value: Binding(
                        get: { rule(groupId: groupId, ruleId: ruleId)?.numberValue ?? 0 },
                        set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.numberValue = next } }
                    ),
                    format: .number
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 82)

                if method == "between" {
                    Text(TroveL10n.t("rename.s2.sf.val.range_to", fallback: "至"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(
                        TroveL10n.t("rename.s2.sf.val.max_placeholder", fallback: "上限"),
                        value: Binding(
                            get: { rule(groupId: groupId, ruleId: ruleId)?.numberValueMax ?? 0 },
                            set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.numberValueMax = next } }
                        ),
                        format: .number
                    )
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 82)
                }

                if prop == "fileSize" {
                    Picker(
                        TroveL10n.t("rename.s2.sf.val.unit", fallback: "单位"),
                        selection: Binding(
                            get: { rule(groupId: groupId, ruleId: ruleId)?.unit ?? "mb" },
                            set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.unit = next } }
                        )
                    ) {
                        Text("KB").tag("kb")
                        Text("MB").tag("mb")
                    }
                    .labelsHidden()
                    .frame(width: 64)
                } else if prop == "duration" {
                    Picker(
                        TroveL10n.t("rename.s2.sf.val.unit", fallback: "单位"),
                        selection: Binding(
                            get: { rule(groupId: groupId, ruleId: ruleId)?.unit ?? "s" },
                            set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.unit = next } }
                        )
                    ) {
                        Text(TroveL10n.t("rename.s2.sf.unit.sec", fallback: "秒")).tag("s")
                        Text(TroveL10n.t("rename.s2.sf.unit.min", fallback: "分")).tag("m")
                        Text(TroveL10n.t("rename.s2.sf.unit.hour", fallback: "时")).tag("h")
                    }
                    .labelsHidden()
                    .frame(width: 60)
                } else if prop == "videoBitrate" {
                    Picker(
                        TroveL10n.t("rename.s2.sf.val.unit", fallback: "单位"),
                        selection: Binding(
                            get: { rule(groupId: groupId, ruleId: ruleId)?.unit ?? "mbps" },
                            set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.unit = next } }
                        )
                    ) {
                        Text("Mbps").tag("mbps")
                        Text("Kbps").tag("kbps")
                    }
                    .labelsHidden()
                    .frame(width: 72)
                } else if prop == "focalLength" {
                    Text("mm").font(.caption).foregroundStyle(.secondary)
                } else if prop == "width" || prop == "height" {
                    Text("px").font(.caption).foregroundStyle(.secondary)
                } else if prop == "fps" {
                    Text("FPS").font(.caption).foregroundStyle(.secondary)
                } else if prop == "bpm" {
                    Text("BPM").font(.caption).foregroundStyle(.secondary)
                } else if prop == "audioLufs" {
                    Text("LUFS").font(.caption).foregroundStyle(.secondary)
                } else if prop == "lastViewedDays" {
                    Text(TroveL10n.t("rename.s2.sf.unit.days", fallback: "天")).font(.caption).foregroundStyle(.secondary)
                } else if prop == "pageCount" {
                    Text(TroveL10n.t("rename.s2.sf.unit.pages", fallback: "页")).font(.caption).foregroundStyle(.secondary)
                } else if prop == "meshTriangles" {
                    Text(TroveL10n.t("rename.s2.sf.unit.tris", fallback: "面")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(!appState.isWritable)
        } else if SmartFolderConditionRule.isDateProperty(prop) {
            if method == "within" {
                HStack(spacing: 6) {
                    TextField(
                        "30",
                        value: Binding(
                            get: { rule(groupId: groupId, ruleId: ruleId)?.numberValue ?? 30 },
                            set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.numberValue = next } }
                        ),
                        format: .number
                    )
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 74)
                    Text(TroveL10n.t("rename.s2.sf.unit.within_days", fallback: "天内"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .disabled(!appState.isWritable)
            } else if method == "between" {
                HStack(spacing: 6) {
                    DatePicker(
                        TroveL10n.t("rename.s2.sf.val.start_date", fallback: "起始日期"),
                        selection: Binding(
                            get: {
                                let ms = rule(groupId: groupId, ruleId: ruleId)?.numberValue ?? 0
                                return Self.dateFromStoredTimestamp(ms, fallback: Date().addingTimeInterval(-30.0 * 86400.0))
                            },
                            set: { dt in
                                let ms = dt.timeIntervalSince1970 * 1000.0
                                mutateRule(groupId: groupId, ruleId: ruleId) { r in
                                    r.numberValue = ms
                                    if r.numberValueMax < ms {
                                        r.numberValueMax = ms
                                    }
                                }
                            }
                        ),
                        displayedComponents: [.date]
                    )
                    .labelsHidden()
                    .controlSize(.small)

                    Text(TroveL10n.t("rename.s2.sf.val.range_to", fallback: "至"))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    DatePicker(
                        TroveL10n.t("rename.s2.sf.val.end_date", fallback: "结束日期"),
                        selection: Binding(
                            get: {
                                let r = rule(groupId: groupId, ruleId: ruleId)
                                let startDate = Self.dateFromStoredTimestamp(r?.numberValue ?? 0, fallback: Date())
                                return Self.dateFromStoredTimestamp(r?.numberValueMax ?? 0, fallback: max(startDate, Date()))
                            },
                            set: { dt in
                                let ms = dt.timeIntervalSince1970 * 1000.0
                                mutateRule(groupId: groupId, ruleId: ruleId) { r in
                                    r.numberValueMax = ms
                                    if r.numberValue > ms {
                                        r.numberValue = ms
                                    }
                                }
                            }
                        ),
                        displayedComponents: [.date]
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }
                .disabled(!appState.isWritable)
            } else {
                DatePicker(
                    "",
                    selection: Binding(
                        get: {
                            let ms = rule(groupId: groupId, ruleId: ruleId)?.numberValue ?? 0
                            return Self.dateFromStoredTimestamp(ms, fallback: Date())
                        },
                        set: { dt in
                            mutateRule(groupId: groupId, ruleId: ruleId) {
                                $0.numberValue = dt.timeIntervalSince1970 * 1000.0
                            }
                        }
                    ),
                    displayedComponents: [.date]
                )
                .labelsHidden()
                .controlSize(.small)
                .disabled(!appState.isWritable)
            }
        } else {
            TextField(
                prop == "camera"
                    ? TroveL10n.t("rename.s2.sf.val.camera_placeholder", fallback: "如 Sony A7M4 / Leica")
                    : (prop == "url"
                        ? TroveL10n.t("rename.s2.sf.val.url_placeholder", fallback: "如 behance.net")
                        : TroveL10n.t("rename.s2.sf.val.text_placeholder", fallback: "输入匹配内容…")),
                text: Binding(
                    get: { rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? "" },
                    set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                )
            )
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
            .disabled(!appState.isWritable)
        }
    }

    private var footerBar: some View {
        HStack {
            if isEditing {
                Button(TroveL10n.t("rename.s2.sf.footer.delete", fallback: "删除智能文件夹"), role: .destructive) {
                    showDeleteConfirm = true
                }
                .buttonStyle(.bordered)
                .disabled(!appState.isWritable || isSaving)
            }

            if let count = liveMatchCount {
                AIStatusBadge(
                    TroveL10n.f("rename.s2.sf.footer.live_matches", fallback: "预计命中 %@ 项", TroveFormat.count(count)),
                    style: count > 0 ? .accent : .neutral
                )
            }

            Spacer()

            Button(isEditing
                ? TroveL10n.t("rename.s2.sf.footer.save_changes", fallback: "保存修改")
                : TroveL10n.t("rename.s2.sf.footer.create", fallback: "创建智能文件夹")) {
                performSave()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!canSave)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private static func swiftUIColor(fromHex hex: String) -> Color {
        var clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("#") { clean.removeFirst() }
        guard clean.count == 6, let val = UInt64(clean, radix: 16) else { return .accentColor }
        return Color(
            red: Double((val >> 16) & 0xFF) / 255.0,
            green: Double((val >> 8) & 0xFF) / 255.0,
            blue: Double(val & 0xFF) / 255.0
        )
    }

    private static func hexString(from color: Color) -> String? {
        guard let cg = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        let r = Int((cg.redComponent * 255.0).rounded())
        let g = Int((cg.greenComponent * 255.0).rounded())
        let b = Int((cg.blueComponent * 255.0).rounded())
        return String(format: "#%02X%02X%02X", max(0, min(255, r)), max(0, min(255, g)), max(0, min(255, b)))
    }

    private func performSave() {
        errorMessage = nil
        isSaving = true
        let name = nameDraft
        let conds = groups
        let icon = iconDraft
        let color = iconColorDraft
        Task { @MainActor in
            let ok = await appState.saveSmartFolder(
                editingId: editingId,
                name: name,
                conditions: conds,
                icon: icon,
                iconColor: color
            )
            isSaving = false
            if ok {
                dismiss()
            } else {
                errorMessage = TroveL10n.t("rename.s2.sf.error.save_failed", fallback: "保存智能文件夹失败，请检查条件格式是否完整。")
            }
        }
    }

    private func performDelete() {
        guard let editingId else { return }
        isSaving = true
        Task { @MainActor in
            let ok = await appState.deleteSmartFolder(id: editingId)
            isSaving = false
            if ok {
                dismiss()
            } else {
                errorMessage = TroveL10n.t("rename.s2.sf.error.delete_failed", fallback: "删除智能文件夹失败。")
            }
        }
    }
}

// MARK: - Shutter Fraction Input Field (Supports "1/250", "1/60", "0.5", "2")

private struct ShutterFractionField: View {
    let placeholder: String
    @Binding var seconds: Double
    @ViewState private var text: String = ""
    @ViewState private var didInit: Bool = false

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
            .onAppear {
                if !didInit {
                    didInit = true
                    text = Self.format(seconds)
                }
            }
            .troveOnChange(of: text) { _, next in
                if let parsed = Self.parse(next) {
                    seconds = parsed
                }
            }
            .onSubmit {
                if let parsed = Self.parse(text) {
                    seconds = parsed
                    text = Self.format(parsed)
                }
            }
    }

    private static func parse(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "s", with: "")
            .replacingOccurrences(of: "秒", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        if s.contains("/") {
            let parts = s.split(separator: "/").map { String($0).trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, let num = Double(parts[0]), let den = Double(parts[1]), den > 0, num > 0 {
                return num / den
            }
            return nil
        }
        if let v = Double(s), v > 0 { return v }
        return nil
    }

    private static func format(_ sec: Double) -> String {
        guard sec > 0 else { return "" }
        if sec < 0.5 {
            let denom = Int((1.0 / sec).rounded())
            if denom >= 2 { return "1/\(denom)" }
        }
        if abs(sec.rounded() - sec) < 0.01 { return "\(Int(sec.rounded()))" }
        return String(format: "%.3g", sec)
    }
}

// MARK: - 3. Library Maintenance Sheet (Missing File Relink & Consistent Snapshot)

struct LibraryMaintenanceSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var libraryOps: LibraryOperationsController
    @Environment(\.dismiss) private var dismiss

    init(appState: AppState) {
        self.appState = appState
        self._libraryOps = ObservedObject(wrappedValue: appState.libraryOps)
    }

    @ViewState private var showEmptyTrashConfirm: Bool = false
    @ViewState private var pendingRestoreSnapshotPath: String? = nil
    @ViewState private var pendingRestoreSnapshotName: String = ""
    @ViewState private var ignoreGlobsDraft: String = ""
    @ViewState private var isSavingIgnoreGlobs: Bool = false
    @ViewState private var applePhotosLedgerCount: Int = 0
    @ViewState private var isRunningHealthCheck: Bool = false
    @ViewState private var healthCheckResult: LibraryHealthCheckResult? = nil
    @ViewState private var isCompactingLibrary: Bool = false
    @ViewState private var compactResult: LibraryCompactResult? = nil

    private var missingEntries: [MissingItemEntry] { libraryOps.missingEntries }
    private var isLoadingMissing: Bool { libraryOps.isLoadingMissing }
    private var isRelinking: Bool { libraryOps.isRelinkingMissing }
    private var isCreatingSnapshot: Bool { libraryOps.isCreatingSnapshot }
    private var isLoadingSnapshots: Bool { libraryOps.isLoadingSnapshots }
    private var isRestoringSnapshot: Bool { libraryOps.isRestoringSnapshot }
    private var snapshotEntries: [AppState.ManagedSnapshotEntry] { libraryOps.snapshotEntries }
    private var isEmptyingTrash: Bool { libraryOps.isEmptyingTrash }
    private var lastSnapshot: LibrarySnapshotResult? { libraryOps.lastSnapshot }
    private var feedbackText: String? { libraryOps.maintenanceFeedback }
    private var feedbackIsWarning: Bool { libraryOps.maintenanceFeedbackIsWarning }

    private var supportsNativeMaintenance: Bool {
        appState.libraryKind != .eagleLegacy
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !appState.isWritable {
                        AIWarningBanner(appState.readOnlyReasonMessage)
                    }

                    if let msg = feedbackText {
                        feedbackBanner(msg, isWarning: feedbackIsWarning)
                    }

                    if supportsNativeMaintenance {
                        databaseHealthAndCompactCard
                    }
                    snapshotCard
                    if appState.isInPlaceLibrary && !appState.isApplePhotosLibrary {
                        inPlaceIgnoreGlobsCard
                    }
                    missingFilesCard
                    if appState.libraryKind == .troveManaged && !appState.isApplePhotosLibrary && applePhotosLedgerCount > 0 {
                        applePhotosLedgerCard
                    }
                    trashMaintenanceCard
                }
                .padding(20)
            }

            Divider()
            HStack {
                Text(TroveL10n.f(
                    "maint.s2.footer.summary",
                    fallback: "库类型：%@ · 有效素材 %@ 项",
                    appState.libraryKind.displayName,
                    TroveFormat.count(appState.aliveCount)
                ))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button(TroveL10n.t("maint.s2.common.done", fallback: "完成")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 720, height: 640)
        .onAppear {
            if !libraryOps.isLoadingMissing && libraryOps.missingEntries.isEmpty {
                refreshMissingList()
            }
            if supportsNativeMaintenance {
                libraryOps.refreshSnapshotList(appState: appState)
            }
            if appState.isInPlaceLibrary && !appState.isApplePhotosLibrary {
                ignoreGlobsDraft = appState.currentInPlaceIgnoreGlobs().joined(separator: "\n")
            }
            if appState.libraryKind == .troveManaged && !appState.isApplePhotosLibrary {
                applePhotosLedgerCount = appState.applePhotosImportedLedgerCount()
            }
        }
        .alert(TroveL10n.t("maint.s2.trash.empty_alert.title", fallback: "确认永久清空废纸篓？"), isPresented: $showEmptyTrashConfirm) {
            Button(TroveL10n.f("maint.s2.trash.empty_alert.confirm_count", fallback: "清空废纸篓 (%lld 项)", appState.deletedCount), role: .destructive) {
                performEmptyTrash()
            }
            Button(TroveL10n.t("maint.s2.common.cancel", fallback: "取消"), role: .cancel) {}
        } message: {
            Text(TroveL10n.f(
                "maint.s2.trash.empty_alert.message",
                fallback: "将清空废纸篓中的 %@ 项素材（原文件会移至库外安全隔离区），操作不可直接撤销。",
                TroveFormat.count(appState.deletedCount)
            ))
        }
        .alert(
            TroveL10n.t("maint.s2.snapshot.restore_alert.title", fallback: "确认从快照恢复数据库？"),
            isPresented: Binding(
                get: { pendingRestoreSnapshotPath != nil },
                set: { if !$0 { pendingRestoreSnapshotPath = nil } }
            )
        ) {
            Button(TroveL10n.t("maint.s2.snapshot.restore_alert.confirm", fallback: "立即恢复并重载"), role: .destructive) {
                if let path = pendingRestoreSnapshotPath {
                    pendingRestoreSnapshotPath = nil
                    libraryOps.startRestoreSnapshot(path: path, appState: appState)
                }
            }
            Button(TroveL10n.t("maint.s2.common.cancel", fallback: "取消"), role: .cancel) {
                pendingRestoreSnapshotPath = nil
            }
        } message: {
            Text(TroveL10n.f(
                "maint.s2.snapshot.restore_alert.message",
                fallback: "将使用快照「%@」替换当前资源库索引数据库。恢复前系统会自动在库外 STATE_DIR/backups/ 目录创建当前数据库的安全热备，恢复后当前窗口将自动重载。",
                pendingRestoreSnapshotName
            ))
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .symbolRenderingMode(.hierarchical)

            VStack(alignment: .leading, spacing: 2) {
                Text(TroveL10n.t("maint.s2.header.title", fallback: "库快照与缺失文件修复"))
                    .font(.headline)
                Text(TroveL10n.t("maint.s2.header.subtitle", fallback: "管理 SQLite 一致性热快照备份与恢复，或批量重定位缺失原文件。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(TroveL10n.t("maint.s2.header.refresh", fallback: "刷新状态")) {
                appState.refreshSummary()
                refreshMissingList()
                if supportsNativeMaintenance {
                    libraryOps.refreshSnapshotList(appState: appState)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Database Health Check & Compact (VACUUM) Card

    private var databaseHealthAndCompactCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "stethoscope")
                        .font(.subheadline)
                        .foregroundStyle(Color.accentColor)
                    Text(TroveL10n.t("maint.health_compact.title", fallback: "数据库健康体检与紧凑压缩 (VACUUM)"))
                        .font(.subheadline.weight(.semibold))
                    if let rep = healthCheckResult {
                        AIStatusBadge(
                            rep.ok
                                ? TroveL10n.t("maint.health.ok", fallback: "健康")
                                : TroveL10n.t("maint.health.warn", fallback: "发现异常"),
                            style: rep.ok ? .active : .warning
                        )
                    }
                    Spacer()
                    Button {
                        isRunningHealthCheck = true
                        Task { @MainActor in
                            defer { isRunningHealthCheck = false }
                            healthCheckResult = await appState.runLibraryHealthCheck()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if isRunningHealthCheck {
                                ProgressView().controlSize(.mini)
                            }
                            Text(TroveL10n.t("maint.health.run_btn", fallback: "运行健康体检"))
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isRunningHealthCheck || isCompactingLibrary || appState.libHandle == nil)

                    Button {
                        isCompactingLibrary = true
                        Task { @MainActor in
                            defer { isCompactingLibrary = false }
                            compactResult = await appState.compactManagedLibrary()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if isCompactingLibrary {
                                ProgressView().controlSize(.mini)
                            }
                            Text(TroveL10n.t("maint.compact.run_btn", fallback: "压缩整理 (VACUUM)"))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!appState.isWritable || isCompactingLibrary || isRunningHealthCheck || appState.libHandle == nil)
                }

                Text(
                    TroveL10n.t(
                        "maint.health_compact.desc",
                        fallback: "检查 SQLite 完整性、外键约束、孤立媒体文件与云冲突副本；压缩整理可回收空闲页与旧撤销日志空间。"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                if let rep = healthCheckResult {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 12) {
                            Text("Schema v\(rep.schemaVersion)")
                            Text("quick_check: \(rep.quickCheckOk ? "OK" : "FAIL")")
                            Text("FK: \(rep.foreignKeyViolations)")
                            Text(TroveL10n.f("maint.health.assets_summary", fallback: "素材 %d · 缺失 %d · 孤立 %d", rep.assetCount, rep.missingAssets, rep.orphanMediaCount))
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.primary)

                        HStack(spacing: 12) {
                            let dbSizeStr = ByteCountFormatter.string(fromByteCount: Int64(rep.dbSizeBytes), countStyle: .file)
                            let freeSizeStr = ByteCountFormatter.string(fromByteCount: Int64(rep.freelistBytes), countStyle: .file)
                            Text(TroveL10n.f("maint.health.db_size", fallback: "数据库体积 %@（可回收空闲页 %@）", dbSizeStr, freeSizeStr))
                            if !rep.syncConflictFiles.isEmpty {
                                Text(TroveL10n.f("maint.health.conflicts", fallback: "云冲突副本 %d 个", rep.syncConflictFiles.count))
                                    .foregroundStyle(.orange)
                            }
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)

                        if !rep.quickCheckMessages.isEmpty && !rep.quickCheckOk {
                            Text(rep.quickCheckMessages.prefix(3).joined(separator: "; "))
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .lineLimit(3)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                if let cmp = compactResult {
                    let beforeStr = ByteCountFormatter.string(fromByteCount: Int64(cmp.beforeBytes), countStyle: .file)
                    let afterStr = ByteCountFormatter.string(fromByteCount: Int64(cmp.afterBytes), countStyle: .file)
                    let freedStr = ByteCountFormatter.string(fromByteCount: Int64(cmp.freedBytes), countStyle: .file)
                    Text(
                        TroveL10n.f(
                            "maint.compact.result",
                            fallback: "压缩完成：%@ → %@（释放 %@，清理旧撤销记录 %d 条）",
                            beforeStr,
                            afterStr,
                            freedStr,
                            cmp.prunedUndoEntries
                        )
                    )
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.green)
                }
            }
        }
    }

    // MARK: - Snapshot Card

    private var snapshotCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "externaldrive.badge.checkmark")
                        .font(.subheadline)
                        .foregroundStyle(Color.accentColor)
                    Text(TroveL10n.t("maint.s2.snapshot.title", fallback: "一致性库快照与恢复"))
                        .font(.subheadline.weight(.semibold))
                    if !snapshotEntries.isEmpty {
                        AIStatusBadge(
                            TroveL10n.f("maint.s2.snapshot.count_badge", fallback: "%lld 份快照", snapshotEntries.count),
                            style: .neutral
                        )
                    }
                    Spacer()
                    Button {
                        chooseAndRestoreExternalSnapshot()
                    } label: {
                        Text(TroveL10n.t("maint.s2.snapshot.restore_external", fallback: "从外部文件恢复…"))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!supportsNativeMaintenance || !appState.isWritable || isCreatingSnapshot || isRestoringSnapshot || appState.libHandle == nil)

                    Button {
                        chooseAndCreateSnapshot()
                    } label: {
                        Text(TroveL10n.t("maint.s2.snapshot.save_as", fallback: "另存快照到…"))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!supportsNativeMaintenance || isCreatingSnapshot || isRestoringSnapshot || appState.libHandle == nil)

                    Button {
                        libraryOps.startCreateManagedSnapshot(appState: appState)
                    } label: {
                        HStack(spacing: 5) {
                            if isCreatingSnapshot || isRestoringSnapshot {
                                ProgressView().controlSize(.mini)
                            }
                            Text(isRestoringSnapshot
                                ? TroveL10n.t("maint.s2.snapshot.restoring", fallback: "正在恢复…")
                                : (isCreatingSnapshot
                                    ? TroveL10n.t("maint.s2.snapshot.creating", fallback: "正在生成…")
                                    : TroveL10n.t("maint.s2.snapshot.create", fallback: "创建快照")))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!supportsNativeMaintenance || isCreatingSnapshot || isRestoringSnapshot || appState.libHandle == nil)
                }

                Text(
                    supportsNativeMaintenance
                        ? TroveL10n.t("maint.s2.snapshot.desc_native", fallback: "使用 SQLite VACUUM INTO 在线生成独立的一致性数据库快照（存于库外应用数据目录，不阻塞浏览与写入）；恢复前会自动备份当前数据库。")
                        : TroveL10n.t("maint.s2.snapshot.desc_eagle", fallback: "当前为 Eagle 兼容库（.library），一键迁移为 .trovelib 原生库后即可启用 SQLite 一致性热快照与恢复。")
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                if let snap = lastSnapshot {
                    AISurfaceDivider(inset: 0)
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(TroveL10n.f("maint.s2.snapshot.latest", fallback: "最新生成快照 · %@", TroveFormat.bytesU64(snap.bytes)))
                                .font(.caption.weight(.medium))
                            Text(snap.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Button(TroveL10n.t("maint.s2.snapshot.reveal_finder", fallback: "在 Finder 中显示")) {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: snap.path)])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }

                if supportsNativeMaintenance {
                    AISurfaceDivider(inset: 0)
                    if isLoadingSnapshots && snapshotEntries.isEmpty {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(TroveL10n.t("maint.s2.snapshot.loading_list", fallback: "正在加载历史快照列表…"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if snapshotEntries.isEmpty {
                        Text(TroveL10n.t("maint.s2.snapshot.empty", fallback: "暂无托管快照记录，点按「创建快照」即可生成第一份一致性备份。"))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else {
                        LazyVStack(spacing: 6) {
                            ForEach(snapshotEntries.prefix(12)) { entry in
                                HStack(spacing: 8) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(entry.name)
                                            .font(.caption.weight(.medium))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        HStack(spacing: 8) {
                                            Text(TroveFormat.bytesU64(entry.bytes))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                            if entry.mtimeMs > 0 {
                                                Text(TroveViewFormatters.ymdHm(Date(timeIntervalSince1970: Double(entry.mtimeMs) / 1000.0)))
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(.tertiary)
                                            }
                                        }
                                    }
                                    Spacer(minLength: 6)
                                    Button {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
                                    } label: {
                                        Image(systemName: "folder")
                                    }
                                    .buttonStyle(.borderless)
                                    .help(TroveL10n.t("maint.s2.snapshot.reveal_tip", fallback: "在 Finder 中显示快照"))
                                    .accessibilityLabel(TroveL10n.f("maint.s2.snapshot.reveal_a11y", fallback: "在 Finder 中显示快照 %@", entry.name))

                                    Button(TroveL10n.t("maint.s2.snapshot.restore_btn", fallback: "恢复…"), role: .destructive) {
                                        pendingRestoreSnapshotName = entry.name
                                        pendingRestoreSnapshotPath = entry.path
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .disabled(!appState.isWritable || isCreatingSnapshot || isRestoringSnapshot)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Missing Files Card

    private var missingFilesCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: missingEntries.isEmpty ? "checkmark.shield" : "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(missingEntries.isEmpty ? Color.green : Color.orange)
                    Text(TroveL10n.t("maint.s2.missing.title", fallback: "缺失文件修复"))
                        .font(.subheadline.weight(.semibold))
                    AIStatusBadge(
                        (isLoadingMissing && missingEntries.isEmpty)
                            ? TroveL10n.t("maint.s2.missing.scanning_badge", fallback: "扫描中…")
                            : (missingEntries.isEmpty
                                ? TroveL10n.t("maint.s2.missing.zero_badge", fallback: "0 项缺失")
                                : TroveL10n.f("maint.s2.missing.count_badge", fallback: "%lld 项缺失", missingEntries.count)),
                        style: (isLoadingMissing && missingEntries.isEmpty)
                            ? .neutral
                            : (missingEntries.isEmpty ? .active : .warning)
                    )
                    Spacer()
                    if !missingEntries.isEmpty {
                        Button {
                            chooseAndAutoRelinkDirectory()
                        } label: {
                            HStack(spacing: 5) {
                                if isRelinking {
                                    ProgressView().controlSize(.mini)
                                }
                                Label(
                                    isRelinking
                                        ? TroveL10n.t("maint.s2.missing.relinking", fallback: "正在自动匹配…")
                                        : TroveL10n.t("maint.s2.missing.auto_relink", fallback: "按目录批量自动重定位…"),
                                    systemImage: "folder.badge.gearshape"
                                )
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!supportsNativeMaintenance || !appState.isWritable || isRelinking)
                    }
                }

                if isLoadingMissing && missingEntries.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(TroveL10n.t("maint.s2.missing.scanning_desc", fallback: "正在后台扫描缺失文件…"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } else if missingEntries.isEmpty {
                    Text(TroveL10n.t("maint.s2.missing.all_ok", fallback: "所有已索引素材的原始文件均存在且可访问。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    if !supportsNativeMaintenance {
                        Text(TroveL10n.t("maint.s2.missing.eagle_unsupported", fallback: "Eagle 兼容库暂不支持库内重定位，请先迁移为 .trovelib 原生库。"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    LazyVStack(spacing: 6) {
                        ForEach(missingEntries) { item in
                            HStack(spacing: 10) {
                                Image(systemName: TroveFormat.sfSymbol(forExt: item.ext))
                                    .font(.callout)
                                    .foregroundStyle(.orange)
                                    .frame(width: 20)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(item.name)
                                            .font(.callout.weight(.medium))
                                            .lineLimit(1)
                                        if !item.ext.isEmpty {
                                            Text(item.ext.uppercased())
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                        if item.size > 0 {
                                            Text(TroveFormat.bytes(item.size))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    if !item.expectedPath.isEmpty {
                                        Text(item.expectedPath)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }

                                Spacer(minLength: 8)

                                Button(TroveL10n.t("maint.s2.missing.relink_btn", fallback: "重定位…")) {
                                    chooseAndRelinkSingleItem(item)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(!supportsNativeMaintenance || !appState.isWritable || isRelinking)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
            }
        }
    }

    // MARK: - In-Place Ignore Globs Card

    private var inPlaceIgnoreGlobsCard: some View {
        let presets = ["node_modules", ".git", "build", "dist", "*.tmp", ".DS_Store", "DerivedData"]
        let currentGlobs = ignoreGlobsDraft
            .components(separatedBy: CharacterSet(charactersIn: "\n,，;；"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        return AISurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.subheadline)
                        .foregroundStyle(Color.accentColor)
                    Text(TroveL10n.t("maint.s2.ignore.title", fallback: "原位扫描忽略规则 (ignoreGlobs)"))
                        .font(.subheadline.weight(.semibold))
                    AIStatusBadge(TroveL10n.f("maint.s2.ignore.count_badge", fallback: "%lld 条", currentGlobs.count), style: .neutral)
                    Spacer()
                    Button {
                        saveIgnoreGlobs(currentGlobs)
                    } label: {
                        HStack(spacing: 5) {
                            if isSavingIgnoreGlobs {
                                ProgressView().controlSize(.mini)
                            }
                            Text(isSavingIgnoreGlobs
                                ? TroveL10n.t("maint.s2.ignore.saving", fallback: "保存并扫描中…")
                                : TroveL10n.t("maint.s2.ignore.save_rescan", fallback: "保存并重新扫描"))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!appState.isWritable || isSavingIgnoreGlobs)
                }

                Text(TroveL10n.t("maint.s2.ignore.desc", fallback: "每行一条路径或通配符规则（如 node_modules、*.tmp、build/**）。保存后将更新原位索引配置并重新扫描当前目录。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextEditor(text: $ignoreGlobsDraft)
                    .font(.caption.monospaced())
                    .frame(height: 82)
                    .padding(6)
                    .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.6)
                    )
                    .disabled(!appState.isWritable || isSavingIgnoreGlobs)

                FlowLayout(spacing: 5, lineSpacing: 5) {
                    ForEach(presets, id: \.self) { pat in
                        let exists = currentGlobs.contains(pat)
                        Button {
                            var next = currentGlobs
                            if let idx = next.firstIndex(of: pat) {
                                next.remove(at: idx)
                            } else {
                                next.append(pat)
                            }
                            ignoreGlobsDraft = next.joined(separator: "\n")
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: exists ? "checkmark" : "plus")
                                    .font(.system(size: 8.5, weight: .bold))
                                Text(pat)
                                    .font(.caption2.monospaced())
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                exists ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05),
                                in: Capsule()
                            )
                            .foregroundStyle(exists ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(!appState.isWritable || isSavingIgnoreGlobs)
                    }
                }
            }
        }
    }

    private var applePhotosLedgerCard: some View {
        AISurfaceCard {
            HStack(spacing: 10) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.subheadline)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(TroveL10n.t("maint.s2.photos_ledger.title", fallback: "Apple 照片导入去重记录"))
                        .font(.subheadline.weight(.semibold))
                    Text(TroveL10n.f(
                        "maint.s2.photos_ledger.desc",
                        fallback: "当前已记录 %@ 项从 Apple 照片导入的素材；如需重新导入已导入过的照片，可清空去重记录。",
                        TroveFormat.count(applePhotosLedgerCount)
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button(TroveL10n.t("maint.s2.photos_ledger.clear_btn", fallback: "清空去重记录")) {
                    if appState.resetApplePhotosImportLedger() {
                        applePhotosLedgerCount = 0
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private func saveIgnoreGlobs(_ globs: [String]) {
        guard !isSavingIgnoreGlobs else { return }
        isSavingIgnoreGlobs = true
        Task { @MainActor in
            let ok = await appState.updateInPlaceIgnoreGlobs(globs)
            isSavingIgnoreGlobs = false
            if ok {
                ignoreGlobsDraft = appState.currentInPlaceIgnoreGlobs().joined(separator: "\n")
            }
        }
    }

    // MARK: - Trash Maintenance Card

    private var trashMaintenanceCard: some View {
        AISurfaceCard {
            HStack(spacing: 10) {
                Image(systemName: appState.isInPlaceLibrary ? "eye.slash" : "trash")
                    .font(.subheadline)
                    .foregroundStyle(appState.isInPlaceLibrary ? Color.teal : Color.red)

                VStack(alignment: .leading, spacing: 2) {
                    Text(appState.isInPlaceLibrary
                        ? TroveL10n.t("maint.s2.trash.inplace_title", fallback: "原位隐藏素材（受安全保护）")
                        : TroveL10n.t("maint.s2.trash.title", fallback: "废纸篓清理"))
                        .font(.subheadline.weight(.semibold))
                    Text(
                        appState.isInPlaceLibrary
                            ? TroveL10n.t("maint.s2.trash.inplace_desc", fallback: "原位模式严禁清空废纸篓以保护本地磁盘原文件；如需删除物理文件，请在列表中单独选择移至系统废纸篓。")
                            : TroveL10n.f("maint.s2.trash.desc", fallback: "当前废纸篓包含 %@ 项素材，清空后文件将移至库外隔离区。", TroveFormat.count(appState.deletedCount))
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if !appState.isInPlaceLibrary {
                    Button(TroveL10n.t("maint.s2.trash.empty_btn", fallback: "清空废纸篓…"), role: .destructive) {
                        showEmptyTrashConfirm = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!appState.isWritable || appState.deletedCount == 0 || isEmptyingTrash)
                }
            }
        }
    }

    private func feedbackBanner(_ message: String, isWarning: Bool) -> some View {
        TroveFeedbackBanner(message: message, isWarning: isWarning) {
            libraryOps.maintenanceFeedback = nil
        }
    }

    // MARK: - Actions

    private func refreshMissingList() {
        libraryOps.refreshMissingList(appState: appState)
    }

    private func chooseAndCreateSnapshot() {
        let safeLib = appState.libraryName.replacingOccurrences(of: "/", with: "_")
        guard let dst = TroveFilePanel.saveFile(
            message: TroveL10n.t("maint.s2.panel.save_snapshot.msg", fallback: "选择一致性快照保存位置（不能保存在当前资源库内）"),
            prompt: TroveL10n.t("maint.s2.snapshot.create", fallback: "创建快照"),
            defaultName: "\(safeLib)_snapshot_\(TroveViewFormatters.compactTimestamp()).sqlite"
        ) else { return }

        libraryOps.startCreateSnapshot(destinationURL: dst, appState: appState)
    }

    private func chooseAndRestoreExternalSnapshot() {
        guard let src = TroveFilePanel.chooseFile(
            message: TroveL10n.t("maint.s2.panel.restore_snapshot.msg", fallback: "选择要恢复的 SQLite 快照文件（.sqlite / .db）"),
            prompt: TroveL10n.t("maint.s2.panel.restore_snapshot.prompt", fallback: "选择快照")
        ) else { return }
        pendingRestoreSnapshotName = src.lastPathComponent
        pendingRestoreSnapshotPath = src.path
    }

    private func chooseAndRelinkSingleItem(_ item: MissingItemEntry) {
        guard let fileURL = TroveFilePanel.chooseFile(
            message: TroveL10n.f("maint.s2.panel.relink_single.msg", fallback: "为缺失条目「%@」选择新的原始文件", item.name),
            prompt: TroveL10n.t("maint.s2.panel.relink_single.prompt", fallback: "重定位文件")
        ) else { return }

        libraryOps.startRelinkSingleItem(item: item, newFileURL: fileURL, appState: appState)
    }

    private func chooseAndAutoRelinkDirectory() {
        guard let dirURL = TroveFilePanel.chooseDirectory(
            message: TroveL10n.t("maint.s2.panel.relink_dir.msg", fallback: "选择包含原文件的目录，将按文件名与大小自动匹配并重定位缺失条目"),
            prompt: TroveL10n.t("maint.s2.panel.relink_dir.prompt", fallback: "扫描并自动重定位"),
            canCreateDirectories: false
        ) else { return }

        libraryOps.startAutoRelinkDirectory(dirURL: dirURL, appState: appState)
    }

    private func performEmptyTrash() {
        libraryOps.startEmptyTrash(appState: appState)
    }
}

// MARK: - Shared Confirmation Helper for Menu / Sidebar / QuickJump Empty Trash

@MainActor
enum TroveBatchConfirm {
    static func confirmAndEmptyTrash(appState: AppState) {
        guard !appState.isInPlaceLibrary else {
            appState.showToast(TroveL10n.t("maint.s2.trash.inplace_forbidden_toast", fallback: "原位模式禁止清空废纸篓：请单独将隐藏素材移至系统废纸篓"))
            return
        }
        guard appState.isWritable else {
            _ = appState.guardWritableForLibraryMutation()
            return
        }
        guard appState.deletedCount > 0 else {
            appState.showToast(TroveL10n.t("maint.s2.trash.already_empty_toast", fallback: "废纸篓已经是空的"))
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = TroveL10n.t("maint.s2.trash.empty_alert.title", fallback: "确认永久清空废纸篓？")
        alert.informativeText = TroveL10n.f(
            "maint.s2.trash.confirm_dialog.message",
            fallback: "将清空废纸篓中的 %@ 项素材（原文件会移至库外安全隔离区）。",
            TroveFormat.count(appState.deletedCount)
        )
        let destructiveBtn = alert.addButton(withTitle: TroveL10n.t("maint.s2.trash.confirm_dialog.confirm", fallback: "清空废纸篓"))
        let cancelBtn = alert.addButton(withTitle: TroveL10n.t("maint.s2.common.cancel", fallback: "取消"))
        destructiveBtn.keyEquivalent = ""
        destructiveBtn.hasDestructiveAction = true
        cancelBtn.keyEquivalent = "\u{1b}"
        if alert.runModal() == .alertFirstButtonReturn {
            appState.libraryOps.startEmptyTrash(appState: appState)
        }
    }
}
