import Accelerate
import AppKit
import SwiftUI

// MARK: - Apple-Native Liquid Glass Inspector Building Blocks

private struct TroveShouldPersistPreferencesKey: EnvironmentKey {
    static let defaultValue: Bool = true
}

extension EnvironmentValues {
    var troveShouldPersistPreferences: Bool {
        get { self[TroveShouldPersistPreferencesKey.self] }
        set { self[TroveShouldPersistPreferencesKey.self] = newValue }
    }
}

struct InspectorDisclosureSection<Trailing: View, Content: View>: View {
    let title: String
    let count: Int?
    let initiallyExpanded: Bool
    let cardStyle: Bool
    let animationsEnabled: Bool
    let storageKey: String?
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.troveShouldPersistPreferences) private var shouldPersistPreferences
    @ViewState private var expandedOverride: Bool?
    @ViewState private var isHeaderHovered: Bool = false

    init(
        _ title: String,
        count: Int? = nil,
        initiallyExpanded: Bool = true,
        cardStyle: Bool = false,
        animationsEnabled: Bool = true,
        storageKey: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.count = count
        self.initiallyExpanded = initiallyExpanded
        self.cardStyle = cardStyle
        self.animationsEnabled = animationsEnabled
        self.storageKey = storageKey
        self.trailing = trailing
        self.content = content
    }

    private var resolvedDefaultsKey: String {
        let base: String
        if let custom = storageKey?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            base = custom
        } else {
            base = title
        }
        return "trove.inspector.sectionExpanded.\(base)"
    }

    private var isExpanded: Bool {
        if let expandedOverride {
            return expandedOverride
        }
        if shouldPersistPreferences,
           let saved = UserDefaults.standard.object(forKey: resolvedDefaultsKey) as? Bool
        {
            return saved
        }
        return initiallyExpanded
    }

    var body: some View {
        let stack = VStack(alignment: .leading, spacing: isExpanded ? 10 : 0) {
            HStack(spacing: 4) {
                Button {
                    let nextExpanded = !isExpanded
                    troveWithAnimation(
                        enabled: animationsEnabled,
                        reduceMotion: reduceMotion,
                        TroveMotion.disclosure
                    ) {
                        expandedOverride = nextExpanded
                    }
                    if shouldPersistPreferences {
                        UserDefaults.standard.set(nextExpanded, forKey: resolvedDefaultsKey)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(isHeaderHovered ? .secondary : .tertiary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: TroveGlassTokens.sidebarChevronSlot, height: 16)

                        Text(title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(isHeaderHovered ? .primary : .secondary)
                            .lineLimit(1)

                        if let count, count > 0 {
                            Text("\(count)")
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 1)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .troveNoFocusRing()
                .onHover { hovering in
                    isHeaderHovered = hovering
                }
                .troveMotion(TroveMotion.hover, value: isHeaderHovered, enabled: animationsEnabled)

                Spacer(minLength: 6)

                trailing()
            }

            if isExpanded {
                content()
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

        if cardStyle {
            stack
                .padding(.horizontal, TroveGlassTokens.cardPaddingH)
                .padding(.vertical, TroveGlassTokens.cardPaddingV)
                .troveGlassCard(cornerRadius: TroveGlassTokens.cardRadius)
        } else {
            stack
        }
    }
}

extension InspectorDisclosureSection where Trailing == EmptyView {
    init(
        _ title: String,
        count: Int? = nil,
        initiallyExpanded: Bool = true,
        cardStyle: Bool = false,
        animationsEnabled: Bool = true,
        storageKey: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.count = count
        self.initiallyExpanded = initiallyExpanded
        self.cardStyle = cardStyle
        self.animationsEnabled = animationsEnabled
        self.storageKey = storageKey
        self.trailing = { EmptyView() }
        self.content = content
    }
}

struct InspectorInfoRow: View {
    let label: String
    let value: String
    var monospaced: Bool = false
    var labelWidth: CGFloat = 58

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: labelWidth, alignment: .leading)
            Spacer(minLength: 4)
            if monospaced {
                Text(value)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(2)
                    .textSelection(.enabled)
            } else {
                Text(value)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Fluid proportional meter row for Scope Overview histograms (zero clipping at 272pt & 500k+ counts).
struct InspectorProportionalBarRow<Leading: View>: View {
    let count: Int
    let fraction: CGFloat
    let isSelected: Bool
    var isDisabled: Bool = false
    var animationsEnabled: Bool = true
    let action: () -> Void
    @ViewBuilder let leading: () -> Leading

    @ViewState private var isHovered: Bool = false

    var body: some View {
        let rowShape = RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
        let clampedFraction = max(0, min(1, fraction))

        Button(action: action) {
            HStack(spacing: 8) {
                leading()

                GeometryReader { geo in
                    let barW = max(1, geo.size.width)
                    let fillW: CGFloat = count > 0 ? max(3, barW * clampedFraction) : 0
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(TroveGlassTokens.inputWellFill)
                        Capsule()
                            .fill(isSelected ? Color.accentColor : Color.secondary.opacity(isHovered ? 0.65 : 0.45))
                            .frame(width: fillW)
                    }
                    .frame(height: 4)
                    .frame(maxHeight: .infinity, alignment: .center)
                }
                .frame(minWidth: 34, maxWidth: .infinity)
                .frame(height: 14)

                Text(TroveFormat.count(count))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 26, alignment: .trailing)
            }
            .padding(.vertical, 3.5)
            .padding(.horizontal, 6)
            .background {
                if isSelected {
                    rowShape.fill(TroveGlassTokens.rowSelectedFill)
                } else if isHovered && !isDisabled {
                    rowShape.fill(TroveGlassTokens.rowHoverFill)
                }
            }
            .contentShape(rowShape)
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .troveNoFocusRing()
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.42 : 1.0)
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
        .troveMotion(TroveMotion.subtleState, value: isSelected, enabled: animationsEnabled)
    }
}

/// Compact inline copy button with calm checkmark confirmation and zero blue focus ring.
struct InspectorCopyActionButton: View {
    let title: String
    var systemImage: String? = nil
    var animationsEnabled: Bool = true
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var showCopied: Bool = false
    @ViewState private var isHovered: Bool = false
    @ViewState private var resetTask: Task<Void, Never>? = nil

    var body: some View {
        Button {
            action()
            resetTask?.cancel()
            troveWithAnimation(enabled: animationsEnabled, reduceMotion: reduceMotion, TroveMotion.subtleState) {
                showCopied = true
            }
            resetTask = Task {
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    troveWithAnimation(enabled: animationsEnabled, reduceMotion: reduceMotion, TroveMotion.subtleState) {
                        showCopied = false
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                if showCopied {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9.5, weight: .bold))
                    Text(TroveL10n.t("inspector.copied", fallback: "已复制"))
                } else {
                    if let systemImage {
                        Image(systemName: systemImage)
                            .font(.system(size: 9.5, weight: .medium))
                    }
                    Text(title)
                }
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(showCopied ? Color.green : Color.accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                (showCopied ? Color.green.opacity(0.12) : (isHovered ? TroveGlassTokens.rowHoverFill : Color.clear)),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .troveNoFocusRing()
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
        }
    }
}

struct InspectorStarRow: View {
    let rating: Int
    var showClearButton: Bool = false
    var allowClearWhenZero: Bool = false
    var isDisabled: Bool = false
    var animationsEnabled: Bool = true
    let onSelect: (Int) -> Void

    @ViewState private var hoveredStar: Int? = nil
    @ViewState private var clearHovered: Bool = false

    var body: some View {
        let displayRating = isDisabled ? rating : (hoveredStar ?? rating)
        let canClear = showClearButton && (allowClearWhenZero || rating > 0)

        HStack(spacing: 1) {
            ForEach(1...5, id: \.self) { n in
                let filled = n <= displayRating
                let isPreview = hoveredStar != nil && n <= (hoveredStar ?? 0) && n > rating

                Button {
                    onSelect(rating == n ? 0 : n)
                } label: {
                    Image(systemName: filled ? "star.fill" : "star")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(
                            filled
                                ? (isPreview ? Color.orange.opacity(0.68) : Color.orange.opacity(0.92))
                                : Color.secondary.opacity(0.42)
                        )
                        .frame(width: 19, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TroveRestrainedPressButtonStyle())
                .troveNoFocusRing()
                .disabled(isDisabled)
                .help(TroveL10n.f("inspector.rating.star_n", fallback: "%d 星", n))
                .accessibilityLabel(TroveL10n.f("inspector.rating.star_n", fallback: "%d 星", n))
                .onHover { hovering in
                    if hovering {
                        hoveredStar = n
                    } else if hoveredStar == n {
                        hoveredStar = nil
                    }
                }
            }

            if showClearButton {
                // Fixed 20x20 reserved trailing slot prevents horizontal star-row jump when rating toggles 0 <-> 1...5.
                ZStack {
                    if canClear {
                        Button {
                            onSelect(0)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(clearHovered ? Color.primary.opacity(0.75) : Color.secondary.opacity(0.55))
                                .frame(width: 20, height: 20)
                                .background(
                                    clearHovered ? TroveGlassTokens.rowHoverFill : Color.clear,
                                    in: Circle()
                                )
                                .contentShape(Circle())
                        }
                        .buttonStyle(TroveRestrainedPressButtonStyle())
                        .troveNoFocusRing()
                        .disabled(isDisabled)
                        .help(TroveL10n.t("inspector.rating.clear", fallback: "清除评分"))
                        .accessibilityLabel(TroveL10n.t("inspector.rating.clear", fallback: "清除评分"))
                        .onHover { hovering in
                            clearHovered = hovering
                        }
                    }
                }
                .frame(width: 20, height: 20)
                .padding(.leading, 3)
            }
        }
        .opacity(isDisabled ? 0.48 : 1.0)
        .troveMotion(TroveMotion.hover, value: hoveredStar, enabled: animationsEnabled)
        .troveMotion(TroveMotion.subtleState, value: rating, enabled: animationsEnabled)
    }
}

struct InspectorTriagePicker: View {
    let selection: TriageFlag
    var isDisabled: Bool = false
    var animationsEnabled: Bool = true
    let onChange: (TriageFlag) -> Void

    private static let orderedOptions: [TriageFlag] = [.none, .pick, .reject]

    var body: some View {
        TroveGlassSegmentedControl(
            options: Self.orderedOptions,
            selection: Binding(
                get: { selection },
                set: { next in
                    guard !isDisabled else { return }
                    onChange(next)
                }
            ),
            title: { flag in
                switch flag {
                case .none: return TroveL10n.t("inspector.triage.none", fallback: "未标")
                case .pick: return TroveL10n.t("inspector.triage.pick", fallback: "精选")
                case .reject: return TroveL10n.t("inspector.triage.reject", fallback: "淘汰")
                }
            },
            compact: true,
            darkStage: false,
            equalWidth: false,
            animationsEnabled: animationsEnabled
        )
        .fixedSize()
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.48 : 1.0)
        .accessibilityLabel(TroveL10n.t("inspector.triage.label", fallback: "审片状态"))
    }
}

struct InspectorTokenPill: View {
    let title: String
    var systemImage: String? = nil
    var count: Int? = nil
    var isDisabled: Bool = false
    var onTap: (() -> Void)? = nil
    var onRemove: (() -> Void)? = nil

    @ViewState private var isHovered: Bool = false
    @ViewState private var isRemoveHovered: Bool = false

    var body: some View {
        HStack(spacing: 3) {
            Button {
                onTap?()
            } label: {
                HStack(spacing: 4) {
                    if let systemImage {
                        Image(systemName: systemImage)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let count {
                        Text("\(count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 8)
                .padding(.trailing, onRemove == nil ? 8 : 2)
                .padding(.vertical, 3.5)
                .contentShape(Capsule())
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .troveNoFocusRing()
            .disabled(isDisabled)

            if let onRemove {
                Button {
                    onRemove()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(isRemoveHovered ? Color.primary : Color.secondary.opacity(0.65))
                        .frame(width: 16, height: 16)
                        .background(
                            isRemoveHovered ? TroveGlassTokens.rowHoverFill : Color.clear,
                            in: Circle()
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .troveNoFocusRing()
                .disabled(isDisabled)
                .padding(.trailing, 3)
                .help(TroveL10n.f("inspector.token.remove", fallback: "移除 %@", title))
                .accessibilityLabel(TroveL10n.f("inspector.token.remove", fallback: "移除 %@", title))
                .onHover { hovering in
                    isRemoveHovered = hovering
                }
            }
        }
        .background(
            isHovered ? TroveGlassTokens.recessedWellHoverFill : TroveGlassTokens.recessedWellFill,
            in: Capsule()
        )
        .opacity(isDisabled ? 0.48 : 1.0)
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered)
        .troveMotion(TroveMotion.hover, value: isRemoveHovered)
    }
}

struct InspectorColorWell: View {
    let color: Color
    let hex: String
    let isCopied: Bool
    let onCopy: () -> Void
    var onCopyFormat: ((String, String) -> Void)? = nil
    let onFilterSimilar: () -> Void
    let onFindColorSimilar: () -> Void

    @ViewState private var isHovered: Bool = false

    private var rgbComponents: (r: Int, g: Int, b: Int) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard cleaned.count == 6, let val = UInt32(cleaned, radix: 16) else { return (0, 0, 0) }
        return (Int((val >> 16) & 0xFF), Int((val >> 8) & 0xFF), Int(val & 0xFF))
    }

    private var prefersDarkCheckmark: Bool {
        let (r, g, b) = rgbComponents
        let luma = (0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)) / 255.0
        return luma > 0.68
    }

    private func formattedValues() -> [(label: String, text: String)] {
        let (ri, gi, bi) = rgbComponents
        let r = Double(ri) / 255.0
        let g = Double(gi) / 255.0
        let b = Double(bi) / 255.0

        // HSL
        let cMax = max(r, max(g, b))
        let cMin = min(r, min(g, b))
        let d = cMax - cMin
        let l = (cMax + cMin) * 0.5
        let s: Double = d == 0 ? 0 : d / (1 - abs(2 * l - 1))
        var h: Double = 0
        if d != 0 {
            if cMax == r { h = 60 * (((g - b) / d).truncatingRemainder(dividingBy: 6)) }
            else if cMax == g { h = 60 * (((b - r) / d) + 2) }
            else { h = 60 * (((r - g) / d) + 4) }
        }
        if h < 0 { h += 360 }

        // OKLCH (sRGB -> Linear -> OKLab -> OKLCH)
        func toLinear(_ c: Double) -> Double {
            c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
        }
        let lr = toLinear(r), lg = toLinear(g), lb = toLinear(b)
        let l_ = cbrt(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb)
        let m_ = cbrt(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb)
        let s_ = cbrt(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb)
        let okL = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_
        let okA = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_
        let okB = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_
        let okC = sqrt(okA * okA + okB * okB)
        var okH = atan2(okB, okA) * 180.0 / .pi
        if okH < 0 { okH += 360.0 }

        let rgbStr = "rgb(\(ri), \(gi), \(bi))"
        let hslStr = String(format: "hsl(%.0f, %.0f%%, %.0f%%)", h, s * 100.0, l * 100.0)
        let oklchStr = String(format: "oklch(%.3f %.3f %.1f)", okL, okC, okH)
        let cssStr = "--trove-color: \(hex);"
        let swiftUIStr = String(format: "Color(red: %.3f, green: %.3f, blue: %.3f)", r, g, b)

        return [
            ("HEX (\(hex))", hex),
            ("RGB (\(rgbStr))", rgbStr),
            ("HSL (\(hslStr))", hslStr),
            ("OKLCH (\(oklchStr))", oklchStr),
            ("CSS \(TroveL10n.t("inspector.color.css_var", fallback: "变量"))", cssStr),
            ("SwiftUI Color", swiftUIStr),
        ]
    }

    var body: some View {
        Button(action: onCopy) {
            ZStack {
                Circle()
                    .strokeBorder(
                        isCopied
                            ? Color.accentColor.opacity(0.75)
                            : (isHovered ? TroveGlassTokens.specularHoverBorder : Color.clear),
                        lineWidth: 1.5
                    )
                    .frame(width: 26, height: 26)

                Circle()
                    .fill(color)
                    .frame(width: 21, height: 21)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.6)
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.5)
                            .padding(0.5)
                    )
                    .overlay(
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(prefersDarkCheckmark ? Color.black.opacity(0.82) : Color.white)
                            .shadow(color: prefersDarkCheckmark ? .clear : .black.opacity(0.45), radius: 1)
                            .opacity(isCopied ? 1 : 0)
                            .scaleEffect(isCopied ? 1.0 : 0.72)
                    )
            }
            .frame(width: 26, height: 26)
            .contentShape(Circle())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle())
        .troveNoFocusRing()
        .help(TroveL10n.f("inspector.color.help", fallback: "%@ · 点按复制 HEX，右键复制 RGB/HSL/OKLCH/CSS/SwiftUI", hex))
        .accessibilityLabel(TroveL10n.f("inspector.color.a11y", fallback: "主色调 %@", hex))
        .accessibilityHint(TroveL10n.t("inspector.color.a11y_hint", fallback: "点按复制十六进制色值，右键选择更多格式或搜相似色"))
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered)
        .troveMotion(TroveMotion.subtleState, value: isCopied)
        .contextMenu {
            ForEach(formattedValues(), id: \.label) { entry in
                Button(TroveL10n.f("inspector.color.copy_fmt", fallback: "复制 %@", entry.label)) {
                    if let onCopyFormat {
                        onCopyFormat(entry.label, entry.text)
                    } else {
                        TrovePasteboard.copy(entry.text)
                    }
                }
            }
            Divider()
            Button(TroveL10n.t("inspector.color.filter_similar", fallback: "在筛选栏过滤相近色"), action: onFilterSimilar)
            Button(TroveL10n.t("inspector.color.find_similar", fallback: "查找相近色调"), action: onFindColorSimilar)
        }
    }
}

// MARK: - Zero-Dependency Accelerate vImage Real-Time RGB / Luminance Histogram

struct InspectorHistogramData: Equatable, Sendable {
    let red: [Float]
    let green: [Float]
    let blue: [Float]
    let luma: [Float]
}

struct InspectorHistogramView: View {
    let image: NSImage?
    let identityKey: String

    @ViewState private var histData: InspectorHistogramData? = nil
    @ViewState private var lumaOnly: Bool = false
    @ViewState private var toggleHovered: Bool = false

    var body: some View {
        if image != nil {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(TroveL10n.t("inspector.histogram.title", fallback: "直方图"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        lumaOnly.toggle()
                    } label: {
                        Text(lumaOnly ? TroveL10n.t("inspector.histogram.luma", fallback: "亮度") : "RGB")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(toggleHovered ? Color.primary : Color.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                toggleHovered ? TroveGlassTokens.recessedWellHoverFill : TroveGlassTokens.recessedWellFill,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .troveNoFocusRing()
                    .onHover { toggleHovered = $0 }
                    .troveMotion(TroveMotion.hover, value: toggleHovered)
                    .accessibilityLabel(TroveL10n.t("inspector.histogram.toggle_a11y", fallback: "切换 RGB 或亮度直方图"))
                }

                ZStack {
                    if let data = histData {
                        Canvas { ctx, size in
                            let bins = data.luma.count
                            guard bins > 1 else { return }

                            // Subtle tonal-zone quarter gridlines for pro exposure inspection
                            for q in 1...3 {
                                let gx = size.width * CGFloat(q) / 4.0
                                var line = Path()
                                line.move(to: CGPoint(x: gx, y: 2))
                                line.addLine(to: CGPoint(x: gx, y: size.height - 2))
                                ctx.stroke(line, with: .color(Color.primary.opacity(0.055)), lineWidth: 0.5)
                            }

                            func drawChannel(_ values: [Float], fill: Color, stroke: Color?) {
                                var path = Path()
                                path.move(to: CGPoint(x: 0, y: size.height))
                                for i in 0..<bins {
                                    let x = CGFloat(i) / CGFloat(bins - 1) * size.width
                                    let y = size.height - CGFloat(min(1.0, max(0.0, values[i]))) * (size.height - 4)
                                    path.addLine(to: CGPoint(x: x, y: y))
                                }
                                path.addLine(to: CGPoint(x: size.width, y: size.height))
                                path.closeSubpath()
                                ctx.fill(path, with: .color(fill))
                                if let stroke {
                                    ctx.stroke(path, with: .color(stroke), lineWidth: 0.9)
                                }
                            }

                            if !lumaOnly {
                                drawChannel(data.red, fill: Color.red.opacity(0.30), stroke: Color.red.opacity(0.65))
                                drawChannel(data.green, fill: Color.green.opacity(0.28), stroke: Color.green.opacity(0.60))
                                drawChannel(data.blue, fill: Color.blue.opacity(0.30), stroke: Color.blue.opacity(0.65))
                            }
                            drawChannel(
                                data.luma,
                                fill: lumaOnly ? Color.primary.opacity(0.26) : Color.primary.opacity(0.09),
                                stroke: Color.primary.opacity(lumaOnly ? 0.72 : 0.42)
                            )
                        }
                        .padding(3)
                    } else {
                        ProgressView()
                            .controlSize(.mini)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 54, maxHeight: 54)
                .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                .accessibilityLabel(lumaOnly
                    ? TroveL10n.t("inspector.histogram.luma_a11y", fallback: "亮度直方图")
                    : TroveL10n.t("inspector.histogram.rgb_a11y", fallback: "RGB 与亮度直方图"))
            }
            .troveOnChange(of: identityKey) { _, _ in
                histData = nil
            }
            .task(id: "\(identityKey)|\(image.map { ObjectIdentifier($0).hashValue } ?? 0)") {
                histData = nil
                guard let nsImg = image else {
                    return
                }
                let computed = await Task.detached(priority: .utility) { () -> InspectorHistogramData? in
                    guard let cgImg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                        return nil
                    }
                    return Self.computeHistogram(from: cgImg)
                }.value
                if !Task.isCancelled {
                    histData = computed
                }
            }
        }
    }

    nonisolated private static func computeHistogram(from cgImage: CGImage) -> InspectorHistogramData? {
        let sampleW = min(256, max(1, cgImage.width))
        let sampleH = min(256, max(1, cgImage.height))
        let bytesPerRow = sampleW * 4
        var pixels = [UInt8](repeating: 0, count: sampleH * bytesPerRow)

        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &pixels,
                  width: sampleW,
                  height: sampleH,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: cs,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              )
        else { return nil }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        var histA = [vImagePixelCount](repeating: 0, count: 256)
        var histR = [vImagePixelCount](repeating: 0, count: 256)
        var histG = [vImagePixelCount](repeating: 0, count: 256)
        var histB = [vImagePixelCount](repeating: 0, count: 256)

        let err: vImage_Error = pixels.withUnsafeMutableBytes { rawBuf in
            var src = vImage_Buffer(
                data: rawBuf.baseAddress,
                height: vImagePixelCount(sampleH),
                width: vImagePixelCount(sampleW),
                rowBytes: bytesPerRow
            )
            return histA.withUnsafeMutableBufferPointer { aPtr in
                histR.withUnsafeMutableBufferPointer { rPtr in
                    histG.withUnsafeMutableBufferPointer { gPtr in
                        histB.withUnsafeMutableBufferPointer { bPtr in
                            var ptrs: [UnsafeMutablePointer<vImagePixelCount>?] = [
                                aPtr.baseAddress, rPtr.baseAddress, gPtr.baseAddress, bPtr.baseAddress,
                            ]
                            return ptrs.withUnsafeMutableBufferPointer { arrPtr in
                                vImageHistogramCalculation_ARGB8888(&src, arrPtr.baseAddress!, vImage_Flags(kvImageNoFlags))
                            }
                        }
                    }
                }
            }
        }
        guard err == kvImageNoError else { return nil }

        // Downsample 256 bins -> 64 smooth bins & normalize against 98th percentile peak (prevents pure white/black border spikes)
        let bins = 64
        var rBins = [Float](repeating: 0, count: bins)
        var gBins = [Float](repeating: 0, count: bins)
        var bBins = [Float](repeating: 0, count: bins)
        var lBins = [Float](repeating: 0, count: bins)

        for i in 0..<bins {
            var sr: Float = 0, sg: Float = 0, sb: Float = 0
            for j in 0..<4 {
                let idx = i * 4 + j
                sr += Float(histR[idx])
                sg += Float(histG[idx])
                sb += Float(histB[idx])
            }
            rBins[i] = sr
            gBins[i] = sg
            bBins[i] = sb
            lBins[i] = 0.2126 * sr + 0.7152 * sg + 0.0722 * sb
        }

        let innerSlice = (1..<(bins - 1)).flatMap { [rBins[$0], gBins[$0], bBins[$0], lBins[$0]] }
        let peak = max(1.0, innerSlice.max() ?? max(rBins.max() ?? 1, max(gBins.max() ?? 1, bBins.max() ?? 1)))

        return InspectorHistogramData(
            red: rBins.map { min(1.0, $0 / peak) },
            green: gBins.map { min(1.0, $0 / peak) },
            blue: bBins.map { min(1.0, $0 / peak) },
            luma: lBins.map { min(1.0, $0 / peak) }
        )
    }
}

struct InspectorIntelligenceSection: View {
    @ObservedObject var appState: AppState
    @ObservedObject var faceEngine: FaceRecognitionEngine
    @ObservedObject var aiModels: AIModelManager
    @ObservedObject var semanticEngine: SemanticSearchEngine
    @ObservedObject var vision: VisionIntelligence
    let itemIdx: UInt32
    let iid: String
    let hasOCR: Bool
    @Binding var knnRecs: [KNNRecommendation]
    let knnTargetIdx: UInt32?
    let isLoadingKNN: Bool
    let knnEmptyAfterRun: Bool
    let onRunKNN: () -> Void
    let onRunSingleOCR: () -> Void

    @ViewState private var renamingPerson: FacePersonRecord? = nil
    @ViewState private var managingFacesPerson: FacePersonRecord? = nil

    private struct DeduplicatedFaceGroup: Identifiable {
        let id: String
        let representative: FaceOverlayInfo
        let faceRows: [Int]
        var count: Int { faceRows.count }
    }

    private func deduplicatedFaces(from rawFaces: [FaceOverlayInfo]) -> [DeduplicatedFaceGroup] {
        var order: [String] = []
        var grouped: [String: (best: FaceOverlayInfo, rows: [Int])] = [:]
        for face in rawFaces {
            let key = face.personId.isEmpty ? "row_\(face.row)" : face.personId
            if var existing = grouped[key] {
                existing.rows.append(face.row)
                if face.quality > existing.best.quality {
                    existing.best = face
                }
                grouped[key] = existing
            } else {
                order.append(key)
                grouped[key] = (best: face, rows: [face.row])
            }
        }
        return order.compactMap { key in
            guard let entry = grouped[key] else { return nil }
            return DeduplicatedFaceGroup(id: key, representative: entry.best, faceRows: entry.rows)
        }
    }

    var body: some View {
        let isKNNTarget = (knnTargetIdx == itemIdx)
        let isKNNLoadingForItem = isKNNTarget && isLoadingKNN
        let knnActive = isKNNTarget && !isLoadingKNN && !knnRecs.isEmpty
        let knnEmpty = isKNNTarget && !isLoadingKNN && knnEmptyAfterRun && knnRecs.isEmpty
        let isRecognizingThisOCR = (vision.singleOCRItemIdx == Int(itemIdx))
        let itemFaces = faceEngine.itemFaces(itemId: iid).filter { !$0.ignored }
        let faceGroups = deduplicatedFaces(from: itemFaces)
        let peopleById = Dictionary(uniqueKeysWithValues: faceEngine.people.map { ($0.id, $0) })
        let animOn = appState.displayOptions.enableAnimations

        InspectorDisclosureSection(
            TroveL10n.t("inspector.intelligence.title", fallback: "智能"),
            initiallyExpanded: hasOCR || knnActive || isKNNLoadingForItem || !faceGroups.isEmpty,
            animationsEnabled: animOn
        ) {
            VStack(alignment: .leading, spacing: 10) {
                if !faceGroups.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text(TroveL10n.t("inspector.intelligence.people", fallback: "人物"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text("\(faceGroups.count)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                            Spacer()
                            Button(TroveL10n.t("inspector.intelligence.view_all", fallback: "查看全部")) {
                                if appState.lightboxItemIdx != nil { appState.closeLightbox() }
                                appState.setScope(.people)
                            }
                            .buttonStyle(.plain)
                            .troveNoFocusRing()
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                        }
                        FlowLayout(spacing: 6, lineSpacing: 6) {
                            ForEach(faceGroups) { group in
                                let face = group.representative
                                let livePerson = peopleById[face.personId]
                                InspectorFaceChip(
                                    face: face,
                                    occurrenceCount: group.count,
                                    personFaceCount: livePerson?.n,
                                    onTap: {
                                        if appState.lightboxItemIdx != nil { appState.closeLightbox() }
                                        appState.setScope(.person(face.personLabel))
                                    },
                                    onOpenPeople: {
                                        if appState.lightboxItemIdx != nil { appState.closeLightbox() }
                                        appState.setScope(.people)
                                    },
                                    onRename: livePerson.map { p in
                                        { renamingPerson = p }
                                    },
                                    onManageFaces: livePerson.map { p in
                                        { managingFacesPerson = p }
                                    },
                                    onIgnore: {
                                        faceEngine.ignoreFaces(faceRows: group.faceRows, appState: appState)
                                    }
                                )
                            }
                        }
                    }
                }

                if let ocr = appState.extendedMeta.ocrCache[iid], !ocr.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(TroveL10n.t("inspector.intelligence.ocr_text", fallback: "识别文字"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            InspectorCopyActionButton(title: TroveL10n.t("common.copy", fallback: "复制"), animationsEnabled: animOn) {
                                TrovePasteboard.copy(ocr)
                                appState.showToast(TroveL10n.t("inspector.intelligence.ocr_copied", fallback: "已复制识别文字"))
                            }
                        }
                        Text(ocr)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                    }
                }

                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)],
                    spacing: 6
                ) {
                    TroveGlassPillButton(
                        title: TroveL10n.t("inspector.intelligence.similar_visual", fallback: "相似画面"),
                        systemImage: "sparkles",
                        style: .subtle,
                        fillWidth: true,
                        compact: true
                    ) {
                        if appState.lightboxItemIdx != nil { appState.closeLightbox() }
                        appState.findVisualSimilar(itemIdx: itemIdx)
                    }

                    TroveGlassPillButton(
                        title: TroveL10n.t("inspector.intelligence.image_plus_text", fallback: "图文组合"),
                        systemImage: "sparkle.magnifyingglass",
                        style: .subtle,
                        fillWidth: true,
                        compact: true
                    ) {
                        if appState.lightboxItemIdx != nil { appState.closeLightbox() }
                        appState.startImagePlusTextSemanticSearch(itemIdx: itemIdx)
                    }

                    TroveGlassPillButton(
                        title: TroveL10n.t("inspector.intelligence.similar_color", fallback: "相近色调"),
                        systemImage: "paintpalette",
                        style: .subtle,
                        fillWidth: true,
                        compact: true
                    ) {
                        if appState.lightboxItemIdx != nil { appState.closeLightbox() }
                        appState.findColorSimilar(itemIdx: itemIdx)
                    }

                    if isKNNLoadingForItem {
                        HStack(spacing: 5) {
                            ProgressView()
                                .controlSize(.mini)
                            Text(TroveL10n.t("inspector.intelligence.analyzing", fallback: "分析中…"))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity)
                        .troveRecessedWell(cornerRadius: 6.5)
                    } else {
                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.intelligence.recommend", fallback: "推荐分类"),
                            systemImage: "wand.and.stars",
                            style: .subtle,
                            fillWidth: true,
                            compact: true,
                            action: onRunKNN
                        )
                    }
                }

                if !hasOCR {
                    if isRecognizingThisOCR {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                            Text(TroveL10n.t("inspector.intelligence.recognizing_ocr", fallback: "正在识别文字…"))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity)
                        .troveRecessedWell(cornerRadius: 6.5)
                    } else {
                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.intelligence.run_ocr", fallback: "识别此图文字"),
                            systemImage: "text.viewfinder",
                            style: .subtle,
                            isDisabled: vision.singleOCRItemIdx != nil,
                            fillWidth: true,
                            compact: true,
                            action: onRunSingleOCR
                        )
                    }
                }

                if isKNNLoadingForItem {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(TroveL10n.t("inspector.intelligence.knn_loading", fallback: "正在分析相似素材并生成推荐…"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else if knnActive {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(TroveL10n.t("inspector.intelligence.recommend", fallback: "推荐分类"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        FlowLayout(spacing: 6, lineSpacing: 6) {
                            ForEach(knnRecs) { rec in
                                InspectorTokenPill(
                                    title: rec.label,
                                    systemImage: rec.kind == "folder" ? "folder.badge.plus" : "plus.circle",
                                    isDisabled: !appState.isWritable,
                                    onTap: {
                                        if rec.kind == "folder" {
                                            appState.addItems(ids: [iid], toFolder: rec.value)
                                        } else {
                                            appState.appendTags([rec.value], toItemIds: [iid])
                                        }
                                        knnRecs.removeAll { $0.id == rec.id }
                                    }
                                )
                                .help(appState.isWritable
                                    ? TroveL10n.t("inspector.intelligence.apply_rec_tip", fallback: "点击应用推荐分类")
                                    : appState.readOnlyReasonMessage)
                            }
                        }
                    }
                } else if knnEmpty {
                    Text(
                        semanticEngine.indexedCount > 0
                            ? TroveL10n.t("inspector.intelligence.knn_empty_indexed", fallback: "暂无新的标签或文件夹推荐。")
                            : TroveL10n.t("inspector.intelligence.knn_empty_unindexed", fallback: "暂无新推荐，建立语义索引可提升准确度。")
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .sheet(item: $renamingPerson) { person in
            PersonRenameSheet(appState: appState, faceEngine: faceEngine, person: person)
        }
        .sheet(item: $managingFacesPerson) { person in
            PersonFacesDetailSheet(
                appState: appState,
                faceEngine: faceEngine,
                person: person,
                onRequestRename: { p in
                    managingFacesPerson = nil
                    DispatchQueue.main.async {
                        renamingPerson = p
                    }
                },
                onOpenItemInLightbox: { itemId in
                    managingFacesPerson = nil
                    appState.openItemInLightboxFromPeople(itemId: itemId, highlightPersonId: person.id)
                }
            )
        }
    }
}

struct InspectorFaceChip: View {
    let face: FaceOverlayInfo
    var occurrenceCount: Int = 1
    var personFaceCount: Int? = nil
    let onTap: () -> Void
    let onOpenPeople: () -> Void
    var onRename: (() -> Void)? = nil
    var onManageFaces: (() -> Void)? = nil
    let onIgnore: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                PersonAvatarView(path: face.cropPath, size: 22)
                    .overlay(
                        Circle()
                            .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.6)
                    )

                Text(face.personLabel)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if occurrenceCount > 1 {
                    Text("×\(occurrenceCount)")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(TroveGlassTokens.controlSurfaceFill, in: Capsule())
                }
            }
            .padding(.leading, 3)
            .padding(.trailing, occurrenceCount > 1 ? 6 : 9)
            .padding(.vertical, 3)
            .background(
                isHovered ? TroveGlassTokens.recessedWellHoverFill : TroveGlassTokens.recessedWellFill,
                in: Capsule()
            )
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered)
        .contextMenu {
            Button(TroveL10n.f("inspector.face.filter_person", fallback: "按「%@」筛选", face.personLabel), action: onTap)
            Button(TroveL10n.t("inspector.face.view_all_people", fallback: "查看全部人物"), action: onOpenPeople)
            if onRename != nil || onManageFaces != nil {
                Divider()
                if let onRename {
                    Button(TroveL10n.t("people.action.rename_ellipsis", fallback: "重命名…"), action: onRename)
                }
                if let onManageFaces {
                    let totalFaces = personFaceCount ?? occurrenceCount
                    Button(
                        TroveL10n.f("people.action.manage_faces_count", fallback: "管理全部人脸 (%d 张)…", totalFaces),
                        action: onManageFaces
                    )
                }
            }
            Divider()
            Button(
                occurrenceCount > 1
                    ? TroveL10n.f("inspector.face.ignore_multi", fallback: "忽略这 %d 张误检人脸", occurrenceCount)
                    : TroveL10n.t("inspector.face.ignore", fallback: "忽略此误检人脸"),
                role: .destructive,
                action: onIgnore
            )
        }
    }
}
