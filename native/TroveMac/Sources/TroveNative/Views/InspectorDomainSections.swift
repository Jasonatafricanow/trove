import AppKit
import SwiftUI

// MARK: - Shared Equatable Domain Inspector Primitives

private struct InspectorDomainKVRow: View, Equatable {
    let key: String
    let value: String
    var monospacedDigits: Bool = true
    var selectable: Bool = true

    init(_ key: String, _ value: String, monospacedDigits: Bool = true, selectable: Bool = true) {
        self.key = key
        self.value = value
        self.monospacedDigits = monospacedDigits
        self.selectable = selectable
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(key)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            valueText
        }
    }

    @ViewBuilder
    private var valueText: some View {
        let base = Text(value)
            .font(monospacedDigits ? .caption2.monospacedDigit().weight(.medium) : .caption2.weight(.medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.middle)
        if selectable {
            base.textSelection(.enabled)
        } else {
            base
        }
    }
}

private struct InspectorDomainChip: View, Equatable {
    let text: String
    let tint: Color
    var monospaced: Bool = false

    init(_ text: String, tint: Color, monospaced: Bool = false) {
        self.text = text
        self.tint = tint
        self.monospaced = monospaced
    }

    var body: some View {
        Text(text)
            .font(monospaced ? .system(size: 9.5, weight: .semibold, design: .monospaced) : .system(size: 9.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
    }
}

private struct InspectorStageOpenButton: View, Equatable {
    let itemIdx: UInt32
    let systemImage: String
    let title: String
    let action: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.itemIdx == rhs.itemIdx
            && lhs.systemImage == rhs.systemImage
            && lhs.title == rhs.title
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11))
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5.5)
            .background(TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .troveNoFocusRing()
    }
}

// MARK: - Phase 1 Domain Outbound Actions Bar & Font / Design Source Inspector Sections

struct InspectorPhase1OutboundBar: View {
    let appState: AppState
    @ObservedObject private var fontActivation = FontActivationService.shared

    let itemIdx: UInt32
    let itemId: String
    let itemName: String
    let normExt: String
    let domain: AssetDomain
    let compoundKind: CompoundKind
    let members: [AssetMemberRecord]
    let domainMeta: AssetDomainMetaRecord?
    let originalPath: String?

    private var isSVG: Bool {
        normExt == "svg" && !(originalPath ?? "").isEmpty
    }

    private var isFont: Bool {
        domain == .typography || AssetTaxonomy.fontExts.contains(normExt) || compoundKind == .fontFamily
    }

    private var isRAWCompanion: Bool {
        compoundKind == .rawJpgPair
    }

    private var fontURLs: [URL] {
        var urls: [URL] = []
        var seen = Set<String>()
        if let p = originalPath, !p.isEmpty, seen.insert(p).inserted {
            urls.append(URL(fileURLWithPath: p))
        }
        for m in members {
            if let p = m.resolvedPath, !p.isEmpty, seen.insert(p).inserted {
                urls.append(URL(fileURLWithPath: p))
            }
        }
        return urls
    }

    private var canActivateFont: Bool {
        fontURLs.contains { FontActivationService.isActivatableExtension($0.pathExtension) }
    }

    private var isFontActivated: Bool {
        !itemId.isEmpty && fontActivation.isActivated(assetId: itemId)
    }

    var body: some View {
        if isSVG || isFont || isRAWCompanion {
            TroveGlassDivider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(TroveL10n.t("inspector.outbound.title", fallback: "快捷消费出口"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                if isSVG, let svgPath = originalPath {
                    HStack(spacing: 5) {
                        svgActionButton(title: "SVG", path: svgPath, format: .svg)
                        svgActionButton(title: "React", path: svgPath, format: .reactJSX())
                        svgActionButton(title: "SwiftUI", path: svgPath, format: .swiftUI())
                        svgActionButton(title: "PNG", path: svgPath, format: .crispPNG(targetPixelSize: 1024))
                    }
                }

                if isFont {
                    HStack(spacing: 6) {
                        Button {
                            toggleFontActivation()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: isFontActivated ? "checkmark.circle.fill" : "bolt.circle")
                                    .font(.system(size: 11, weight: .semibold))
                                Text(
                                    isFontActivated
                                        ? TroveL10n.t("font.action.deactivate_temp", fallback: "已临时激活")
                                        : TroveL10n.t("font.action.activate_temp", fallback: "一键临时激活")
                                )
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .foregroundStyle(isFontActivated ? .white : (canActivateFont ? Color.primary : Color.secondary))
                            .background(
                                isFontActivated ? Color.green.opacity(0.84) : TroveGlassTokens.controlSurfaceFill,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                        .troveNoFocusRing()
                        .disabled(!canActivateFont && !isFontActivated)
                        .help(
                            canActivateFont
                                ? TroveL10n.t("font.action.activate_tooltip", fallback: "零拷贝在 macOS 当前会话临时注册，退出 Trove 自动卸载")
                                : TroveL10n.t("font.error.web_font_unsupported", fallback: "Web 字体（WOFF/WOFF2）仅支持试字预览，不支持系统会话激活")
                        )

                        Button {
                            copyFontFaceCSS()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 10.5))
                                Text("@font-face")
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .troveNoFocusRing()
                    }
                }

                if isRAWCompanion {
                    InspectorStageOpenButton(
                        itemIdx: itemIdx,
                        systemImage: "rectangle.lefthalf.inset.filled.arrow.left",
                        title: TroveL10n.t("inspector.outbound.raw_compare", fallback: "在灯箱中对照 RAW 与伴生 JPG")
                    ) { appState.openLightbox(itemIdx: itemIdx) }
                    .equatable()
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func svgActionButton(title: String, path: String, format: SVGOutboundFormat) -> some View {
        Button {
            let ok = SVGOutboundExporter.copyToPasteboard(fromPath: path, format: format, recolor: .original)
            if ok {
                appState.showToast(TroveL10n.f("stage.2d.svg_copied_fmt", fallback: "已复制 %@ 到剪贴板", title), severity: .success)
            } else {
                appState.showToast(TroveL10n.t("stage.2d.svg_copy_failed", fallback: "SVG 导出失败（文件可能已损坏或含不安全节点）"), severity: .warning)
            }
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: 6.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .troveNoFocusRing()
    }

    private func toggleFontActivation() {
        guard !itemId.isEmpty else { return }
        if isFontActivated {
            let count = fontActivation.deactivate(assetId: itemId)
            appState.showToast(TroveL10n.f("font.toast.deactivated", fallback: "已卸载临时字体（%d 个文件）", count), severity: .info)
        } else {
            switch fontActivation.activate(fontURLs: fontURLs, assetId: itemId) {
            case .success(let count):
                appState.showToast(TroveL10n.f("font.toast.activated", fallback: "已临时激活 %d 个字体文件（退出 Trove 自动清理）", count), severity: .success)
            case .failure(let err):
                appState.showToast(err.localizedDescription, severity: .warning)
            }
        }
    }

    private func copyFontFaceCSS() {
        let family = domainMeta?.fontFamily ?? (itemName.isEmpty ? "TroveFont" : itemName)
        let fileName = originalPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "\(family).\(normExt.isEmpty ? "ttf" : normExt)"
        let fmt: String
        switch normExt {
        case "otf": fmt = "opentype"
        case "woff2": fmt = "woff2"
        case "woff": fmt = "woff"
        default: fmt = "truetype"
        }
        let css = """
        @font-face {
          font-family: '\(family)';
          src: url('./\(fileName)') format('\(fmt)');
          font-display: swap;
        }
        """
        TrovePasteboard.copy(css)
        appState.showToast(TroveL10n.t("stage.toast.copied", fallback: "已复制到剪贴板"), severity: .success)
    }
}

struct InspectorFontMetadataSection: View {
    @ObservedObject private var fontActivation = FontActivationService.shared
    let itemId: String
    let originalPath: String?
    let domainMeta: AssetDomainMetaRecord?
    let traits: AssetTraits
    let memberCount: Int
    let animationsEnabled: Bool

    @ViewState private var probedFace: FontFaceDescriptorInfo? = nil
    @ViewState private var probedFaceCount: Int = 0

    private var cjkTags: [String] {
        let mask = domainMeta?.fontCjkMask ?? 0
        var out: [String] = []
        if (mask & (1 << 0)) != 0 { out.append("SC") }
        if (mask & (1 << 1)) != 0 { out.append("TC") }
        if (mask & (1 << 2)) != 0 { out.append("JP") }
        if (mask & (1 << 3)) != 0 { out.append("KR") }
        if out.isEmpty && traits.contains(.fontCjk) { out.append("CJK") }
        return out
    }

    var body: some View {
        let urls: [URL] = (originalPath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }).map { [$0] } ?? []
        let actState = itemId.isEmpty ? FontActivationState.inactive : fontActivation.activationState(assetId: itemId, fontURLs: urls)
        let famDisplay = domainMeta?.fontFamily ?? probedFace?.familyName
        let subDisplay = domainMeta?.fontSubfamily ?? probedFace?.styleName
        let isVariable = traits.contains(.variableFont) || !(probedFace?.variationAxes.isEmpty ?? true) || !(domainMeta?.fontAxes.isEmpty ?? true)

        InspectorDisclosureSection(
            TroveL10n.t("inspector.font.title", fallback: "字体与排版属性"),
            animationsEnabled: animationsEnabled
        ) {
            if actState == .sessionActive {
                Text(TroveL10n.t("inspector.font.active_badge", fallback: "会话已激活"))
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.green.opacity(0.14), in: Capsule())
            } else if actState == .systemInstalled {
                Text(TroveL10n.t("font.badge.system_installed", fallback: "系统已安装"))
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.blue.opacity(0.14), in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                if let fam = famDisplay, !fam.isEmpty {
                    InspectorDomainKVRow(TroveL10n.t("inspector.font.family", fallback: "字族"), fam)
                }
                if let sub = subDisplay, !sub.isEmpty {
                    InspectorDomainKVRow(TroveL10n.t("inspector.font.subfamily", fallback: "字重样式"), sub)
                }
                if let ps = probedFace?.postScriptName, !ps.isEmpty {
                    InspectorDomainKVRow("PostScript", ps)
                }
                if let cls = domainMeta?.fontStyleCls {
                    InspectorDomainKVRow(TroveL10n.t("inspector.font.style_class", fallback: "风格分类"), cls)
                }
                if let lic = domainMeta?.fontLicense {
                    InspectorDomainKVRow(TroveL10n.t("inspector.font.license", fallback: "授权协议"), lic)
                }
                if let face = probedFace, face.glyphCount > 0 {
                    InspectorDomainKVRow(
                        TroveL10n.t("inspector.font.glyphs_upm", fallback: "字形 / UPM"),
                        "\(face.glyphCount) · \(face.unitsPerEm)"
                    )
                }
                let effectiveStyles = max(memberCount, probedFaceCount)
                if effectiveStyles > 1 {
                    InspectorDomainKVRow(TroveL10n.t("inspector.font.styles_count", fallback: "家族成员"), "\(effectiveStyles)")
                }

                FlowLayout(spacing: 5, lineSpacing: 4) {
                    if isVariable {
                        InspectorDomainChip(TroveL10n.t("font.badge.variable", fallback: "可变字体"), tint: .purple)
                    }
                    if let axes = probedFace?.variationAxes, !axes.isEmpty {
                        ForEach(axes.prefix(4)) { axis in
                            InspectorDomainChip(axis.name, tint: .indigo)
                        }
                    } else if let axes = domainMeta?.fontAxes, !axes.isEmpty {
                        ForEach(axes.prefix(4), id: \.self) { axis in
                            InspectorDomainChip(axis, tint: .indigo)
                        }
                    }
                    if traits.contains(.fontCommercialOk) {
                        InspectorDomainChip(TroveL10n.t("font.badge.commercial_ok", fallback: "可商用"), tint: .green)
                    }
                    ForEach(cjkTags, id: \.self) { tag in
                        InspectorDomainChip(tag, tint: .blue)
                    }
                }
            }
        }
        .task(id: itemId) {
            probedFace = nil
            probedFaceCount = 0
            guard let path = originalPath, !path.isEmpty,
                  !ICloudPlatformService.isDataless(path: path)
            else { return }
            let url = URL(fileURLWithPath: path)
            let result = await Task.detached(priority: .utility) { () -> (FontFaceDescriptorInfo?, Int) in
                guard let info = LightboxFontInspector.inspect(url: url, maxFaces: 16) else { return (nil, 0) }
                return (info.faces.first, info.faces.count)
            }.value
            if !Task.isCancelled {
                probedFace = result.0
                probedFaceCount = result.1
            }
        }
    }

}

struct InspectorDesignSourceSection: View {
    let appState: AppState
    let itemIdx: UInt32
    let itemId: String
    let normExt: String
    let originalPath: String?
    let domainMeta: AssetDomainMetaRecord?
    let traits: AssetTraits
    let animationsEnabled: Bool

    @ViewState private var artboardCount: Int = 0
    @ViewState private var isExtractingArtboards: Bool = false

    var body: some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.design.title", fallback: "平面与设计源文件属性"),
            animationsEnabled: animationsEnabled
        ) {
            if isExtractingArtboards {
                ProgressView()
                    .controlSize(.mini)
            } else if artboardCount > 0 {
                Text(TroveL10n.f("stage.2d.artboards_count", fallback: "画板 (%d)", artboardCount))
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(TroveGlassTokens.controlSurfaceFill, in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 7) {
                if let layers = domainMeta?.psdLayerCount, layers > 0 {
                    InspectorDomainKVRow(TroveL10n.t("inspector.design.psd_layers", fallback: "图层数"), "\(layers)")
                }
                if let cm = domainMeta?.psdColorMode, !cm.isEmpty {
                    InspectorDomainKVRow(TroveL10n.t("inspector.design.color_mode", fallback: "色彩模式"), cm)
                }
                if let exrCh = domainMeta?.exrChannels, !exrCh.isEmpty {
                    InspectorDomainKVRow(TroveL10n.t("inspector.design.exr_channels", fallback: "EXR 通道"), exrCh.prefix(6).joined(separator: ", "))
                }

                FlowLayout(spacing: 5, lineSpacing: 4) {
                    if traits.contains(.cmykPrint) {
                        InspectorDomainChip("CMYK", tint: .orange)
                    }
                    if traits.contains(.multiArtboard) || artboardCount > 1 {
                        InspectorDomainChip(TroveL10n.t("inspector.design.multi_artboard", fallback: "多画板"), tint: .blue)
                    }
                    if traits.contains(.pixelArt) {
                        InspectorDomainChip(TroveL10n.t("stage.2d.pixel_nearest", fallback: "像素最近邻"), tint: .purple)
                    }
                    if traits.contains(.tileable) {
                        InspectorDomainChip(TroveL10n.t("stage.2d.tile_3x3", fallback: "无缝贴图"), tint: .teal)
                    }
                    if AssetTaxonomy.designExts.contains(normExt) {
                        InspectorDomainChip(normExt.uppercased(), tint: .accentColor)
                    }
                }

                if artboardCount > 0 {
                    InspectorStageOpenButton(
                        itemIdx: itemIdx,
                        systemImage: "rectangle.on.rectangle.angled",
                        title: TroveL10n.t("inspector.design.open_artboards", fallback: "在灯箱中浏览全部画板")
                    ) { appState.openLightbox(itemIdx: itemIdx) }
                    .equatable()
                }
            }
        }
        .task(id: itemId) {
            guard !itemId.isEmpty else {
                artboardCount = 0
                isExtractingArtboards = false
                return
            }
            let iid = itemId
            let srcPath = originalPath
            let ext = normExt
            let canExtract = ["ai", "sketch", "fig", "procreate", "xd", "kra", "psd", "psb"].contains(ext)
            isExtractingArtboards = canExtract
            let count = await Task.detached(priority: .utility) { () -> Int in
                if canExtract {
                    return DesignArtboardStore.ensureArtboardsExtracted(forItemId: iid, sourcePath: srcPath).count
                }
                return DesignArtboardStore.loadArtboards(forItemId: iid).count
            }.value
            if !Task.isCancelled {
                artboardCount = count
                isExtractingArtboards = false
            }
        }
    }

}

// MARK: - Phase 2 D3 Audio & D2 Motion Inspector Sections

struct InspectorAudioMetadataSection: View {
    let appState: AppState
    @ObservedObject private var audioEngine = AmbientAudioEngine.shared

    let itemIdx: UInt32
    let itemId: String
    let itemName: String
    let originalPath: String?
    let compoundKind: CompoundKind
    let members: [AssetMemberRecord]
    let domainMeta: AssetDomainMetaRecord?
    let traits: AssetTraits
    let animationsEnabled: Bool

    private var stemTracks: [AudioStemTrack] {
        guard compoundKind == .audioStems
            || members.contains(where: { $0.role.lowercased().contains("stem") })
        else { return [] }
        var out: [AudioStemTrack] = []
        var seen = Set<String>()
        for m in members {
            guard let p = m.resolvedPath, !p.isEmpty, seen.insert(p).inserted else { continue }
            out.append(AudioStemTrack(id: m.id, label: m.subLabel.isEmpty ? m.displayFileName : m.subLabel, path: p, isMuted: false, isSolo: false))
        }
        if !out.isEmpty, let primary = originalPath, !primary.isEmpty, seen.insert(primary).inserted {
            out.insert(
                AudioStemTrack(
                    id: "primary_\(itemId)",
                    label: URL(fileURLWithPath: primary).deletingPathExtension().lastPathComponent,
                    path: primary,
                    isMuted: false,
                    isSolo: false
                ),
                at: 0
            )
        }
        return out
    }

    private var isCurrentlyAuditioning: Bool {
        !itemId.isEmpty && audioEngine.currentAssetId == itemId
    }

    var body: some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.audio.title", fallback: "音频与声学属性"),
            animationsEnabled: animationsEnabled
        ) {
            if let key = domainMeta?.audioKey, !key.isEmpty {
                Text(key)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.pink)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.pink.opacity(0.14), in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                if let ucs = domainMeta?.audioUcsCat, !ucs.isEmpty {
                    InspectorDomainKVRow(TroveL10n.t("inspector.audio.ucs", fallback: "UCS 分类"), ucs)
                }
                if let bpm = domainMeta?.audioBpm, bpm > 0 {
                    InspectorDomainKVRow("BPM", String(format: "%.1f", bpm))
                }
                if let key = domainMeta?.audioKey, !key.isEmpty {
                    InspectorDomainKVRow(TroveL10n.t("inspector.audio.key", fallback: "Camelot 调性"), key)
                }
                if let lufs = domainMeta?.audioLufs {
                    InspectorDomainKVRow("LUFS", String(format: "%.1f LUFS", lufs))
                }
                if compoundKind == .audioStems || !stemTracks.isEmpty {
                    let count = max(stemTracks.count, members.count)
                    InspectorDomainKVRow(TroveL10n.t("inspector.audio.stems", fallback: "多轨 Stem"), TroveL10n.f("audio.dock.stems_badge", fallback: "%d 轨", count))
                }

                FlowLayout(spacing: 5, lineSpacing: 4) {
                    if compoundKind == .audioStems || traits.contains(.audioStems) {
                        InspectorDomainChip("STEM", tint: .purple)
                    }
                    if traits.contains(.seamlessLoop) {
                        InspectorDomainChip(TroveL10n.t("inspector.audio.loop", fallback: "无缝循环"), tint: .teal)
                    }
                    if traits.contains(.hasTranscript) {
                        InspectorDomainChip(TroveL10n.t("inspector.audio.transcript", fallback: "已转写"), tint: .cyan)
                    }
                    if traits.contains(.hasBpmKey) {
                        InspectorDomainChip("BPM / Key", tint: .orange)
                    }
                }

                if let path = originalPath, !path.isEmpty {
                    HStack(spacing: 6) {
                        Button {
                            if isCurrentlyAuditioning {
                                audioEngine.togglePlayPause()
                            } else if ICloudPlatformService.isDataless(path: path) {
                                appState.showToast(
                                    TroveL10n.t("icloud.dataless.stub_notice", fallback: "此音频文件目前仅存储在 iCloud 云端，请先下载原文件后再试听"),
                                    severity: .info
                                )
                            } else {
                                audioEngine.play(
                                    assetId: itemId.isEmpty ? path : itemId,
                                    title: itemName,
                                    path: path,
                                    stems: stemTracks
                                )
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: (isCurrentlyAuditioning && audioEngine.isPlaying) ? "pause.fill" : "play.fill")
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text(
                                    (isCurrentlyAuditioning && audioEngine.isPlaying)
                                        ? TroveL10n.t("audio.dock.pause", fallback: "暂停试听")
                                        : TroveL10n.t("inspector.audio.audition", fallback: "底部试听")
                                )
                                .font(.caption.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .foregroundStyle(isCurrentlyAuditioning ? .white : .primary)
                            .background(
                                isCurrentlyAuditioning ? Color.accentColor : TroveGlassTokens.controlSurfaceFill,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                        .troveNoFocusRing()

                        Button {
                            appState.openLightbox(itemIdx: itemIdx)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "waveform")
                                    .font(.system(size: 10.5))
                                Text(TroveL10n.t("inspector.audio.open_studio", fallback: "声音舞台"))
                                    .font(.caption.weight(.medium))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .troveNoFocusRing()
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

}

struct InspectorMotionMetadataSection: View {
    @ObservedObject var appState: AppState

    let itemIdx: UInt32
    let itemId: String
    let normExt: String
    let originalPath: String?
    let detail: [String: Any]
    let domainMeta: AssetDomainMetaRecord?
    let compoundKind: CompoundKind
    let members: [AssetMemberRecord]
    let traits: AssetTraits
    let animationsEnabled: Bool

    @ViewState private var probedFPS: Double? = nil
    @ViewState private var probedLottieLayers: Int? = nil
    @ViewState private var shotMarkers: [LightboxVideoBookmark] = []
    @ViewState private var watchResetTick: UInt64 = 0

    private var watchFootprint: (playCount: Int, lastViewedAtMs: Int64, watchSeconds: Int) {
        let _ = watchResetTick
        let detPc = (detail["playCount"] as? NSNumber)?.intValue ?? 0
        let detLv = (detail["lastViewedAtMs"] as? NSNumber)?.int64Value ?? 0
        let detWs = (detail["watchSeconds"] as? NSNumber)?.intValue ?? 0
        if let live = VideoWatchTracker.shared.stat(for: itemId) {
            return (
                max(detPc, live.playCount),
                max(detLv, live.lastViewedAtMs),
                max(detWs, live.watchSeconds)
            )
        }
        return (detPc, detLv, detWs)
    }

    private var nfoMeta: VideoNfoMeta? {
        VideoNfoMeta.parse(from: detail)
    }

    private var metaObj: [String: Any]? {
        domainMeta?.parsedMetaObject
    }

    private var frameCount: Int? {
        if let n = (detail["frameCount"] as? NSNumber) ?? (detail["frame_count"] as? NSNumber), n.intValue > 0 {
            return n.intValue
        }
        let frameMembers = members.filter { $0.role.lowercased() == "frame" }
        if !frameMembers.isEmpty { return frameMembers.count }
        if compoundKind == .imageSequence && !members.isEmpty { return members.count }
        return nil
    }

    private var detailFPS: Double? {
        if let n = (detail["fps"] as? NSNumber) ?? (detail["frameRate"] as? NSNumber) ?? (detail["frame_rate"] as? NSNumber), n.doubleValue > 0 {
            return n.doubleValue
        }
        if let n = metaObj?["fps"] as? NSNumber, n.doubleValue > 0 { return n.doubleValue }
        return probedFPS
    }

    private var isVfr: Bool {
        (detail["isVfr"] as? Bool) ?? ((detail["isVfr"] as? NSNumber)?.boolValue ?? false)
            || ((metaObj?["isVfr"] as? Bool) ?? false)
    }

    private var videoCodec: String? {
        (detail["videoCodec"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? domainMeta?.videoCodec
    }

    private var videoBitrateKbps: Int? {
        if let n = (detail["videoBitrateKbps"] as? NSNumber) ?? (metaObj?["videoBitrateKbps"] as? NSNumber), n.intValue > 0 {
            return n.intValue
        }
        return nil
    }

    private var bitDepth: Int? {
        if let n = (detail["bitDepth"] as? NSNumber) ?? (metaObj?["bitDepth"] as? NSNumber), n.intValue > 0 {
            return n.intValue
        }
        return nil
    }

    private var hdrTransfer: String? {
        (detail["hdrTransfer"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (metaObj?["hdrTransfer"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private var logProfile: String? {
        (detail["logProfile"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? domainMeta?.logProfile
    }

    private var hasAudioFlag: Bool? {
        if let b = detail["hasAudio"] as? Bool { return b }
        if let n = detail["hasAudio"] as? NSNumber { return n.boolValue }
        if let b = metaObj?["hasAudio"] as? Bool { return b }
        return nil
    }

    private var hasAlphaFlag: Bool {
        if let b = detail["hasAlpha"] as? Bool, b { return true }
        if let n = detail["hasAlpha"] as? NSNumber, n.boolValue { return true }
        return traits.contains(.hasAlpha)
    }

    private var audioCodec: String? {
        (detail["audioCodec"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (metaObj?["audioCodec"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private var audioChannels: Int? {
        if let n = (detail["audioChannels"] as? NSNumber) ?? (metaObj?["audioChannels"] as? NSNumber), n.intValue > 0 {
            return n.intValue
        }
        return nil
    }

    private var audioSampleRate: Int? {
        if let n = (detail["audioSampleRate"] as? NSNumber) ?? (metaObj?["audioSampleRate"] as? NSNumber), n.intValue > 0 {
            return n.intValue
        }
        return nil
    }

    private var audioBitsPerSample: Int? {
        if let n = (detail["audioBitsPerSample"] as? NSNumber) ?? (metaObj?["audioBitsPerSample"] as? NSNumber), n.intValue > 0 {
            return n.intValue
        }
        return nil
    }

    private var startTimecode: String? {
        (detail["startTimecode"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (metaObj?["startTimecode"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private var reelName: String? {
        (detail["reelName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (metaObj?["reelName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private var rotationDeg: Int? {
        if let n = (detail["rotationDeg"] as? NSNumber) ?? (metaObj?["rotationDeg"] as? NSNumber), n.intValue != 0 {
            return n.intValue
        }
        return nil
    }

    private var resolutionAndAspectText: String? {
        guard let w = (detail["width"] as? NSNumber)?.intValue,
              let h = (detail["height"] as? NSNumber)?.intValue,
              w > 0, h > 0
        else { return nil }
        let ratio = Double(w) / Double(h)
        let aspectLabel: String = {
            if abs(ratio - (16.0 / 9.0)) < 0.04 { return "16:9" }
            if abs(ratio - (9.0 / 16.0)) < 0.03 { return "9:16" }
            if abs(ratio - 2.39) < 0.06 { return "2.39:1" }
            if abs(ratio - 1.0) < 0.03 { return "1:1" }
            if abs(ratio - (4.0 / 3.0)) < 0.04 { return "4:3" }
            if abs(ratio - (3.0 / 4.0)) < 0.04 { return "3:4" }
            return String(format: "%.2f:1", ratio)
        }()
        let longEdge = max(w, h)
        let tier: String? = longEdge >= 7600 ? "8K" : (longEdge >= 3800 ? "4K" : (longEdge >= 2500 ? "2K" : (longEdge >= 1900 ? "1080p" : nil)))
        if let tier {
            return "\(w)×\(h) (\(aspectLabel) · \(tier))"
        }
        return "\(w)×\(h) (\(aspectLabel))"
    }

    private var colorDepthSummary: String? {
        var parts: [String] = []
        if let bd = bitDepth { parts.append("\(bd)-bit") }
        if let hdr = hdrTransfer { parts.append(hdr) }
        if let log = logProfile { parts.append(log) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var audioTrackSummary: String? {
        if hasAudioFlag == false {
            return TroveL10n.t("inspector.motion.audio_silent", fallback: "静音（无音轨）")
        }
        var parts: [String] = []
        if let ac = audioCodec { parts.append(ac.uppercased()) }
        if let ch = audioChannels {
            let chStr = ch == 1 ? "Mono" : (ch == 2 ? "Stereo" : "\(ch)ch")
            parts.append(chStr)
        }
        if let sr = audioSampleRate {
            let khz = Double(sr) / 1000.0
            parts.append(abs(khz - khz.rounded()) < 0.05 ? String(format: "%.0f kHz", khz) : String(format: "%.1f kHz", khz))
        }
        if let bps = audioBitsPerSample { parts.append("\(bps)-bit") }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
        if hasAudioFlag == true {
            return TroveL10n.t("inspector.motion.audio_present", fallback: "含音轨")
        }
        return nil
    }

    private var detailLottieLayers: Int? {
        if let n = (detail["lottieLayers"] as? NSNumber) ?? (detail["layerCount"] as? NSNumber) ?? (detail["layers"] as? NSNumber), n.intValue > 0 {
            return n.intValue
        }
        return probedLottieLayers
    }

    private func openLightboxAndSeek(to seconds: Double) {
        let alreadyOpen = (appState.lightboxItemIdx == itemIdx)
        if !alreadyOpen {
            appState.openLightbox(itemIdx: itemIdx)
        }
        let info: [String: Any] = ["itemId": itemId, "seconds": seconds]
        NotificationCenter.default.post(name: Notification.Name("trove.lightboxSeekVideo"), object: nil, userInfo: info)
        if !alreadyOpen {
            let targetIdx = itemIdx
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak appState] in
                guard appState?.lightboxItemIdx == targetIdx else { return }
                NotificationCenter.default.post(name: Notification.Name("trove.lightboxSeekVideo"), object: nil, userInfo: info)
            }
        }
    }

    var body: some View {
        let badgeBookmarkCount = max(shotMarkers.count, (detail["videoBookmarkCount"] as? NSNumber)?.intValue ?? 0)
        InspectorDisclosureSection(
            TroveL10n.t("inspector.motion.title", fallback: "视频规格与动态属性"),
            animationsEnabled: animationsEnabled
        ) {
            HStack(spacing: 4) {
                if badgeBookmarkCount > 0 {
                    Text("⚑ \(badgeBookmarkCount)")
                        .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                }
                if let fc = frameCount, fc > 1 {
                    Text(TroveL10n.f("inspector.motion.frames_badge", fallback: "%d 帧", fc))
                        .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.purple)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.purple.opacity(0.14), in: Capsule())
                }
            }
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                if let codec = videoCodec {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.codec", fallback: "视频编码"), codec)
                }
                if let res = resolutionAndAspectText {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.resolution", fallback: "分辨率"), res)
                }
                if let fps = detailFPS, fps > 0 {
                    let base = abs(fps - fps.rounded()) < 0.05 ? String(format: "%.0f fps", fps) : String(format: "%.2f fps", fps)
                    InspectorDomainKVRow("FPS", isVfr ? "\(base) (VFR)" : base)
                }
                if let br = videoBitrateKbps {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.bitrate", fallback: "码率"), TroveViewFormatters.bitrate(br))
                }
                if let colorSpec = colorDepthSummary {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.color_depth", fallback: "位深 / 色彩"), colorSpec)
                }
                if let audioSpec = audioTrackSummary {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.audio_track", fallback: "音轨"), audioSpec)
                }
                if let tc = startTimecode {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.start_tc", fallback: "起始时码"), tc)
                }
                if let reel = reelName {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.reel", fallback: "卷号 / Reel"), reel)
                }
                if let rot = rotationDeg {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.rotation", fallback: "画面旋转"), "\(rot)°")
                }
                if let fc = frameCount, fc > 0 {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.frame_count", fallback: "序列帧数"), "\(fc)")
                }
                if let layers = detailLottieLayers, layers > 0 {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.lottie_layers", fallback: "Lottie 图层"), "\(layers)")
                }

                FlowLayout(spacing: 5, lineSpacing: 4) {
                    if compoundKind == .imageSequence || traits.contains(.imageSequence) {
                        InspectorDomainChip(TroveL10n.t("compound.kind.sequence", fallback: "图像序列"), tint: .purple)
                    }
                    if compoundKind == .livePhoto || traits.contains(.livePhoto) {
                        InspectorDomainChip("LIVE", tint: .yellow)
                    }
                    if traits.contains(.vfxOverlay) {
                        InspectorDomainChip(TroveL10n.t("inspector.motion.vfx_overlay", fallback: "VFX 叠加"), tint: .pink)
                    }
                    if traits.contains(.logColorSpace) || logProfile != nil {
                        InspectorDomainChip(logProfile ?? TroveL10n.t("inspector.motion.log_color", fallback: "Log 色彩"), tint: .orange)
                    }
                    if hdrTransfer != nil || traits.contains(.hdr) {
                        InspectorDomainChip(hdrTransfer ?? "HDR", tint: .yellow)
                    }
                    if hasAudioFlag == false {
                        InspectorDomainChip(TroveL10n.t("inspector.motion.silent_badge", fallback: "静音"), tint: .secondary)
                    }
                    if traits.contains(.interactiveMotion) || normExt == "lottie" || normExt == "riv" {
                        InspectorDomainChip(normExt == "riv" ? "Rive" : "Lottie", tint: .cyan)
                    }
                    if hasAlphaFlag {
                        InspectorDomainChip("Alpha", tint: .teal)
                    }
                }

                // Compact Watch Footprint (only visible when played / watched)
                let wf = watchFootprint
                if wf.playCount > 0 || wf.watchSeconds > 0 {
                    InspectorWatchFootprintCard(
                        playCount: wf.playCount,
                        lastViewedAtMs: wf.lastViewedAtMs,
                        watchSeconds: wf.watchSeconds,
                        isWritable: appState.isWritable,
                        readOnlyReason: appState.readOnlyReasonMessage
                    ) {
                        VideoWatchTracker.shared.resetStats(
                            itemId: itemId,
                            lib: appState.libHandle,
                            isReadOnly: !appState.isWritable
                        )
                        watchResetTick &+= 1
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                            appState.loadPrimaryInspector()
                        }
                    }
                }

                // Read-only `.nfo` Sidecar Film Archive Card (only visible when `detail["nfo"]` exists)
                if let nfo = nfoMeta {
                    InspectorVideoNfoCard(nfo: nfo) { term in
                        appState.searchText = term
                    }
                }

                // Clickable Timestamped Shot Markers (opens Lightbox & seeks directly to marker!)
                if !shotMarkers.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(TroveL10n.f("inspector.motion.shot_markers", fallback: "镜头标记 (%d)", shotMarkers.count))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)

                        ForEach(shotMarkers.prefix(12)) { marker in
                            let dotColor = VideoBookmarkColor(rawValue: marker.color)?.swiftUIColor ?? .blue
                            let tsLabel: String = {
                                let start = TroveViewFormatters.timestamp(marker.timestampSeconds)
                                if let end = marker.endTimestampSeconds, end > marker.timestampSeconds + 0.05 {
                                    return "\(start)–\(TroveViewFormatters.timestamp(end))"
                                }
                                return start
                            }()
                            Button {
                                openLightboxAndSeek(to: marker.timestampSeconds)
                            } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Circle()
                                        .fill(dotColor)
                                        .frame(width: 6.5, height: 6.5)
                                    Text(tsLabel)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(Color.accentColor)
                                    Text(marker.label.isEmpty ? TroveL10n.t("inspector.motion.marker_untitled", fallback: "标记点") : marker.label)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 2)
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 8))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .troveNoFocusRing()
                            .help(marker.note.isEmpty
                                ? TroveL10n.f("inspector.motion.marker_seek_tip", fallback: "点击在灯箱跳转到 %@", tsLabel)
                                : "\(tsLabel) · \(marker.note)")
                        }
                    }
                }

                InspectorStageOpenButton(
                    itemIdx: itemIdx,
                    systemImage: "film.stack",
                    title: TroveL10n.t("inspector.motion.open_stage", fallback: "在动态舞台中检视")
                ) { appState.openLightbox(itemIdx: itemIdx) }
                .equatable()
                .padding(.top, 2)
            }
        }
        .task(id: "\(itemId):\(appState.extendedMeta.revision)") {
            shotMarkers = appState.extendedMeta.loadVideoBookmarks(lib: appState.libHandle, itemId: itemId)
        }
        .task(id: itemId) {
            probedFPS = nil
            probedLottieLayers = nil
            guard let path = originalPath,
                  !path.isEmpty,
                  !ICloudPlatformService.isDataless(path: path)
            else { return }
            let ext = normExt
            if ext == "json" && (traits.contains(.interactiveMotion) || detail["domain"] as? String == "motion_video") {
                let res = await Task.detached(priority: .utility) { () -> (Double?, Int?) in
                    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                          let sz = attrs[.size] as? NSNumber, sz.int64Value <= 8 * 1024 * 1024,
                          let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    else { return (nil, nil) }
                    let fr = (obj["fr"] as? NSNumber)?.doubleValue
                    let layers = (obj["layers"] as? [Any])?.count
                    return (fr, layers)
                }.value
                if !Task.isCancelled {
                    probedFPS = res.0
                    probedLottieLayers = res.1
                }
            }
        }
    }

}

private struct InspectorWatchFootprintCard: View {
    let playCount: Int
    let lastViewedAtMs: Int64
    let watchSeconds: Int
    let isWritable: Bool
    let readOnlyReason: String
    let onReset: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "eye")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)

                Text(TroveL10n.f("inspector.watch.summary", fallback: "已观看 %d 次 · 累计 %@", playCount, TroveFormat.duration(Double(watchSeconds))))
                    .font(.caption2.weight(.medium).monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Menu {
                    Button(role: .destructive) {
                        onReset()
                    } label: {
                        Label(TroveL10n.t("inspector.watch.reset", fallback: "清除观看记录"), systemImage: "arrow.counterclockwise")
                    }
                    .disabled(!isWritable)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(isWritable ? TroveL10n.t("inspector.watch.menu_hint", fallback: "观看足迹操作") : readOnlyReason)
                .accessibilityLabel(TroveL10n.t("inspector.watch.menu_hint", fallback: "观看足迹操作"))
            }

            if lastViewedAtMs > 0 {
                Text(TroveL10n.f("inspector.watch.last_viewed", fallback: "最近观看：%@", TroveFormat.dateMs(lastViewedAtMs)))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(TroveGlassTokens.recessedWellFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

private struct InspectorVideoNfoCard: View {
    let nfo: VideoNfoMeta
    let onSearchTerm: (String) -> Void

    @ViewState private var expandPlot: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.t("inspector.nfo.title", fallback: ".nfo 影片档案"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let rating = nfo.rating, rating > 0 {
                    Text(String(format: "★ %.1f", rating))
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.orange)
                }
            }

            if let title = nfo.title {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let orig = nfo.originalTitle, orig != nfo.title {
                Text(orig)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 3) {
                if let year = nfo.year {
                    nfoRow(TroveL10n.t("inspector.nfo.year", fallback: "年份"), value: "\(year)", searchable: false)
                }
                if let series = nfo.series {
                    nfoRow(TroveL10n.t("inspector.nfo.series", fallback: "系列"), value: series, searchable: true)
                }
                if let studio = nfo.studio {
                    nfoRow(TroveL10n.t("inspector.nfo.studio", fallback: "厂牌"), value: studio, searchable: true)
                }
                if let director = nfo.director {
                    nfoRow(TroveL10n.t("inspector.nfo.director", fallback: "导演"), value: director, searchable: true)
                }
            }

            if !nfo.actors.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(TroveL10n.t("inspector.nfo.actors", fallback: "出镜人"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                    FlowLayout(spacing: 4, lineSpacing: 4) {
                        ForEach(nfo.actors.prefix(16), id: \.self) { actor in
                            nfoSearchChip(actor, tint: .accentColor)
                        }
                    }
                }
            }

            if !nfo.genres.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(TroveL10n.t("inspector.nfo.genres", fallback: "类型"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                    FlowLayout(spacing: 4, lineSpacing: 4) {
                        ForEach(nfo.genres.prefix(16), id: \.self) { genre in
                            nfoSearchChip(genre, tint: .secondary)
                        }
                    }
                }
            }

            if let plot = nfo.plot {
                VStack(alignment: .leading, spacing: 3) {
                    Text(TroveL10n.t("inspector.nfo.plot", fallback: "简介"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                    Text(plot)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(expandPlot ? nil : 3)
                        .fixedSize(horizontal: false, vertical: true)
                    if plot.count > 90 {
                        Button(expandPlot
                            ? TroveL10n.t("inspector.nfo.collapse", fallback: "收起")
                            : TroveL10n.t("inspector.nfo.expand", fallback: "展开全部"))
                        {
                            expandPlot.toggle()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(TroveGlassTokens.recessedWellFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    @ViewBuilder
    private func nfoRow(_ label: String, value: String, searchable: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            if searchable {
                Button {
                    onSearchTerm(value)
                } label: {
                    Text(value)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help(TroveL10n.f("inspector.nfo.search_chip_hint", fallback: "点击搜索「%@」", value))
            } else {
                Text(value)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
        }
    }

    private func nfoSearchChip(_ text: String, tint: Color) -> some View {
        Button {
            onSearchTerm(text)
        } label: {
            Text(text)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(tint == .accentColor ? Color.accentColor : Color.primary.opacity(0.82))
                .padding(.horizontal, 6.5)
                .padding(.vertical, 2.5)
                .background(
                    tint == .accentColor ? Color.accentColor.opacity(0.11) : TroveGlassTokens.controlSurfaceFill,
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .troveNoFocusRing()
        .help(TroveL10n.f("inspector.nfo.search_chip_hint", fallback: "点击搜索「%@」", text))
    }
}

// MARK: - Phase 3 & 4 Domain Inspector Sections (D4 3D/PBR, D5 Tools/AI, D7 Text/Links, D8 Web/Archive)

struct InspectorSpatial3DSection: View {
    let appState: AppState
    let itemIdx: UInt32
    let normExt: String
    let compoundKind: CompoundKind
    let domainMeta: AssetDomainMetaRecord?
    let traits: AssetTraits
    let animationsEnabled: Bool

    private var pbrSlotNames: [String] {
        let mask = domainMeta?.pbrSlotsMask ?? 0
        let pairs: [(Int, String)] = [
            (0, "Albedo"), (1, "Normal"), (2, "Roughness"),
            (3, "Metallic"), (4, "AO"), (5, "Height"), (6, "Emissive"),
        ]
        return pairs.compactMap { (bit, label) in (mask & (1 << bit)) != 0 ? label : nil }
    }

    var body: some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.spatial3d.title", fallback: "3D、材质与空间属性"),
            animationsEnabled: animationsEnabled
        ) {
            if let tris = domainMeta?.meshTriangles, tris > 0 {
                Text(tris >= 1000 ? String(format: "%.1fk", Double(tris) / 1000.0) : "\(tris)")
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.cyan)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.cyan.opacity(0.14), in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                if let tris = domainMeta?.meshTriangles, tris > 0 {
                    InspectorDomainKVRow(TroveL10n.t("inspector.spatial3d.triangles", fallback: "三角面数"), NumberFormatter.localizedString(from: NSNumber(value: tris), number: .decimal))
                }
                if let mats = domainMeta?.meshMaterials, mats > 0 {
                    InspectorDomainKVRow(TroveL10n.t("inspector.spatial3d.materials", fallback: "材质数量"), "\(mats)")
                }
                if !pbrSlotNames.isEmpty {
                    InspectorDomainKVRow(TroveL10n.t("inspector.spatial3d.pbr_slots", fallback: "PBR 贴图槽位"), "\(pbrSlotNames.count)")
                }
                FlowLayout(spacing: 5, lineSpacing: 4) {
                    if compoundKind == .pbrMaterialSet || traits.contains(.pbrMaterial) {
                        InspectorDomainChip("PBR", tint: .cyan)
                    }
                    if traits.contains(.hdri360) || normExt == "hdr" {
                        InspectorDomainChip("360° HDRI", tint: .orange)
                    }
                    if traits.contains(.gaussianSplat) || normExt == "splat" {
                        InspectorDomainChip("3DGS", tint: .purple)
                    }
                    if traits.contains(.rigged3D) {
                        InspectorDomainChip("Rigged", tint: .mint)
                    }
                    ForEach(pbrSlotNames, id: \.self) { slot in
                        InspectorDomainChip(slot, tint: .teal)
                    }
                }
                InspectorStageOpenButton(
                    itemIdx: itemIdx,
                    systemImage: "cube.transparent",
                    title: TroveL10n.t("inspector.spatial3d.open_stage", fallback: "在 3D / 材质舞台中检视")
                ) { appState.openLightbox(itemIdx: itemIdx) }
                .equatable()
            }
        }
    }

}

struct InspectorCreativeToolsSection: View {
    let appState: AppState
    let itemIdx: UInt32
    let itemId: String
    let normExt: String
    let originalPath: String?
    let domainMeta: AssetDomainMetaRecord?
    let traits: AssetTraits
    let animationsEnabled: Bool

    @ViewState private var lutSizeText: String? = nil
    @ViewState private var modelInfo: AIModelHeaderSummary? = nil

    var body: some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.tools.title", fallback: "创作工具、LUT 与 AI 模型"),
            animationsEnabled: animationsEnabled
        ) {
            if let arch = modelInfo?.architecture ?? domainMeta?.aigcArch {
                Text(arch)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6).padding(.vertical, 1.5)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                if let lutSz = lutSizeText {
                    InspectorDomainKVRow(TroveL10n.t("inspector.tools.lut_spec", fallback: "3D LUT 规格"), lutSz)
                }
                if let arch = modelInfo?.architecture ?? domainMeta?.aigcArch {
                    InspectorDomainKVRow(TroveL10n.t("inspector.tools.aigc_arch", fallback: "基模架构"), arch)
                }
                if let prec = modelInfo?.precisionSummary {
                    InspectorDomainKVRow(TroveL10n.t("inspector.tools.precision", fallback: "权重精度"), prec)
                }
                if let triggers = modelInfo?.triggerWords, !triggers.isEmpty {
                    FlowLayout(spacing: 4, lineSpacing: 4) {
                        ForEach(triggers.prefix(6), id: \.self) { tw in
                            InspectorDomainChip(tw, tint: .orange)
                        }
                    }
                }
                FlowLayout(spacing: 5, lineSpacing: 4) {
                    if traits.contains(.lut3D) || ["cube", "3dl", "look"].contains(normExt) {
                        InspectorDomainChip("3D LUT", tint: .orange)
                    }
                    if traits.contains(.shaderLive) || ["glsl", "frag", "wgsl", "metal", "hlsl"].contains(normExt) {
                        InspectorDomainChip("Shader", tint: .cyan)
                    }
                    if traits.contains(.brushPack) || ["abr", "brush", "brushset", "sut"].contains(normExt) {
                        InspectorDomainChip(TroveL10n.t("inspector.tools.brush_pack", fallback: "笔刷库"), tint: .purple)
                    }
                    if traits.contains(.workflowGraph) {
                        InspectorDomainChip("ComfyUI", tint: .mint)
                    }
                }
                InspectorStageOpenButton(
                    itemIdx: itemIdx,
                    systemImage: "wand.and.stars",
                    title: TroveL10n.t("inspector.tools.open_stage", fallback: "打开创作工具舞台")
                ) { appState.openLightbox(itemIdx: itemIdx) }
                .equatable()
            }
        }
        .task(id: itemId) {
            lutSizeText = nil
            modelInfo = nil
            guard let path = originalPath, !path.isEmpty, !ICloudPlatformService.isDataless(path: path) else { return }
            let ext = normExt
            let fallbackArch = domainMeta?.aigcArch
            if ["cube", "3dl", "look"].contains(ext) {
                let sz = await Task.detached(priority: .utility) { () -> String? in
                    guard let asset = try? LUT3DLoader.load(fromFileURL: URL(fileURLWithPath: path)) else { return nil }
                    return "\(asset.size)×\(asset.size)×\(asset.size) (\(asset.title))"
                }.value
                if !Task.isCancelled { lutSizeText = sz }
            } else if ["safetensors", "gguf", "onnx", "ckpt", "pt", "pth"].contains(ext) {
                let info = await Task.detached(priority: .utility) {
                    AIModelHeaderSummary.inspect(url: URL(fileURLWithPath: path), ext: ext, fallbackArch: fallbackArch)
                }.value
                if !Task.isCancelled { modelInfo = info }
            }
        }
    }

}

struct InspectorTextDocAndLinksSection: View {
    @ObservedObject var appState: AppState
    let itemIdx: UInt32
    let itemId: String
    let domainMeta: AssetDomainMetaRecord?
    let payload: AssetPayloadRecord?
    let links: [AssetLinkRecord]
    let traits: AssetTraits
    let animationsEnabled: Bool

    var body: some View {
        let promptVars = payload?.promptVariables ?? []
        InspectorDisclosureSection(
            TroveL10n.t("inspector.textdoc.title", fallback: "文档、代码与双向关联"),
            animationsEnabled: animationsEnabled
        ) {
            if !links.isEmpty {
                Text("\(links.count)")
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.cyan)
                    .padding(.horizontal, 6).padding(.vertical, 1.5)
                    .background(Color.cyan.opacity(0.14), in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                if let lang = domainMeta?.codeLang, !lang.isEmpty {
                    InspectorDomainKVRow(TroveL10n.t("inspector.textdoc.code_lang", fallback: "代码语言"), lang.uppercased())
                }
                if let pages = domainMeta?.pageCount, pages > 0 {
                    InspectorDomainKVRow(TroveL10n.t("inspector.textdoc.page_count", fallback: "页数"), "\(pages)")
                }
                if !promptVars.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(TroveL10n.t("inspector.textdoc.prompt_vars", fallback: "Prompt 变量槽位"))
                            .font(.caption2).foregroundStyle(.secondary)
                        FlowLayout(spacing: 4, lineSpacing: 4) {
                            ForEach(promptVars, id: \.self) { v in
                                Text("{{\(v)}}")
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.mint)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Color.mint.opacity(0.14), in: Capsule())
                            }
                        }
                    }
                }
                if !links.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(TroveL10n.t("inspector.textdoc.asset_links", fallback: "双向关联 (asset_links)"))
                            .font(.caption2).foregroundStyle(.secondary)
                        ForEach(links.prefix(8)) { link in
                            let targetId = (link.srcAssetId == itemId) ? link.dstAssetId : link.srcAssetId
                            let targetIdx = appState.itemIndex(forItemId: targetId)
                            let targetName = targetIdx.flatMap { appState.libHandle?.itemBrief(itemIdx: $0)?.name } ?? String(targetId.prefix(12))
                            Button {
                                if let idx = targetIdx {
                                    appState.openLightbox(itemIdx: idx)
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "link").font(.system(size: 10)).foregroundStyle(.cyan)
                                    Text(targetName).font(.caption2.weight(.medium)).lineLimit(1)
                                    Spacer()
                                    Text(link.linkKind)
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 7).padding(.vertical, 4)
                                .background(TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(targetIdx == nil)
                        }
                    }
                }
            }
        }
    }

}

struct InspectorWebArchiveSection: View {
    let appState: AppState
    let itemIdx: UInt32
    let itemId: String
    let normExt: String
    let detail: [String: Any]
    let domainMeta: AssetDomainMetaRecord?
    let traits: AssetTraits
    let animationsEnabled: Bool

    @ViewState private var fetchedEntryCount: Int? = nil

    private var effectiveEntryCount: Int? {
        if let fc = domainMeta?.fileCount, fc > 0 { return fc }
        if let ec = domainMeta?.entryCount, ec > 0 { return ec }
        return fetchedEntryCount
    }

    private var topExtSummary: [(ext: String, count: Int)] {
        guard let map = domainMeta?.extCounts, !map.isEmpty else { return [] }
        return map.sorted { a, b in
            if a.value != b.value { return a.value > b.value }
            return a.key < b.key
        }.prefix(5).map { (ext: $0.key, count: $0.value) }
    }

    private var sourceHost: String? {
        guard let raw = detail["url"] as? String,
              let host = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))?.host,
              !host.isEmpty
        else { return nil }
        return host
    }

    var body: some View {
        let countDisplay = effectiveEntryCount
        InspectorDisclosureSection(
            TroveL10n.t("inspector.webarchive.title", fallback: "网页、引用与归档属性"),
            animationsEnabled: animationsEnabled
        ) {
            if let cnt = countDisplay, cnt > 0 {
                Text("\(cnt)")
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.teal)
                    .padding(.horizontal, 6).padding(.vertical, 1.5)
                    .background(Color.teal.opacity(0.14), in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                if let host = sourceHost {
                    InspectorDomainKVRow(TroveL10n.t("inspector.webarchive.source_site", fallback: "来源域名"), host)
                }
                if let cnt = countDisplay, cnt > 0 {
                    InspectorDomainKVRow(TroveL10n.t("inspector.webarchive.entry_count", fallback: "归档内文件数"), "\(cnt)", selectable: false)
                }
                if !topExtSummary.isEmpty {
                    FlowLayout(spacing: 4, lineSpacing: 4) {
                        ForEach(topExtSummary, id: \.ext) { item in
                            Text("\(item.ext.uppercased()) ×\(item.count)")
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5.5).padding(.vertical, 1.5)
                                .background(TroveGlassTokens.controlSurfaceFill, in: Capsule())
                        }
                    }
                }
                FlowLayout(spacing: 5, lineSpacing: 4) {
                    if traits.contains(.sandboxActive) || normExt == "html" || normExt == "webarchive" || normExt == "mhtml" {
                        InspectorDomainChip(TroveL10n.t("inspector.webarchive.sandbox", fallback: "禁网沙箱"), tint: .teal)
                    }
                    if traits.contains(.archiveInspectable) || ["zip", "eaglepack", "trovepack"].contains(normExt) {
                        InspectorDomainChip(TroveL10n.t("inspector.webarchive.archive", fallback: "可透视归档"), tint: .cyan)
                    }
                    if traits.contains(.webBookmark) || normExt == "url" || normExt == "webloc" {
                        InspectorDomainChip(TroveL10n.t("virtual.kind.bookmark", fallback: "网页书签"), tint: .blue)
                    }
                }
                InspectorStageOpenButton(
                    itemIdx: itemIdx,
                    systemImage: "doc.zipper",
                    title: TroveL10n.t("inspector.webarchive.open_stage", fallback: "打开归档透视 / 沙箱预览")
                ) { appState.openLightbox(itemIdx: itemIdx) }
                .equatable()
            }
        }
        .task(id: itemId) {
            fetchedEntryCount = nil
            if let existing = domainMeta?.fileCount ?? domainMeta?.entryCount, existing > 0 {
                return
            }
            guard !itemId.isEmpty, let lib = appState.libHandle,
                  traits.contains(.archiveInspectable) || ["zip", "7z", "rar", "eaglepack", "trovepack"].contains(normExt)
            else { return }
            let iid = itemId
            let count = await Task.detached(priority: .utility) { () -> Int? in
                guard let wf = lib.workflowGet(section: "archive_entries:\(iid)") else { return nil }
                let dataDict = (wf["data"] as? [String: Any]) ?? wf
                if let fc = (dataDict["fileCount"] as? NSNumber)?.intValue, fc > 0 { return fc }
                if let ec = (dataDict["entryCount"] as? NSNumber)?.intValue, ec > 0 { return ec }
                if let arr = (dataDict["entries"] as? [Any]) ?? (wf["entries"] as? [Any]) {
                    return arr.count
                }
                return nil
            }.value
            if !Task.isCancelled { fetchedEntryCount = count }
        }
    }
}

// MARK: - v0.9.5 Sparse RAM Card Meta Slab Highlights (#78 bits 7..=10)

struct InspectorExtendedMetaHighlightsSection: View {
    @ObservedObject var appState: AppState
    let extendedMeta: WallCardExtendedMeta
    let animationsEnabled: Bool

    private var hasQualityOrAI: Bool {
        extendedMeta.quality != nil || extendedMeta.aiEnrichment != nil
    }

    var body: some View {
        if hasQualityOrAI {
            InspectorDisclosureSection(
                TroveL10n.t("inspector.v095.extmeta.title", fallback: "画质评估与 VLM 语义"),
                animationsEnabled: animationsEnabled
            ) {
                if let ae = extendedMeta.quality?.aestheticScore {
                    Text(String(format: "%.2f", ae))
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.purple)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.purple.opacity(0.14), in: Capsule())
                }
            } content: {
                VStack(alignment: .leading, spacing: 7) {
                    if let q = extendedMeta.quality {
                        FlowLayout(spacing: 5, lineSpacing: 4) {
                            if let ae = q.aestheticScore {
                                InspectorDomainChip(
                                    TroveL10n.f("inspector.v095.qual.aesthetic_fmt", fallback: "美学 %.2f", ae),
                                    tint: ae >= 0.75 ? .purple : .secondary
                                )
                            }
                            if let sh = q.sharpScore {
                                InspectorDomainChip(
                                    TroveL10n.f("inspector.v095.qual.sharp_fmt", fallback: "锐度 %.2f", sh),
                                    tint: sh >= 0.7 ? .blue : .secondary
                                )
                            }
                            if let bl = q.blurScore {
                                InspectorDomainChip(
                                    TroveL10n.f("inspector.v095.qual.blur_fmt", fallback: "模糊 %.2f", bl),
                                    tint: bl >= 0.45 ? .orange : .teal
                                )
                            }
                            if q.eyesClosed == true {
                                InspectorDomainChip(
                                    TroveL10n.t("inspector.v095.qual.eyes_closed", fallback: "检测到闭眼"),
                                    tint: .orange
                                )
                            }
                            if q.isUtility == true {
                                InspectorDomainChip(
                                    TroveL10n.t("inspector.v095.qual.utility", fallback: "功能杂图"),
                                    tint: .orange
                                )
                            }
                        }
                    }

                    if let ai = extendedMeta.aiEnrichment {
                        if let cap = ai.caption, !cap.isEmpty {
                            Text(cap)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        FlowLayout(spacing: 5, lineSpacing: 4) {
                            if let st = ai.style, !st.isEmpty {
                                clickableVLMChip(prefix: "style", label: TroveL10n.f("inspector.v095.vlm.style_fmt", fallback: "风格：%@", st), value: st, tint: .pink)
                            }
                            if let lt = ai.lighting, !lt.isEmpty {
                                clickableVLMChip(prefix: "lighting", label: TroveL10n.f("inspector.v095.vlm.lighting_fmt", fallback: "布光：%@", lt), value: lt, tint: .orange)
                            }
                            if let md = ai.mood, !md.isEmpty {
                                clickableVLMChip(prefix: "mood", label: TroveL10n.f("inspector.v095.vlm.mood_fmt", fallback: "情绪：%@", md), value: md, tint: .mint)
                            }
                        }
                    }
                }
            }
        }
    }

    private func clickableVLMChip(prefix: String, label: String, value: String, tint: Color) -> some View {
        let formattedValue = value.contains(where: \.isWhitespace) ? "\"\(value)\"" : value
        let token = "\(prefix):\(formattedValue)"
        return Button {
            if appState.isSemanticInputActive {
                appState.exitSemanticSearch()
            }
            appState.searchText = AppState.applyingDSLToken(token, to: appState.searchText, replacingTrailingPartial: false)
            appState.runQueryAndLayout()
            appState.recordNavigationStateSnapshot(captureScrollAnchor: true)
        } label: {
            InspectorDomainChip(label, tint: tint)
        }
        .buttonStyle(.plain)
        .troveNoFocusRing()
        .help(TroveL10n.f("inspector.v095.vlm.filter_help", fallback: "点按筛选 %@", token))
        .accessibilityLabel(TroveL10n.f("inspector.v095.vlm.filter_help", fallback: "点按筛选 %@", token))
    }
}

// MARK: - v0.9.5 C2PA Content Credentials Badge & Provenance Section

struct InspectorC2PABadgePill: View, Equatable {
    let sourceType: C2PADigitalSourceType
    let verifiedChain: Bool
    let issuer: String?

    var body: some View {
        let tint = Self.tintColor(for: sourceType)
        HStack(spacing: 4) {
            Image(systemName: Self.iconName(for: sourceType, verified: verifiedChain))
                .font(.system(size: 10, weight: .semibold))
            Text(Self.shortLabel(for: sourceType))
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
            if verifiedChain {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 9, weight: .semibold))
            }
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(tint.opacity(0.14), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(tint.opacity(0.28), lineWidth: 0.6)
                .allowsHitTesting(false)
        )
        .help(
            issuer.map {
                TroveL10n.f("inspector.v095.c2pa.badge_issuer_help", fallback: "C2PA 内容凭证 · 签发方：%@", $0)
            } ?? TroveL10n.t("inspector.v095.c2pa.badge_help", fallback: "包含 C2PA 内容凭证元数据")
        )
    }

    static func tintColor(for source: C2PADigitalSourceType) -> Color {
        switch source {
        case .camera: return .green
        case .aiGenerated: return .purple
        case .edited: return .orange
        case .unknown: return .teal
        }
    }

    static func iconName(for source: C2PADigitalSourceType, verified: Bool) -> String {
        switch source {
        case .camera: return verified ? "checkmark.seal.fill" : "camera.aperture"
        case .aiGenerated: return "wand.and.stars"
        case .edited: return "pencil.and.outline"
        case .unknown: return "checkmark.shield.fill"
        }
    }

    static func shortLabel(for source: C2PADigitalSourceType) -> String {
        switch source {
        case .camera: return TroveL10n.t("inspector.v095.c2pa.src.camera", fallback: "C2PA 相机实拍")
        case .aiGenerated: return TroveL10n.t("inspector.v095.c2pa.src.ai", fallback: "C2PA AI 生成")
        case .edited: return TroveL10n.t("inspector.v095.c2pa.src.edited", fallback: "C2PA 已编辑")
        case .unknown: return TroveL10n.t("inspector.v095.c2pa.src.unknown", fallback: "C2PA 内容凭证")
        }
    }
}

struct InspectorC2PAProvenanceSection: View {
    @ObservedObject var appState: AppState
    let itemId: String
    let hintHasC2PA: Bool
    let slabSummary: WallCardC2PASummary?
    let animationsEnabled: Bool

    @ViewState private var c2paInfo: AssetC2PAInfo? = nil
    @ViewState private var hasLoaded: Bool = false

    private var shouldRenderSection: Bool {
        hintHasC2PA || slabSummary != nil || (c2paInfo?.hasC2PA == true)
    }

    var body: some View {
        Group {
            if shouldRenderSection {
                let effectiveSource = c2paInfo?.digitalSourceType ?? slabSummary?.digitalSourceType ?? .unknown
                let effectiveIssuer = c2paInfo?.issuer ?? slabSummary?.issuer
                let verified = c2paInfo?.verifiedChain ?? false

                TroveGlassDivider()
                InspectorDisclosureSection(
                    TroveL10n.t("inspector.v095.c2pa.title", fallback: "C2PA 内容凭证"),
                    animationsEnabled: animationsEnabled
                ) {
                    InspectorC2PABadgePill(
                        sourceType: effectiveSource,
                        verifiedChain: verified,
                        issuer: effectiveIssuer
                    )
                    .equatable()
                } content: {
                    VStack(alignment: .leading, spacing: 6) {
                        InspectorDomainKVRow(
                            TroveL10n.t("inspector.v095.c2pa.source_label", fallback: "数字来源"),
                            InspectorC2PABadgePill.shortLabel(for: effectiveSource)
                        )
                        InspectorDomainKVRow(
                            TroveL10n.t("inspector.v095.c2pa.chain_label", fallback: "签名链状态"),
                            verified
                                ? TroveL10n.t("inspector.v095.c2pa.chain_verified", fallback: "已验证签名链")
                                : TroveL10n.t("inspector.v095.c2pa.chain_declared", fallback: "已声明清单（未链式验签）")
                        )
                        if let issuer = effectiveIssuer, !issuer.isEmpty {
                            InspectorDomainKVRow(
                                TroveL10n.t("inspector.v095.c2pa.issuer", fallback: "签发方"),
                                issuer
                            )
                        }
                        if let gen = c2paInfo?.claimGenerator, !gen.isEmpty {
                            InspectorDomainKVRow(
                                TroveL10n.t("inspector.v095.c2pa.generator", fallback: "生成工具"),
                                gen
                            )
                        }
                        if let signedAt = c2paInfo?.signedAt, !signedAt.isEmpty {
                            InspectorDomainKVRow(
                                TroveL10n.t("inspector.v095.c2pa.signed_at", fallback: "签发时间"),
                                signedAt
                            )
                        }
                        if let actions = c2paInfo?.actions, !actions.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(TroveL10n.t("inspector.v095.c2pa.actions", fallback: "声明编辑操作"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                FlowLayout(spacing: 4, lineSpacing: 4) {
                                    ForEach(Array(actions.prefix(8).enumerated()), id: \.offset) { _, act in
                                        InspectorDomainChip(act, tint: .teal)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .task(id: "\(itemId)|\(appState.libHandle?.rev ?? 0)") {
            hasLoaded = false
            c2paInfo = nil
            guard !itemId.isEmpty, let lib = appState.libHandle else { return }
            let iid = itemId
            let fetched = await Task.detached(priority: .utility) {
                lib.getC2PA(assetId: iid)
            }.value
            guard !Task.isCancelled else { return }
            c2paInfo = fetched
            hasLoaded = true
        }
    }
}

// MARK: - v0.9.5 Asset Revision Chain Section (listRevisions / createRevision / restoreRevision / deleteRevision)

struct InspectorRevisionChainSection: View {
    @ObservedObject var appState: AppState
    let itemId: String
    let slabRevisionCount: UInt16?
    let animationsEnabled: Bool

    @ViewState private var revisions: [AssetRevisionRecord] = []
    @ViewState private var isLoading: Bool = false
    @ViewState private var isMutating: Bool = false
    @ViewState private var showCreatePopover: Bool = false
    @ViewState private var draftLabel: String = ""
    @ViewState private var pendingDeleteRevision: AssetRevisionRecord? = nil
    @ViewState private var refreshNonce: UInt64 = 0

    private static let revDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .short
        df.timeStyle = .short
        return df
    }()

    private var canMutateRevisions: Bool {
        appState.isWritable
            && appState.libraryKind == .troveManaged
            && !appState.isInPlaceLibrary
            && !appState.isApplePhotosLibrary
    }

    private var displayedCount: Int {
        max(revisions.count, Int(slabRevisionCount ?? 0))
    }

    var body: some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.v095.rev.title", fallback: "资产版本链"),
            initiallyExpanded: displayedCount > 0,
            animationsEnabled: animationsEnabled
        ) {
            if displayedCount > 0 {
                Text("\(displayedCount)")
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.blue.opacity(0.14), in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                if appState.isInPlaceLibrary {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.caption2)
                            .foregroundStyle(.teal)
                            .padding(.top, 1)
                        Text(TroveL10n.t("inspector.v095.rev.inplace_readonly", fallback: "原位挂载库模式下版本链仅只读查看，绝不覆写磁盘原文件；托管库 (.trovelib) 支持新建快照与一键回滚。"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        TroveGlassTokens.recessedWellFill,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                } else if appState.libraryKind == .eagleLegacy || appState.isApplePhotosLibrary {
                    Text(TroveL10n.t("inspector.v095.rev.managed_only", fallback: "资产版本链仅在 Trove 托管库 (.trovelib) 中可用。"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack(spacing: 6) {
                        Button {
                            draftLabel = ""
                            showCreatePopover.toggle()
                        } label: {
                            Label(
                                TroveL10n.t("inspector.v095.rev.create_btn", fallback: "新建版本快照"),
                                systemImage: "clock.badge.plus"
                            )
                            .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!canMutateRevisions || isMutating)
                        .help(
                            appState.isWritable
                                ? TroveL10n.t("inspector.v095.rev.create_help", fallback: "为当前素材保存不可变历史版本快照")
                                : appState.readOnlyReasonMessage
                        )
                        .popover(isPresented: $showCreatePopover, arrowEdge: .leading) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(TroveL10n.t("inspector.v095.rev.create_popover_title", fallback: "保存新版本快照"))
                                    .font(.caption.weight(.semibold))
                                TroveGlassTextField(
                                    placeholder: TroveL10n.t("inspector.v095.rev.label_ph", fallback: "版本备注（如「定稿前调色」…）"),
                                    text: $draftLabel,
                                    font: .caption,
                                    showsClearButton: true,
                                    autoFocusOnAppear: true,
                                    onSubmit: { performCreateRevision() }
                                )
                                HStack {
                                    Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                                        showCreatePopover = false
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    Spacer()
                                    Button(TroveL10n.t("inspector.v095.rev.confirm_create", fallback: "保存快照")) {
                                        performCreateRevision()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                            }
                            .padding(12)
                            .frame(width: 260)
                            .troveGlassPanel(edge: .floating)
                        }

                        if isLoading || isMutating {
                            ProgressView()
                                .controlSize(.mini)
                        }

                        Spacer()
                    }
                }

                if revisions.isEmpty && !isLoading {
                    Text(TroveL10n.t("inspector.v095.rev.empty", fallback: "暂无历史版本快照"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(revisions) { rev in
                            revisionRow(rev)
                        }
                    }
                }
            }
        }
        .alert(
            TroveL10n.t("inspector.v095.rev.delete_alert_title", fallback: "删除历史版本快照？"),
            isPresented: Binding(
                get: { pendingDeleteRevision != nil },
                set: { if !$0 { pendingDeleteRevision = nil } }
            ),
            presenting: pendingDeleteRevision
        ) { rev in
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                pendingDeleteRevision = nil
            }
            Button(TroveL10n.t("inspector.v095.rev.delete_confirm_btn", fallback: "删除快照"), role: .destructive) {
                pendingDeleteRevision = nil
                performDeleteRevision(rev)
            }
        } message: { rev in
            Text(
                TroveL10n.f(
                    "inspector.v095.rev.delete_alert_msg",
                    fallback: "将移除版本 v%lld（%@），当前主文件不受影响。",
                    rev.revNum,
                    rev.label.isEmpty ? sourceDisplayLabel(rev.source) : rev.label
                )
            )
        }
        .task(id: "\(itemId)|\(appState.libHandle?.rev ?? 0)|\(refreshNonce)") {
            await loadRevisions()
        }
    }

    private func revisionRow(_ rev: AssetRevisionRecord) -> some View {
        let titleText = rev.label.isEmpty ? sourceDisplayLabel(rev.source) : rev.label
        let dateText: String = {
            guard rev.createdAtMs > 0 else { return "" }
            return Self.revDateFormatter.string(from: Date(timeIntervalSince1970: Double(rev.createdAtMs) / 1000.0))
        }()
        let metaLine = [TroveFormat.bytes(rev.sizeBytes), dateText].filter { !$0.isEmpty }.joined(separator: " · ")

        return HStack(spacing: 7) {
            Text("v\(rev.revNum)")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.blue)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.blue.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))

            VStack(alignment: .leading, spacing: 1.5) {
                Text(titleText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(metaLine)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if canMutateRevisions {
                Button {
                    performRestoreRevision(rev)
                } label: {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .troveNoFocusRing()
                .disabled(isMutating)
                .help(TroveL10n.t("inspector.v095.rev.restore_help", fallback: "恢复到此版本（自动备份当前主文件）"))
                .accessibilityLabel(TroveL10n.f("inspector.v095.rev.restore_a11y", fallback: "恢复到版本 v%lld", rev.revNum))

                Button {
                    pendingDeleteRevision = rev
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 22)
                }
                .buttonStyle(.plain)
                .troveNoFocusRing()
                .disabled(isMutating)
                .help(TroveL10n.t("inspector.v095.rev.delete_help", fallback: "删除此历史快照"))
                .accessibilityLabel(TroveL10n.f("inspector.v095.rev.delete_a11y", fallback: "删除版本 v%lld", rev.revNum))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            TroveGlassTokens.controlSurfaceFill,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
    }

    private func sourceDisplayLabel(_ src: AssetRevisionSource) -> String {
        switch src {
        case .manual: return TroveL10n.t("inspector.v095.rev.src.manual", fallback: "手动快照")
        case .externalEdit: return TroveL10n.t("inspector.v095.rev.src.external", fallback: "外部编辑前备份")
        case .preRestore: return TroveL10n.t("inspector.v095.rev.src.prerestore", fallback: "回滚前自动备份")
        }
    }

    private func loadRevisions() async {
        guard !itemId.isEmpty, let lib = appState.libHandle, appState.libraryKind != .eagleLegacy else {
            revisions = []
            return
        }
        isLoading = true
        let iid = itemId
        let fetched = await Task.detached(priority: .utility) {
            lib.listRevisions(assetId: iid) ?? []
        }.value
        guard !Task.isCancelled else { return }
        revisions = fetched.sorted { $0.revNum > $1.revNum }
        isLoading = false
    }

    private func performCreateRevision() {
        showCreatePopover = false
        guard canMutateRevisions else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard let lib = appState.libHandle, !itemId.isEmpty else { return }
        let iid = itemId
        let label = draftLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        draftLabel = ""
        isMutating = true
        appState.writeQueue.async {
            let created = lib.createRevision(assetId: iid, label: label.isEmpty ? nil : label, source: .manual)
            DispatchQueue.main.async {
                isMutating = false
                if let res = created {
                    refreshNonce &+= 1
                    appState.loadPrimaryInspector(immediate: true)
                    appState.wallView?.requestRender()
                    appState.showToast(
                        TroveL10n.f("inspector.v095.rev.created_toast", fallback: "已创建版本快照 v%lld", res.revNum),
                        severity: .success
                    )
                } else {
                    appState.showToast(
                        TroveL10n.t("inspector.v095.rev.create_failed", fallback: "创建版本快照失败"),
                        severity: .warning
                    )
                }
            }
        }
    }

    private func performRestoreRevision(_ rev: AssetRevisionRecord) {
        guard canMutateRevisions else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard let lib = appState.libHandle, !itemId.isEmpty else { return }
        let iid = itemId
        let memberId = rev.memberId
        let revNum = rev.revNum
        isMutating = true
        appState.writeQueue.async {
            let restored = lib.restoreRevision(assetId: iid, memberId: memberId, backupCurrent: true)
            DispatchQueue.main.async {
                isMutating = false
                if restored != nil {
                    refreshNonce &+= 1
                    appState.mediaPipeline?.invalidateItem(itemId: iid)
                    appState.loadPrimaryInspector(immediate: true)
                    appState.wallView?.requestRender()
                    CoreSpotlightIndexer.shared.scheduleIncrementalSync(for: appState, reason: "revision_restore")
                    appState.showToast(
                        TroveL10n.f("inspector.v095.rev.restored_toast", fallback: "已恢复到版本 v%lld（当前原件已自动备份）", revNum),
                        severity: .success
                    )
                } else {
                    appState.showToast(
                        TroveL10n.t("inspector.v095.rev.restore_failed", fallback: "恢复版本失败"),
                        severity: .warning
                    )
                }
            }
        }
    }

    private func performDeleteRevision(_ rev: AssetRevisionRecord) {
        guard canMutateRevisions else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard let lib = appState.libHandle, !itemId.isEmpty else { return }
        let iid = itemId
        let memberId = rev.memberId
        let revNum = rev.revNum
        isMutating = true
        appState.writeQueue.async {
            let deleted = lib.deleteRevision(assetId: iid, memberId: memberId)
            DispatchQueue.main.async {
                isMutating = false
                if deleted != nil {
                    refreshNonce &+= 1
                    appState.loadPrimaryInspector(immediate: true)
                    appState.wallView?.requestRender()
                    appState.showToast(
                        TroveL10n.f("inspector.v095.rev.deleted_toast", fallback: "已删除版本快照 v%lld", revNum)
                    )
                } else {
                    appState.showToast(
                        TroveL10n.t("inspector.v095.rev.delete_failed", fallback: "删除版本快照失败"),
                        severity: .warning
                    )
                }
            }
        }
    }
}

// MARK: - v0.9.5 AIGC Lineage & One-Click LUT Reference Linker Section

struct InspectorAssetLineageSection: View {
    @ObservedObject var appState: AppState
    let itemId: String
    let normExt: String
    let links: [AssetLinkRecord]
    let slabLinkCount: UInt16?
    let hasAIMeta: Bool
    let animationsEnabled: Bool

    @ViewState private var isReconciling: Bool = false
    @ViewState private var showLUTPickerPopover: Bool = false
    @ViewState private var lutSearchQuery: String = ""
    @ViewState private var lutCandidates: [(id: String, name: String, ext: String)] = []
    @ViewState private var isLoadingLUTCandidates: Bool = false

    private var effectiveLinkCount: Int {
        max(links.count, Int(slabLinkCount ?? 0))
    }

    private var isSelfLUT: Bool {
        normExt == "cube" || normExt == "3dl" || normExt == "look"
    }

    private var filteredLUTCandidates: [(id: String, name: String, ext: String)] {
        let q = lutSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return lutCandidates }
        return lutCandidates.filter {
            $0.name.lowercased().contains(q) || $0.ext.lowercased().contains(q)
        }
    }

    var body: some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.v095.lineage.title", fallback: "血缘关联与 LUT 参考"),
            initiallyExpanded: effectiveLinkCount > 0 || hasAIMeta,
            animationsEnabled: animationsEnabled
        ) {
            if effectiveLinkCount > 0 {
                Text("\(effectiveLinkCount)")
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.cyan)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.cyan.opacity(0.14), in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                if links.isEmpty {
                    Text(TroveL10n.t("inspector.v095.lineage.empty", fallback: "尚未建立血缘或 LUT 参考关联"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(links.prefix(12)) { link in
                            lineageLinkRow(link)
                        }
                    }
                }

                // Action Row: Auto-Reconcile AIGC Lineage + One-Click LUT Reference Linker
                HStack(spacing: 6) {
                    if appState.libraryKind != .eagleLegacy {
                        Button {
                            reconcileAIGCLineage()
                        } label: {
                            HStack(spacing: 4) {
                                if isReconciling {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Image(systemName: "point.3.connected.trianglepath.dotted")
                                }
                                Text(TroveL10n.t("inspector.v095.lineage.reconcile_btn", fallback: "对齐 AIGC 血缘"))
                                    .lineLimit(1)
                            }
                            .font(.caption2.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!appState.isWritable || isReconciling)
                        .help(
                            appState.isWritable
                                ? TroveL10n.t("inspector.v095.lineage.reconcile_help", fallback: "自动解析并关联本素材的 Prompt、工作流与模型血缘")
                                : appState.readOnlyReasonMessage
                        )
                    }

                    if !isSelfLUT {
                        Button {
                            lutSearchQuery = ""
                            showLUTPickerPopover.toggle()
                        } label: {
                            Label(
                                TroveL10n.t("inspector.v095.lineage.link_lut_btn", fallback: "关联 LUT"),
                                systemImage: "camera.filters"
                            )
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!appState.isWritable)
                        .help(
                            appState.isWritable
                                ? TroveL10n.t("inspector.v095.lineage.link_lut_help", fallback: "为当前素材一键建立 lut_reference 调色预设关联")
                                : appState.readOnlyReasonMessage
                        )
                        .popover(isPresented: $showLUTPickerPopover, arrowEdge: .leading) {
                            lutPickerPopoverContent
                        }
                    }

                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func lineageLinkRow(_ link: AssetLinkRecord) -> some View {
        let isOutgoing = (link.srcAssetId == itemId)
        let targetId = isOutgoing ? link.dstAssetId : link.srcAssetId
        let isVaultHidden = appState.isItemHiddenInLockedVault(itemId: targetId)
        let targetIdx = isVaultHidden ? nil : appState.itemIndex(forItemId: targetId)
        let targetName: String = {
            if isVaultHidden {
                return TroveL10n.t("inspector.v095.lineage.vault_hidden", fallback: "私密空间关联项（已锁定）")
            }
            return targetIdx.flatMap { appState.libHandle?.itemBrief(itemIdx: $0)?.name }
                ?? String(targetId.prefix(14))
        }()
        let badgeColor = Self.colorForLinkKind(link.linkKind)

        return Button {
            if let idx = targetIdx {
                appState.openLightbox(itemIdx: idx)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: Self.iconForLinkKind(link.linkKind))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(badgeColor)
                Text(targetName)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(isVaultHidden ? .secondary : .primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(Self.labelForLinkKind(link.linkKind))
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(badgeColor.opacity(0.14), in: Capsule())
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(
                TroveGlassTokens.controlSurfaceFill,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .troveNoFocusRing()
        .disabled(targetIdx == nil)
    }

    private var lutPickerPopoverContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(TroveL10n.t("inspector.v095.lineage.lut_picker_title", fallback: "选择 LUT 调色预设 (lut_reference)"))
                    .font(.caption.weight(.semibold))
                Spacer()
                if isLoadingLUTCandidates {
                    ProgressView()
                        .controlSize(.mini)
                }
            }

            TroveGlassTextField(
                placeholder: TroveL10n.t("inspector.v095.lineage.lut_search_ph", fallback: "筛选 .cube / .3dl / .look 名称…"),
                text: $lutSearchQuery,
                leadingIcon: "magnifyingglass",
                font: .caption,
                showsClearButton: true,
                autoFocusOnAppear: true
            )

            if filteredLUTCandidates.isEmpty && !isLoadingLUTCandidates {
                Text(TroveL10n.t("inspector.v095.lineage.lut_empty", fallback: "当前资源库中未找到 .cube / .3dl / .look 调色文件"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 10)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(filteredLUTCandidates.prefix(40), id: \.id) { lut in
                            Button {
                                showLUTPickerPopover = false
                                appState.createAssetLink(
                                    srcId: itemId,
                                    dstId: lut.id,
                                    linkKind: "lut_reference"
                                ) { ok in
                                    if ok {
                                        appState.loadPrimaryInspector(immediate: true)
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "camera.filters")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                    Text(lut.name)
                                        .font(.caption)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(lut.ext.uppercased())
                                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 5)
                                .background(
                                    TroveGlassTokens.recessedWellFill,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .troveNoFocusRing()
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
        }
        .padding(12)
        .frame(width: 284)
        .troveGlassPanel(edge: .floating)
        .task {
            await loadLUTCandidates()
        }
    }

    private func loadLUTCandidates() async {
        guard let lib = appState.libHandle else {
            lutCandidates = []
            return
        }
        isLoadingLUTCandidates = true
        let hiddenVaultIds = appState.privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )
        let vaultClause = appState.vaultExclusionQueryClause(hiddenIds: hiddenVaultIds)
        let currentId = itemId
        let found: [(id: String, name: String, ext: String)] = await Task.detached(priority: .userInitiated) {
            var seen = Set<String>()
            var out: [(String, String, String)] = []
            for ext in ["cube", "3dl", "look"] {
                let effectiveQuery = vaultClause.isEmpty ? "ext:\(ext)" : "ext:\(ext) \(vaultClause)"
                guard let qh = lib.runQueryV2(q: effectiveQuery) else { continue }
                let cap = min(qh.total, 80)
                for pos in 0..<cap {
                    guard let idx = qh.itemIdx(at: pos),
                          let brief = lib.itemBrief(itemIdx: idx),
                          !brief.id.isEmpty,
                          brief.id != currentId
                    else { continue }
                    if !hiddenVaultIds.isEmpty,
                       brief.folders.contains(where: { hiddenVaultIds.contains($0) })
                    {
                        continue
                    }
                    if seen.insert(brief.id).inserted {
                        out.append((brief.id, brief.name, brief.ext))
                    }
                }
            }
            return out.sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
        }.value
        guard !Task.isCancelled else { return }
        lutCandidates = found
        isLoadingLUTCandidates = false
    }

    private func reconcileAIGCLineage() {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard let lib = appState.libHandle, !itemId.isEmpty else { return }
        let iid = itemId
        isReconciling = true
        appState.writeQueue.async {
            let res = lib.reconcileAIGCLinks(assetIds: [iid], dryRun: false)
            DispatchQueue.main.async {
                isReconciling = false
                if let res {
                    if res.created > 0 {
                        appState.loadPrimaryInspector(immediate: true)
                        appState.showToast(
                            TroveL10n.f("inspector.v095.lineage.reconcile_done", fallback: "已自动建立 %d 条 AIGC 血缘关联", res.created),
                            severity: .success
                        )
                    } else {
                        appState.showToast(
                            TroveL10n.t("inspector.v095.lineage.reconcile_none", fallback: "未发现可新增的 AIGC 血缘关联（或已全部对齐）")
                        )
                    }
                } else {
                    appState.showToast(
                        TroveL10n.t("inspector.v095.lineage.reconcile_failed", fallback: "对齐 AIGC 血缘失败"),
                        severity: .warning
                    )
                }
            }
        }
    }

    private static func iconForLinkKind(_ kind: String) -> String {
        switch kind {
        case "prompt_output": return "text.quote"
        case "workflow_output": return "point.3.connected.trianglepath.dotted"
        case "model_sample": return "cpu"
        case "lut_reference": return "camera.filters"
        case "book_excerpt": return "book.pages"
        case "derived_from": return "arrow.branch"
        default: return "link"
        }
    }

    private static func colorForLinkKind(_ kind: String) -> Color {
        switch kind {
        case "prompt_output", "workflow_output", "model_sample": return .purple
        case "lut_reference": return .orange
        case "book_excerpt": return .teal
        case "derived_from": return .blue
        default: return .cyan
        }
    }

    private static func labelForLinkKind(_ kind: String) -> String {
        switch kind {
        case "prompt_output": return TroveL10n.t("model.cond.link.prompt_output", fallback: "Prompt 产出")
        case "workflow_output": return TroveL10n.t("model.cond.link.workflow_output", fallback: "工作流产出")
        case "model_sample": return TroveL10n.t("model.cond.link.model_sample", fallback: "模型示例")
        case "lut_reference": return TroveL10n.t("model.cond.link.lut_reference", fallback: "LUT 参考")
        case "book_excerpt": return TroveL10n.t("model.cond.link.book_excerpt", fallback: "画册摘页")
        case "derived_from": return TroveL10n.t("model.cond.link.derived_from", fallback: "衍生来源")
        default: return TroveL10n.t("model.cond.link.related", fallback: "一般关联")
        }
    }
}
