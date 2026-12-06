import AppKit
import CoreGraphics
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

private typealias ExportSheetMode = BackgroundExportMode

private enum ExportResizePreset: String, CaseIterable, Identifiable {
    case original = "original"
    case px2048 = "2048"
    case px1280 = "1280"
    case px800 = "800"
    case custom = "custom"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original: return TroveL10n.t("export.resize.original", fallback: "原始尺寸")
        case .px2048: return "2048 px"
        case .px1280: return "1280 px"
        case .px800: return "800 px"
        case .custom: return TroveL10n.t("export.resize.custom", fallback: "自定义")
        }
    }
}

private enum ContactSheetPaper: String, CaseIterable, Identifiable {
    case a4Portrait = "a4Portrait"
    case a4Landscape = "a4Landscape"
    case letterPortrait = "letterPortrait"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .a4Portrait: return TroveL10n.t("export.paper.a4_p", fallback: "A4 纵向")
        case .a4Landscape: return TroveL10n.t("export.paper.a4_l", fallback: "A4 横向")
        case .letterPortrait: return TroveL10n.t("export.paper.letter_p", fallback: "Letter 纵向")
        }
    }

    var pageSizePoints: CGSize {
        switch self {
        case .a4Portrait: return CGSize(width: 595.28, height: 841.89)
        case .a4Landscape: return CGSize(width: 841.89, height: 595.28)
        case .letterPortrait: return CGSize(width: 612.0, height: 792.0)
        }
    }
}

private typealias UnscrubbablePrivacyPolicy = ExportPrivacyPolicy

struct ExportSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var exportController: BackgroundExportController
    let explicitItemIds: [String]?
    @Environment(\.dismiss) private var dismiss

    init(appState: AppState, explicitItemIds: [String]? = nil) {
        self.appState = appState
        self._exportController = ObservedObject(wrappedValue: appState.exportController)
        self.explicitItemIds = explicitItemIds
    }

    @ViewState private var mode: ExportSheetMode = .files

    // File Export 2.0 state
    @ViewState private var format: ExportFormatOption = .original
    @ViewState private var resizePreset: ExportResizePreset = .original
    @ViewState private var customMaxSizeText: String = "1600"
    @ViewState private var keepOriginalFormatOnResize: Bool = false
    @ViewState private var quality: Double = 88
    @ViewState private var preserveFolders: Bool = false
    @ViewState private var filenameTemplate: String = "{name}"
    @ViewState private var stripEXIF: Bool = false
    @ViewState private var stripGPS: Bool = false
    @ViewState private var stripAIPrompt: Bool = false
    @ViewState private var unscrubbablePrivacyPolicy: UnscrubbablePrivacyPolicy = .undecided
    @ViewState private var colorProfile: ExportColorProfileOption = .preserve
    @ViewState private var overwriteExisting: Bool = false
    @ViewState private var applePhotosVersion: ApplePhotosVersionMode = .edited
    @ViewState private var destinationURL: URL? = ExportSheet.loadDefaultDestination()

    // Presets
    @ViewState private var customPresets: [ExportPreset] = ExportSheet.loadCustomPresets()
    @ViewState private var selectedPresetId: String = ""
    @ViewState private var showSavePresetPrompt: Bool = false
    @ViewState private var newPresetName: String = ""

    // Contact Sheet PDF state
    @ViewState private var contactColumns: Int = 4
    @ViewState private var contactPaper: ContactSheetPaper = .a4Portrait
    @ViewState private var contactTitle: String = ""
    @ViewState private var contactShowFilename: Bool = true
    @ViewState private var contactShowRatingAndDims: Bool = true
    @ViewState private var contactShowExif: Bool = false

    // Detached progress & result forwarded from `appState.exportController`
    private var isExporting: Bool { exportController.isExporting }
    private var exportDoneCount: Int { exportController.doneCount }
    private var exportTotalCount: Int { exportController.totalCount }
    private var currentFileLabel: String { exportController.currentFileLabel }
    private var exportResult: ExportTransformResult? { exportController.exportResult }
    private var lastContactSheetURL: URL? { exportController.lastContactSheetURL }
    private var errorMessage: String? {
        get { exportController.errorMessage }
        nonmutating set { exportController.errorMessage = newValue }
    }

    private static let lastDirDefaultsKey = "trove.export.lastDestinationDir"
    private static let customPresetsDefaultsKey = "trove.v08.exportCustomPresets"

    private static func loadDefaultDestination() -> URL? {
        if let saved = UserDefaults.standard.string(forKey: lastDirDefaultsKey), !saved.isEmpty {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: saved, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: saved, isDirectory: true)
            }
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
    }

    private static func loadCustomPresets() -> [ExportPreset] {
        guard let data = UserDefaults.standard.data(forKey: customPresetsDefaultsKey),
              let decoded = try? JSONDecoder().decode([ExportPreset].self, from: data)
        else { return [] }
        return decoded
    }

    private func saveCustomPresets(_ list: [ExportPreset]) {
        customPresets = list
        if appState.shouldPersistUserPreferences,
           let data = try? JSONEncoder().encode(list)
        {
            UserDefaults.standard.set(data, forKey: Self.customPresetsDefaultsKey)
        }
    }

    private var allPresets: [ExportPreset] {
        ExportPreset.builtInPresets + customPresets
    }

    private var targetItemIds: [String] {
        if let explicitItemIds { return explicitItemIds }
        guard let lib = appState.libHandle else { return [] }
        return appState.orderedSelectedIndices().compactMap { lib.itemId(itemIdx: $0) }
    }

    private var sourceBriefs: [ItemBrief] {
        guard let lib = appState.libHandle else { return [] }
        return targetItemIds.compactMap { iid -> ItemBrief? in
            guard let idx = appState.itemIndex(forItemId: iid) else { return nil }
            return lib.itemBrief(itemIdx: idx)
        }
    }

    private var estimatedSourceBytes: Int64 {
        sourceBriefs.reduce(Int64(0)) { $0 + max(0, $1.size ?? 0) }
    }

    private var resizeEnabled: Bool {
        format != .original || keepOriginalFormatOnResize
    }

    private var resolvedMaxSize: Int? {
        guard resizeEnabled else { return nil }
        switch resizePreset {
        case .original: return nil
        case .px2048: return 2048
        case .px1280: return 1280
        case .px800: return 800
        case .custom:
            let trimmed = customMaxSizeText.trimmingCharacters(in: .whitespacesAndNewlines)
            if let v = Int(trimmed), v > 0 {
                return min(16384, max(16, v))
            }
            return nil
        }
    }

    /// Formats that ImageIO can safely decode & re-encode in their original format with metadata stripped.
    private nonisolated static let scrubbableInOriginalExts: Set<String> = [
        "jpg", "jpeg", "png", "webp", "heic", "heif", "tif", "tiff", "bmp",
    ]

    /// Image formats (including camera RAW, AVIF, JXL, GIF) that ImageIO can decode when transcoding
    /// into a scrubbable target format (JPEG / PNG / HEIC / WebP), even though they cannot be
    /// metadata-scrubbed in-place in `.original` mode.
    private nonisolated static let transcodeConvertibleImageExts: Set<String> = scrubbableInOriginalExts.union([
        "dng", "cr3", "cr2", "arw", "nef", "raf", "orf", "rw2", "srw", "pef", "iiq", "3fr", "raw",
        "avif", "jxl", "gif",
    ])

    private nonisolated static func isScrubbable(ext: String, format: ExportFormatOption) -> Bool {
        let e = ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !e.isEmpty else { return false }
        if format == .original {
            return scrubbableInOriginalExts.contains(e)
        }
        return transcodeConvertibleImageExts.contains(e)
    }

    private nonisolated static func isConvertibleBySwitchingFormat(ext: String) -> Bool {
        let e = ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !e.isEmpty else { return false }
        return !scrubbableInOriginalExts.contains(e) && transcodeConvertibleImageExts.contains(e)
    }

    private var anyPrivacyScrubEnabled: Bool {
        stripEXIF || stripGPS || stripAIPrompt
    }

    private var unscrubbableBriefs: [ItemBrief] {
        guard anyPrivacyScrubEnabled else { return [] }
        return sourceBriefs.filter { !Self.isScrubbable(ext: $0.ext, format: format) }
    }

    private var convertibleUnscrubbableBriefs: [ItemBrief] {
        unscrubbableBriefs.filter { Self.isConvertibleBySwitchingFormat(ext: $0.ext) }
    }

    private var scrubbableBriefsCount: Int {
        max(0, sourceBriefs.count - unscrubbableBriefs.count)
    }

    private var unscrubbableExtSummary: String {
        var counts: [String: Int] = [:]
        for b in unscrubbableBriefs {
            let key = b.ext.isEmpty ? TroveL10n.t("export.unknown_fmt", fallback: "未知格式") : b.ext.uppercased()
            counts[key, default: 0] += 1
        }
        return counts
            .sorted { a, b in
                if a.value != b.value { return a.value > b.value }
                return a.key < b.key
            }
            .prefix(6)
            .map { "\($0.key) ×\($0.value)" }
            .joined(separator: TroveL10n.t("export.list_sep", fallback: "、"))
    }

    private var privacyExportBlocked: Bool {
        guard anyPrivacyScrubEnabled && !unscrubbableBriefs.isEmpty else { return false }
        switch unscrubbablePrivacyPolicy {
        case .undecided:
            return true
        case .skipUnsupported:
            return scrubbableBriefsCount == 0
        case .allowUnstripped:
            return false
        }
    }

    private var isCustomSizeInvalid: Bool {
        guard resizeEnabled && resizePreset == .custom else { return false }
        let trimmed = customMaxSizeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let v = Int(trimmed), v >= 16, v <= 16384 else { return true }
        return false
    }

    private var canExportFiles: Bool {
        !targetItemIds.isEmpty
            && destinationURL != nil
            && !isExporting
            && !isCustomSizeInvalid
            && !privacyExportBlocked
            && !appState.isInPlaceOfflineReadOnly
    }

    private var filenamePreviews: [String] {
        sourceBriefs.prefix(3).enumerated().map { idx, brief in
            let exif = appState.itemIndex(forItemId: brief.id).flatMap { appState.libHandle?.itemExif(itemIdx: $0) }
            let stem = Self.renderFilenameStem(
                template: filenameTemplate,
                brief: brief,
                exif: exif,
                seqIndex: idx + 1
            )
            let ext = resolvedOutputExtension(forOriginalExt: brief.ext)
            return ext.isEmpty ? stem : "\(stem).\(ext)"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if targetItemIds.isEmpty {
                TroveEmptyStateView(
                    TroveL10n.t("export.empty.title", fallback: "未选中可导出的素材"),
                    systemImage: "square.and.arrow.up",
                    description: Text(TroveL10n.t("export.empty.desc", fallback: "请先在画布中选中一个或多个素材，或向暂存架添加素材后再导出。"))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if appState.isInPlaceOfflineReadOnly {
                            AIWarningBanner(appState.readOnlyReasonMessage)
                        }

                        summaryCard

                        if mode == .files {
                            if appState.isApplePhotosLibrary {
                                applePhotosVersionCard
                            }
                            presetsCard
                            formatAndQualityCard
                            filenameTemplateCard
                            privacyAndColorCard
                            destinationCard
                        } else {
                            contactSheetConfigCard
                        }

                        if let err = errorMessage {
                            AIWarningBanner(err)
                        }

                        if let res = exportResult, mode == .files {
                            resultSummaryCard(res)
                        }

                        if let pdfURL = lastContactSheetURL, mode == .contactSheet {
                            contactSheetResultCard(pdfURL)
                        }
                    }
                    .padding(20)
                }
            }

            Divider()
            footerBar
        }
        .frame(width: 660, height: 670)
        .onAppear {
            if contactTitle.isEmpty {
                contactTitle = TroveL10n.f("export.cs.default_title", fallback: "%@ · 素材联系表", appState.libraryName)
            }
            if exportController.isExporting {
                mode = exportController.activeMode
            }
        }
        .troveOnChange(of: format) { _, _ in
            unscrubbablePrivacyPolicy = .undecided
        }
        .troveOnChange(of: stripEXIF) { _, _ in
            unscrubbablePrivacyPolicy = .undecided
        }
        .troveOnChange(of: stripGPS) { _, _ in
            unscrubbablePrivacyPolicy = .undecided
        }
        .troveOnChange(of: stripAIPrompt) { _, _ in
            unscrubbablePrivacyPolicy = .undecided
        }
        .troveOnChange(of: targetItemIds) { _, _ in
            unscrubbablePrivacyPolicy = .undecided
        }
        .sheet(isPresented: $showSavePresetPrompt) {
            TextInputSheet(
                title: TroveL10n.t("export.preset.save_title", fallback: "保存当前导出预设"),
                placeholder: TroveL10n.t("export.preset.save_ph", fallback: "预设名称（如：社媒竖图去定位）"),
                confirmTitle: TroveL10n.t("export.preset.save_btn", fallback: "保存预设"),
                width: 340,
                allowEmpty: false,
                text: $newPresetName,
                onCancel: { showSavePresetPrompt = false },
                onConfirm: {
                    let clean = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !clean.isEmpty else { return }
                    let preset = currentAsPreset(id: "usr_\(UUID().uuidString.prefix(8))", name: clean)
                    saveCustomPresets(customPresets + [preset])
                    selectedPresetId = preset.id
                    showSavePresetPrompt = false
                }
            )
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        ZStack {
            HStack(spacing: 12) {
                Image(systemName: mode == .files ? "square.and.arrow.up" : "doc.richtext")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .symbolRenderingMode(.hierarchical)

                Text(explicitItemIds != nil
                    ? TroveL10n.t("export.title.shelf", fallback: "导出暂存架素材")
                    : TroveL10n.t("export.title.center", fallback: "导出中心"))
                    .font(.headline)

                Spacer()

                Button(
                    isExporting
                        ? TroveL10n.t("action.run_in_background", fallback: "后台继续")
                        : TroveL10n.t("common.close", fallback: "关闭")
                ) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .help(
                    isExporting
                        ? TroveL10n.t("export.header.close_bg_help", fallback: "关闭窗口（导出将在后台继续运行）")
                        : TroveL10n.t("common.close", fallback: "关闭")
                )
            }

            Picker(TroveL10n.t("export.mode.label", fallback: "导出模式"), selection: $mode) {
                ForEach(ExportSheetMode.allCases) { m in
                    Text(m.label).tag(m)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .disabled(isExporting)
            .accessibilityLabel(TroveL10n.t("export.mode.a11y", fallback: "切换文件转码导出与联系表 PDF 模式"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Summary Card

    private var summaryCard: some View {
        let previewBriefs = Array(sourceBriefs.prefix(7))
        return AISurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(TroveL10n.t("export.summary.title", fallback: "待导出素材"))
                        .font(.subheadline.weight(.semibold))
                    AIStatusBadge(TroveL10n.f("export.summary.count", fallback: "%@ 项", TroveFormat.count(targetItemIds.count)), style: .accent)
                    if estimatedSourceBytes > 0 {
                        AIStatusBadge(TroveL10n.f("export.summary.size", fallback: "原文件约 %@", TroveFormat.bytes(estimatedSourceBytes)), style: .neutral)
                    }
                    Spacer()
                }

                if appState.isICloudLibrary {
                    let cloudOnlyIds = targetItemIds.filter { appState.cloudResidency(forItemId: $0).isCloudOnly }
                    if !cloudOnlyIds.isEmpty {
                        HStack(spacing: 7) {
                            Image(systemName: "icloud.and.arrow.down")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                            Text(TroveL10n.f("export.summary.icloud_hint", fallback: "包含 %d 个仅云端素材，开始导出前将自动从 iCloud 下载原文件。", cloudOnlyIds.count))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                }

                if !previewBriefs.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(previewBriefs, id: \.id) { brief in
                            let path: String? = {
                                guard let idx = appState.itemIndex(forItemId: brief.id) else { return nil }
                                return appState.libHandle?.thumbPath(itemIdx: idx)
                                    ?? appState.libHandle?.originalPath(itemIdx: idx)
                            }()
                            AsyncItemThumbnailView(itemId: brief.id, path: path, maxPixel: 96)
                                .frame(width: 40, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                                )
                                .help(brief.name)
                        }
                        if targetItemIds.count > previewBriefs.count {
                            Text("+\(targetItemIds.count - previewBriefs.count)")
                                .font(.caption.monospacedDigit().weight(.medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 40, height: 40)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        Spacer()
                    }
                }
            }
        }
    }

    // MARK: - Apple Photos Version Card

    private var applePhotosVersionCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    AISectionHeader(TroveL10n.t("apple_photos.export.version_title", fallback: "Apple 照片导出版本"))
                    Spacer()
                    Picker(
                        TroveL10n.t("apple_photos.export.version_title", fallback: "Apple 照片导出版本"),
                        selection: $applePhotosVersion
                    ) {
                        ForEach(ApplePhotosVersionMode.allCases) { ver in
                            Text(ver.shortLabel).tag(ver)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 170)
                    .disabled(isExporting)
                }
                Text(applePhotosVersion.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Presets Card

    private var presetsCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    AISectionHeader(TroveL10n.t("export.preset.title", fallback: "导出预设"))
                    Spacer()
                    Button {
                        newPresetName = ""
                        showSavePresetPrompt = true
                    } label: {
                        Label(TroveL10n.t("export.preset.add", fallback: "存为预设…"), systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isExporting)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(allPresets) { preset in
                            let isActive = selectedPresetId == preset.id
                            let isCustom = customPresets.contains(where: { $0.id == preset.id })
                            HStack(spacing: 4) {
                                Button {
                                    applyPreset(preset)
                                } label: {
                                    Text(presetDisplayName(preset))
                                        .font(.caption.weight(isActive ? .semibold : .regular))
                                        .foregroundStyle(isActive ? Color.accentColor : Color.primary)
                                }
                                .buttonStyle(.plain)

                                if isCustom {
                                    let deletePresetLabel = TroveL10n.t("export.preset.delete_help", fallback: "删除自定义预设")
                                    Button {
                                        saveCustomPresets(customPresets.filter { $0.id != preset.id })
                                        if selectedPresetId == preset.id { selectedPresetId = "" }
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 8.5, weight: .bold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(deletePresetLabel)
                                    .help(deletePresetLabel)
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4.5)
                            .background(
                                isActive ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.055),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    isActive ? Color.accentColor.opacity(0.4) : Color.primary.opacity(0.10),
                                    lineWidth: 0.6
                                )
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Format & Transform Settings

    private var formatAndQualityCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    AISectionHeader(TroveL10n.t("export.fmt.title", fallback: "输出格式"))
                    Picker(TroveL10n.t("export.fmt.title", fallback: "输出格式"), selection: $format) {
                        ForEach(ExportFormatOption.allCases) { opt in
                            Text(formatShortLabel(opt)).tag(opt)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .accessibilityLabel(TroveL10n.t("export.fmt.a11y", fallback: "选择输出图像格式"))

                    if format == .original {
                        Toggle(TroveL10n.t("export.fmt.keep_orig_resize", fallback: "缩放时保持原格式（JPEG/PNG/HEIC/WebP 原地缩放，非图像原样复制）"), isOn: $keepOriginalFormatOnResize)
                            .toggleStyle(.checkbox)
                            .font(.caption)
                    } else {
                        Text(formatDescription(format))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                AISurfaceDivider(inset: 0)

                VStack(alignment: .leading, spacing: 8) {
                    AISectionHeader(
                        TroveL10n.t("export.resize.title", fallback: "长边尺寸限制"),
                        subtitle: resizeEnabled
                            ? TroveL10n.t("export.resize.sub_on", fallback: "超过设定值时按原比例缩小，不放大")
                            : TroveL10n.t("export.resize.sub_off", fallback: "勾选「缩放时保持原格式」或选择目标格式以启用缩放")
                    )

                    Picker(TroveL10n.t("export.resize.title", fallback: "长边尺寸限制"), selection: $resizePreset) {
                        ForEach(ExportResizePreset.allCases) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .disabled(!resizeEnabled)

                    if resizePreset == .custom && resizeEnabled {
                        HStack(spacing: 8) {
                            Text(TroveL10n.t("export.resize.custom_label", fallback: "自定义长边像素"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField(TroveL10n.t("export.resize.custom_ph", fallback: "例如 1600"), text: $customMaxSizeText)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .frame(width: 110)
                            Text(TroveL10n.t("export.resize.custom_range", fallback: "px（范围 16–16384）"))
                                .font(.caption2)
                                .foregroundStyle(isCustomSizeInvalid ? Color.red : Color.secondary)
                            Spacer()
                        }
                    }
                }
                .opacity(resizeEnabled ? 1.0 : 0.55)

                if format.supportsQuality || (format == .original && keepOriginalFormatOnResize) {
                    AISurfaceDivider(inset: 0)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(TroveL10n.t("export.quality.title", fallback: "有损图像画质"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Int(quality.rounded()))%")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                        Slider(value: $quality, in: 10...100, step: 1)
                            .controlSize(.small)
                            .accessibilityLabel(TroveL10n.t("export.quality.title", fallback: "有损图像画质"))
                            .accessibilityValue("\(Int(quality.rounded()))%")
                    }
                }

                AISurfaceDivider(inset: 0)

                HStack(spacing: 18) {
                    Toggle(TroveL10n.t("export.opt.preserve_folders", fallback: "保留文件夹层级结构"), isOn: $preserveFolders)
                        .toggleStyle(.checkbox)
                        .font(.callout)
                    Toggle(TroveL10n.t("export.opt.overwrite", fallback: "覆盖同名文件"), isOn: $overwriteExisting)
                        .toggleStyle(.checkbox)
                        .font(.callout)
                }
            }
        }
    }

    // MARK: - Filename Template Card

    private var filenameTemplateCard: some View {
        let tokens = ["{name}", "{date}", "{camera}", "{seq}", "{w}x{h}", "{id}"]
        return AISurfaceCard {
            VStack(alignment: .leading, spacing: 8) {
                AISectionHeader(
                    TroveL10n.t("export.tpl.title", fallback: "文件名模板"),
                    subtitle: TroveL10n.t("export.tpl.sub", fallback: "自动生成规范交付文件名")
                )

                TextField("{name}", text: $filenameTemplate)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .accessibilityLabel(TroveL10n.t("export.tpl.title", fallback: "文件名模板"))

                HStack(spacing: 5) {
                    ForEach(tokens, id: \.self) { tok in
                        Button(tok) {
                            if filenameTemplate.isEmpty {
                                filenameTemplate = tok
                            } else {
                                filenameTemplate += "_\(tok)"
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    Spacer()
                    if filenameTemplate != "{name}" {
                        Button(TroveL10n.t("action.reset", fallback: "重置")) { filenameTemplate = "{name}" }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if !filenamePreviews.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(TroveL10n.t("export.tpl.preview", fallback: "命名预览："))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        ForEach(Array(filenamePreviews.enumerated()), id: \.offset) { _, preview in
                            Text("• \(preview)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Privacy Scrubbing & Color Profile Card

    private var privacyAndColorCard: some View {
        let anyPrivacy = anyPrivacyScrubEnabled
        let unscrubbable = unscrubbableBriefs
        let convertible = convertibleUnscrubbableBriefs
        let scrubbableCount = scrubbableBriefsCount
        return AISurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    AISectionHeader(
                        TroveL10n.t("export.privacy.title", fallback: "隐私脱敏与色域管理"),
                        subtitle: TroveL10n.t("export.privacy.sub", fallback: "公开发布前一键清除敏感元数据")
                    )
                    Spacer()
                    Button(anyPrivacy
                        ? TroveL10n.t("export.privacy.clear_off", fallback: "取消脱敏")
                        : TroveL10n.t("export.privacy.strip_all", fallback: "一键全清隐私")) {
                        let next = !anyPrivacy
                        stripEXIF = next
                        stripGPS = next
                        stripAIPrompt = next
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                HStack(spacing: 16) {
                    Toggle(TroveL10n.t("export.privacy.exif", fallback: "剥离 EXIF 拍摄信息"), isOn: $stripEXIF)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                    Toggle(TroveL10n.t("export.privacy.gps", fallback: "剥离 GPS 地理位置"), isOn: $stripGPS)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                    Toggle(TroveL10n.t("export.privacy.ai", fallback: "剥离 AI Prompt / 工作流"), isOn: $stripAIPrompt)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                }

                if anyPrivacy && !unscrubbable.isEmpty {
                    unscrubbablePrivacyWarningBanner(
                        unscrubbableCount: unscrubbable.count,
                        convertibleCount: convertible.count,
                        scrubbableCount: scrubbableCount
                    )
                }

                AISurfaceDivider(inset: 0)

                HStack {
                    Text(TroveL10n.t("export.color.title", fallback: "输出色彩配置文件"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker(TroveL10n.t("export.color.title", fallback: "输出色彩配置文件"), selection: $colorProfile) {
                        ForEach(ExportColorProfileOption.allCases) { opt in
                            Text(colorProfileLabel(opt)).tag(opt)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 190)
                    .accessibilityLabel(TroveL10n.t("export.color.title", fallback: "输出色彩配置文件"))
                }
            }
        }
    }

    private func unscrubbablePrivacyWarningBanner(
        unscrubbableCount: Int,
        convertibleCount: Int,
        scrubbableCount: Int
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.subheadline)
                    .foregroundStyle(Color.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text(TroveL10n.f("export.privacy.block_title", fallback: "隐私保护拦截：%d 个所选文件在当前格式下无法剥离 GPS/EXIF 元数据", unscrubbableCount))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(format == .original
                        ? TroveL10n.f("export.privacy.block_orig", fallback: "涉及格式：%@。RAW（DNG/CR3/ARW/NEF/RAF/ORF/RW2）、视频（MP4/MOV/MKV/WebM/AVI）、AVIF、JXL、GIF 等在「原图」模式下无法清除元数据，已阻止静默导出。", unscrubbableExtSummary)
                        : TroveL10n.f("export.privacy.block_transcode", fallback: "涉及格式：%@。视频与非图像格式无法通过 ImageIO 转码剥离元数据，已阻止静默导出。", unscrubbableExtSummary))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if format == .original && convertibleCount > 0 {
                HStack(spacing: 6) {
                    Text(TroveL10n.f("export.privacy.convert_hint", fallback: "转码脱敏（可处理 %d 项）：", convertibleCount))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    Button(TroveL10n.t("export.privacy.to_jpeg", fallback: "转为 JPEG")) { format = .jpeg }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    Button(TroveL10n.t("export.privacy.to_png", fallback: "转为 PNG")) { format = .png }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    Button(TroveL10n.t("export.privacy.to_heic", fallback: "转为 HEIC")) { format = .heic }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                if scrubbableCount > 0 {
                    Button {
                        unscrubbablePrivacyPolicy = (unscrubbablePrivacyPolicy == .skipUnsupported) ? .undecided : .skipUnsupported
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: unscrubbablePrivacyPolicy == .skipUnsupported ? "checkmark.circle.fill" : "circle")
                                .font(.caption)
                                .foregroundStyle(unscrubbablePrivacyPolicy == .skipUnsupported ? Color.accentColor : Color.secondary)
                            Text(TroveL10n.f("export.privacy.opt_skip", fallback: "跳过这 %d 个不可脱敏文件，仅导出其余 %d 个已脱敏项", unscrubbableCount, scrubbableCount))
                                .font(.caption2)
                                .foregroundStyle(.primary)
                        }
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    unscrubbablePrivacyPolicy = (unscrubbablePrivacyPolicy == .allowUnstripped) ? .undecided : .allowUnstripped
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: unscrubbablePrivacyPolicy == .allowUnstripped ? "checkmark.circle.fill" : "circle")
                            .font(.caption)
                            .foregroundStyle(unscrubbablePrivacyPolicy == .allowUnstripped ? Color.orange : Color.secondary)
                        Text(TroveL10n.f("export.privacy.opt_allow", fallback: "确认风险，仍原样导出这 %d 个未脱敏原文件（可能含 GPS/EXIF）", unscrubbableCount))
                            .font(.caption2)
                            .foregroundStyle(.primary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.11), in: shape)
        .overlay(shape.strokeBorder(Color.orange.opacity(0.42), lineWidth: 0.8))
    }

    // MARK: - Contact Sheet PDF Configuration Card

    private var contactSheetConfigCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                AISectionHeader(TroveL10n.t("export.cs.title", fallback: "联系表 PDF 排版"))

                HStack(spacing: 10) {
                    Text(TroveL10n.t("export.cs.header", fallback: "页眉标题"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 64, alignment: .leading)
                    TextField(TroveL10n.t("export.cs.header_ph", fallback: "例如：人物样片初选"), text: $contactTitle)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                }

                HStack(spacing: 16) {
                    HStack(spacing: 8) {
                        Text(TroveL10n.t("export.cs.cols", fallback: "每行列数"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Picker(TroveL10n.t("export.cs.cols", fallback: "每行列数"), selection: $contactColumns) {
                            Text(TroveL10n.f("export.cs.col_n", fallback: "%d 列", 3)).tag(3)
                            Text(TroveL10n.f("export.cs.col_n", fallback: "%d 列", 4)).tag(4)
                            Text(TroveL10n.f("export.cs.col_n", fallback: "%d 列", 5)).tag(5)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 170)
                    }

                    HStack(spacing: 8) {
                        Text(TroveL10n.t("export.cs.paper", fallback: "纸张尺寸"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Picker(TroveL10n.t("export.cs.paper", fallback: "纸张尺寸"), selection: $contactPaper) {
                            ForEach(ContactSheetPaper.allCases) { p in
                                Text(p.label).tag(p)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 145)
                    }
                }

                AISurfaceDivider(inset: 0)

                HStack(spacing: 16) {
                    Toggle(TroveL10n.t("export.cs.show_name", fallback: "显示文件名"), isOn: $contactShowFilename)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                    Toggle(TroveL10n.t("export.cs.show_meta", fallback: "显示评分与分辨率"), isOn: $contactShowRatingAndDims)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                    Toggle(TroveL10n.t("export.cs.show_exif", fallback: "显示 EXIF 摘要"), isOn: $contactShowExif)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                }

                let perPage = contactColumns * (contactPaper == .a4Landscape ? 3 : 4)
                let estPages = max(1, Int(ceil(Double(targetItemIds.count) / Double(max(1, perPage)))))
                Text(TroveL10n.f("export.cs.est_pages", fallback: "预计生成 %d 页 PDF（每页最多 %d 张缩略图）", estPages, perPage))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func contactSheetResultCard(_ url: URL) -> some View {
        AISurfaceCard {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(TroveL10n.t("export.cs.done", fallback: "联系表 PDF 已生成"))
                        .font(.subheadline.weight(.semibold))
                    Text(url.path)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button(TroveL10n.t("export.cs.open_pdf", fallback: "打开 PDF")) {
                    NSWorkspace.shared.open(url)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button(TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示")) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
    }

    // MARK: - Destination Card

    private var destinationCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 8) {
                AISectionHeader(TroveL10n.t("export.dest.title", fallback: "目标目录"))
                HStack(spacing: 10) {
                    Image(systemName: "folder.fill")
                        .font(.subheadline)
                        .foregroundStyle(Color.accentColor)

                    if let url = destinationURL {
                        Text(url.path)
                            .font(.caption.monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    } else {
                        Text(TroveL10n.t("export.dest.none", fallback: "尚未选择导出目录"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 6)

                    Button(TroveL10n.t("export.dest.choose", fallback: "选择目录…")) {
                        chooseDestinationDirectory()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isExporting)
                }
            }
        }
    }

    // MARK: - Result Summary Card

    private func resultSummaryCard(_ res: ExportTransformResult) -> some View {
        let allGood = res.failedCount == 0 && res.exportedCount > 0
        return AISurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: allGood ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(allGood ? Color.green : Color.orange)
                    Text(TroveL10n.t("export.res.title", fallback: "导出完成"))
                        .font(.subheadline.weight(.semibold))
                    AIStatusBadge(TroveL10n.f("export.res.ok", fallback: "成功 %d 项", res.exportedCount), style: res.exportedCount > 0 ? .active : .neutral)
                    if res.failedCount > 0 {
                        AIStatusBadge(TroveL10n.f("export.res.failed", fallback: "失败 %d", res.failedCount), style: .warning)
                    }
                    if res.skippedCount > 0 {
                        AIStatusBadge(TroveL10n.f("export.res.skipped", fallback: "跳过 %d", res.skippedCount), style: .neutral)
                    }
                    if res.totalBytes > 0 {
                        Text(TroveFormat.bytesU64(res.totalBytes))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        revealExportResultInFinder(res)
                    } label: {
                        Label(TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示"), systemImage: "folder")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                if !res.items.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(res.items.prefix(5)) { item in
                            HStack(spacing: 8) {
                                Text(item.name)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                if item.dstWidth > 0 && item.dstHeight > 0 {
                                    Text("\(item.dstWidth)×\(item.dstHeight)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Text(TroveFormat.bytesU64(item.bytes))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        if res.items.count > 5 {
                            Text(TroveL10n.f("export.res.more", fallback: "以及其余 %d 个导出文件…", res.items.count - 5))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                if !res.notes.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(res.notes.prefix(3), id: \.self) { note in
                            Text("• \(note)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !res.errors.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(res.errors.prefix(3), id: \.self) { err in
                            Text("• \(err)")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Footer (Progress + Cancel + Action)

    private var footerBar: some View {
        HStack(spacing: 10) {
            if isExporting {
                ProgressView(
                    value: exportTotalCount > 0 ? Double(exportDoneCount) / Double(exportTotalCount) : 0
                )
                .progressViewStyle(.linear)
                .frame(width: 140)
                Text("\(exportDoneCount)/\(exportTotalCount) \(currentFileLabel)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else if mode == .files, let res = exportResult {
                Text(TroveL10n.f("export.footer.saved_to", fallback: "已输出至 %@", URL(fileURLWithPath: res.outDir).lastPathComponent))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            if isExporting {
                Button(TroveL10n.t("export.footer.cancel", fallback: "取消导出"), role: .destructive) {
                    exportController.cancelExport()
                }
                .buttonStyle(.bordered)

                Button(TroveL10n.t("action.run_in_background", fallback: "后台继续")) {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            } else if mode == .files {
                if let res = exportResult {
                    Button(TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示")) {
                        revealExportResultInFinder(res)
                    }
                    .buttonStyle(.bordered)
                }

                Button(TroveL10n.f("export.footer.start", fallback: "开始导出 (%d)", targetItemIds.count)) {
                    runProFileExport()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canExportFiles)
            } else {
                Button(TroveL10n.f("export.footer.cs_start", fallback: "导出联系表 PDF (%d)…", targetItemIds.count)) {
                    runContactSheetPDFExport()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(targetItemIds.isEmpty || appState.isInPlaceOfflineReadOnly)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - Helpers

    private func formatShortLabel(_ opt: ExportFormatOption) -> String {
        switch opt {
        case .original: return TroveL10n.t("export.fmt.original", fallback: "原图")
        case .jpeg, .png, .webp, .heic: return opt.shortLabel
        }
    }

    private func colorProfileLabel(_ opt: ExportColorProfileOption) -> String {
        switch opt {
        case .preserve: return TroveL10n.t("export.color.preserve", fallback: "保留原色域")
        case .srgb: return TroveL10n.t("export.color.srgb", fallback: "转换至 sRGB")
        case .displayP3: return TroveL10n.t("export.color.p3", fallback: "转换至 Display P3")
        }
    }

    private func presetDisplayName(_ preset: ExportPreset) -> String {
        switch preset.id {
        case "web_share_clean":
            return TroveL10n.t("export.preset.web_share", fallback: "社媒安全分享 (WebP · 去隐私)")
        case "print_p3_full":
            return TroveL10n.t("export.preset.print_p3", fallback: "印刷/展示高画质 (JPEG 95 · P3)")
        case "client_proof_resize":
            return TroveL10n.t("export.preset.client_proof", fallback: "客户审片小样 (原格式缩图 1600 px)")
        default:
            return preset.name
        }
    }

    private func formatDescription(_ opt: ExportFormatOption) -> String {
        switch opt {
        case .original: return TroveL10n.t("export.fmt.desc_orig", fallback: "直接拷贝原始文件（含视频、RAW、PSD、PDF 等全格式），零重编码损耗。")
        case .jpeg: return TroveL10n.t("export.fmt.desc_jpeg", fallback: "通用高兼容有损格式，适合分享与网页发布（非图片文件自动回退原文件拷贝）。")
        case .png: return TroveL10n.t("export.fmt.desc_png", fallback: "无损压缩格式，完整保留透明通道与锐利边缘。")
        case .webp: return TroveL10n.t("export.fmt.desc_webp", fallback: "现代高压缩比格式，适合 Web 交付。")
        case .heic: return TroveL10n.t("export.fmt.desc_heic", fallback: "Apple 原生高效图像格式，同等画质下体积更小。")
        }
    }

    private func applyPreset(_ preset: ExportPreset) {
        selectedPresetId = preset.id
        switch preset.format.lowercased() {
        case "jpg", "jpeg": format = .jpeg
        case "png": format = .png
        case "webp": format = .webp
        case "heic": format = .heic
        default: format = .original
        }
        quality = Double(max(10, min(100, preset.quality)))
        keepOriginalFormatOnResize = preset.keepOriginalFormatOnResize
        if preset.maxEdge <= 0 {
            resizePreset = .original
        } else if preset.maxEdge == 2048 {
            resizePreset = .px2048
        } else if preset.maxEdge == 1280 {
            resizePreset = .px1280
        } else if preset.maxEdge == 800 {
            resizePreset = .px800
        } else {
            resizePreset = .custom
            customMaxSizeText = "\(preset.maxEdge)"
        }
        filenameTemplate = preset.filenameTemplate.isEmpty ? "{name}" : preset.filenameTemplate
        stripEXIF = preset.stripEXIF
        stripGPS = preset.stripGPS
        stripAIPrompt = preset.stripAIPrompt
        colorProfile = preset.colorProfile
        overwriteExisting = preset.overwrite
    }

    private func currentAsPreset(id: String, name: String) -> ExportPreset {
        ExportPreset(
            id: id,
            name: name,
            format: format.rawValue,
            quality: Int(quality.rounded()),
            maxEdge: resolvedMaxSize ?? 0,
            keepOriginalFormatOnResize: keepOriginalFormatOnResize,
            filenameTemplate: filenameTemplate,
            stripEXIF: stripEXIF,
            stripGPS: stripGPS,
            stripAIPrompt: stripAIPrompt,
            colorProfile: colorProfile,
            overwrite: overwriteExisting
        )
    }

    private func resolvedOutputExtension(forOriginalExt origExt: String) -> String {
        let low = origExt.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch format {
        case .original: return low
        case .jpeg: return Self.transcodeConvertibleImageExts.contains(low) ? "jpg" : low
        case .png: return Self.transcodeConvertibleImageExts.contains(low) ? "png" : low
        case .webp: return Self.transcodeConvertibleImageExts.contains(low) ? "webp" : low
        case .heic: return Self.transcodeConvertibleImageExts.contains(low) ? "heic" : low
        }
    }

    private static func renderFilenameStem(
        template: String,
        brief: ItemBrief,
        exif: ItemExifInfo?,
        seqIndex: Int
    ) -> String {
        BackgroundExportController.renderFilenameStem(
            template: template,
            brief: brief,
            exif: exif,
            seqIndex: seqIndex
        )
    }

    private nonisolated static func sanitizeFolderSegment(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for ch in ["<", ">", ":", "\"", "/", "\\", "|", "?", "*", "\0"] {
            s = s.replacingOccurrences(of: ch, with: "_")
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if s.isEmpty || s == "." || s == ".." {
            return ""
        }
        return s
    }

    /// Builds a full nested folder relative path map (`folderId -> ["Parent", "Child"]`) matching
    /// Rust `export::build_folder_rel_paths`, walking `folderTree` and falling back to `flatFolders`.
    private static func buildFolderPathMap(
        folderTree: [FolderTreeNode],
        flatFolders: [FlatFolderItem]
    ) -> [String: [String]] {
        var map: [String: [String]] = [:]

        func walk(_ nodes: [FolderTreeNode], prefix: [String]) {
            for node in nodes {
                let seg = sanitizeFolderSegment(node.name)
                let segVal = seg.isEmpty ? sanitizeFolderSegment(node.id) : seg
                let nextPrefix = segVal.isEmpty ? prefix : (prefix + [segVal])
                if !nextPrefix.isEmpty {
                    map[node.id] = nextPrefix
                }
                if !node.children.isEmpty {
                    walk(node.children, prefix: nextPrefix)
                }
            }
        }
        walk(folderTree, prefix: [])

        // Fallback for any folder not present in `folderTree` (reconstruct hierarchy from DFS depth or fsRelDir).
        var depthStack: [(depth: Int, seg: String)] = []
        for flat in flatFolders {
            let seg = sanitizeFolderSegment(flat.name)
            while let last = depthStack.last, last.depth >= flat.depth {
                depthStack.removeLast()
            }
            if !seg.isEmpty {
                depthStack.append((flat.depth, seg))
            }
            if map[flat.id] == nil {
                if let rel = flat.fsRelDir, !rel.isEmpty {
                    let parts = rel.split(separator: "/").map { sanitizeFolderSegment(String($0)) }.filter { !$0.isEmpty }
                    if !parts.isEmpty {
                        map[flat.id] = parts
                        continue
                    }
                }
                let stackPath = depthStack.map(\.seg)
                if !stackPath.isEmpty {
                    map[flat.id] = stackPath
                }
            }
        }
        return map
    }

    private func chooseDestinationDirectory() {
        if let url = TroveFilePanel.chooseDirectory(
            message: TroveL10n.t("export.panel.dest_msg", fallback: "选择用于保存导出素材的目标文件夹"),
            prompt: TroveL10n.t("export.panel.dest_prompt", fallback: "选择导出目录"),
            initialDirectory: destinationURL
        ) {
            destinationURL = url
            if appState.shouldPersistUserPreferences {
                UserDefaults.standard.set(url.path, forKey: Self.lastDirDefaultsKey)
            }
        }
    }

    // MARK: - Pro File Export 2.0 & Contact Sheet PDF Delegation (Detached via `exportController`)

    private func runProFileExport() {
        guard let outDir = destinationURL else { return }
        let params = BackgroundExportController.FileExportParams(
            outDir: outDir,
            targetItemIds: targetItemIds,
            explicitItemIds: explicitItemIds,
            format: format,
            maxEdge: resolvedMaxSize,
            keepOriginalFormatOnResize: keepOriginalFormatOnResize,
            qualityPercent: quality,
            preserveFolders: preserveFolders,
            filenameTemplate: filenameTemplate,
            stripEXIF: stripEXIF,
            stripGPS: stripGPS,
            stripAIPrompt: stripAIPrompt,
            privacyPolicy: unscrubbablePrivacyPolicy,
            colorProfile: colorProfile,
            overwriteExisting: overwriteExisting,
            applePhotosVersion: applePhotosVersion
        )
        exportController.startFileExport(params: params, appState: appState)
    }

    private func runContactSheetPDFExport() {
        guard let lib = appState.libHandle, !targetItemIds.isEmpty else { return }
        let safeTitle = (contactTitle.isEmpty ? appState.libraryName : contactTitle)
            .replacingOccurrences(of: "/", with: "_")
        guard let pdfURL = TroveFilePanel.saveFile(
            title: TroveL10n.t("export.cs.panel_title", fallback: "导出联系表 PDF"),
            defaultName: "\(safeTitle).pdf",
            allowedContentTypes: [.pdf]
        ) else { return }

        let libPathSnap = appState.libraryPath
        if !libPathSnap.isEmpty && ImportPipelineController.isSameOrInsideLibrary(pdfURL, libraryPath: libPathSnap) {
            errorMessage = TroveL10n.t("export.cs.err_inside_lib", fallback: "联系表 PDF 不能保存在当前资源库目录内")
            return
        }

        var entries: [BackgroundContactSheetEntry] = []
        for iid in targetItemIds {
            guard let idx = appState.itemIndex(forItemId: iid),
                  let brief = lib.itemBrief(itemIdx: idx)
            else { continue }
            let rawThumb = lib.thumbPath(itemIdx: idx)
            let rawOrig = lib.originalPath(itemIdx: idx)
            let resolvedPath: String? = {
                if let tp = rawThumb, !tp.isEmpty {
                    if ApplePhotosURI.isApplePhotosPath(tp) || FileManager.default.fileExists(atPath: tp) {
                        return tp
                    }
                }
                if let op = rawOrig, !op.isEmpty {
                    return op
                }
                return nil
            }()
            guard let path = resolvedPath else { continue }
            let w = Int((brief.width ?? 0).rounded())
            let h = Int((brief.height ?? 0).rounded())
            let dims = (w > 0 && h > 0) ? "\(w)×\(h)" : ""
            let exif = contactShowExif ? lib.itemExif(itemIdx: idx) : nil
            let exifSummary = [exif?.camera, exif?.lens, exif?.iso.map { "ISO \(Int($0))" }].compactMap { $0 }.joined(separator: " · ")
            entries.append(BackgroundContactSheetEntry(
                id: iid,
                name: brief.name,
                path: path,
                dimsText: dims,
                star: brief.star ?? 0,
                exifText: exifSummary
            ))
        }

        exportController.startContactSheetPDFExport(
            entries: entries,
            pdfURL: pdfURL,
            pageSize: contactPaper.pageSizePoints,
            columns: contactColumns,
            title: contactTitle.isEmpty ? appState.libraryName : contactTitle,
            showFilename: contactShowFilename,
            showRatingAndDims: contactShowRatingAndDims,
            showExif: contactShowExif,
            explicitItemIds: explicitItemIds,
            appState: appState
        )
    }

    private func revealExportResultInFinder(_ res: ExportTransformResult) {
        let fm = FileManager.default
        let fileURLs: [URL] = res.files.prefix(20).compactMap { p in
            let url = p.hasPrefix("/")
                ? URL(fileURLWithPath: p)
                : URL(fileURLWithPath: res.outDir).appendingPathComponent(p)
            return fm.fileExists(atPath: url.path) ? url : nil
        }
        if !fileURLs.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(fileURLs)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: res.outDir)])
        }
    }
}
