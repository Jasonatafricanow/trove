import AppKit
import SwiftUI

// MARK: - First-Run Onboarding Controller

/// Persists first-run onboarding completion and allows re-opening the 3-step welcome guide
/// at any time from Settings or the Help menu.
@MainActor
final class FirstRunOnboardingController: ObservableObject {
    static let shared = FirstRunOnboardingController()

    private static let completedDefaultsKey = "trove.v095.hasCompletedFirstRunOnboarding"

    @Published var isPresented: Bool = false
    @Published private(set) var hasCompleted: Bool

    private var didEvaluateAutoPresent: Bool = false

    private init() {
        self.hasCompleted = UserDefaults.standard.bool(forKey: Self.completedDefaultsKey)
    }

    func presentOnFirstLaunchIfNeeded(appState: AppState) {
        #if TROVE_VERIFY
        return
        #else
        guard !didEvaluateAutoPresent else { return }
        didEvaluateAutoPresent = true
        guard !hasCompleted,
              !appState.isSafeModeActive,
              appState.shouldPersistUserPreferences,
              !PrivacyVaultController.shared.isPrivacyShieldActive
        else { return }
        // Slight delay so the main window finishes initial layout before presenting the sheet.
        Task { @MainActor [weak self, weak appState] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard let self, let appState, !self.hasCompleted else { return }
            guard appState.shouldPersistUserPreferences,
                  !appState.isSafeModeActive,
                  !PrivacyVaultController.shared.isPrivacyShieldActive
            else { return }
            self.isPresented = true
        }
        #endif
    }

    func present() {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return }
        isPresented = true
    }

    func markCompletedAndDismiss() {
        hasCompleted = true
        UserDefaults.standard.set(true, forKey: Self.completedDefaultsKey)
        isPresented = false
    }
}

// MARK: - Liquid Glass 3-Step First-Run Onboarding Sheet

/// Three-zone macOS Liquid Glass onboarding sheet introducing:
/// 1. Three library modes (`.trovelib` / In-Place Zero-Pollution / Eagle `.library`)
/// 2. Core keyboard shortcuts & Private Vault / Boss-Key isolation
/// 3. Browser extension, `trove` CLI one-click setup, and MCP 2.5 AI agent integration
struct FirstRunOnboardingSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var cliInstaller = TroveCLIInstaller.shared
    @ObservedObject private var ingest: IngestManager
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewState private var currentStep: OnboardingStep = .libraryModes

    enum OnboardingStep: Int, CaseIterable, Identifiable {
        case libraryModes = 0
        case shortcutsAndPrivacy = 1
        case ecosystemQuickStart = 2

        var id: Int { rawValue }

        var shortTitle: String {
            switch self {
            case .libraryModes:
                return TroveL10n.t("onboarding.step1.tab", fallback: "三模资源库")
            case .shortcutsAndPrivacy:
                return TroveL10n.t("onboarding.step2.tab", fallback: "快捷键与隐私")
            case .ecosystemQuickStart:
                return TroveL10n.t("onboarding.step3.tab", fallback: "扩展、CLI 与 MCP")
            }
        }

        var sfSymbol: String {
            switch self {
            case .libraryModes: return "shippingbox"
            case .shortcutsAndPrivacy: return "lock.shield"
            case .ecosystemQuickStart: return "puzzlepiece.extension"
            }
        }

        var headline: String {
            switch self {
            case .libraryModes:
                return TroveL10n.t("onboarding.step1.headline", fallback: "按你的方式管理每一份灵感资产")
            case .shortcutsAndPrivacy:
                return TroveL10n.t("onboarding.step2.headline", fallback: "全键盘流畅审片，隐私零泄漏隔离")
            case .ecosystemQuickStart:
                return TroveL10n.t("onboarding.step3.headline", fallback: "打通浏览器、终端与 AI Agent 工作流")
            }
        }

        var subtitle: String {
            switch self {
            case .libraryModes:
                return TroveL10n.t(
                    "onboarding.step1.subtitle",
                    fallback: "自由选择单包托管库、原位零污染文件夹或直连既有 Eagle 资源库，所有索引与缓存均保存在库外。"
                )
            case .shortcutsAndPrivacy:
                return TroveL10n.t(
                    "onboarding.step2.subtitle",
                    fallback: "毫秒级快速跳转与触控 ID 私密空间，锁定时全库、搜索、Spotlight 与 MCP 接口均自动隔离。"
                )
            case .ecosystemQuickStart:
                return TroveL10n.t(
                    "onboarding.step3.subtitle",
                    fallback: "无需 Python 或额外守护进程，随时启用浏览器采集扩展、内置 trove 命令行工具与 MCP 2.5 服务。"
                )
            }
        }
    }

    init(appState: AppState, onDismiss: @escaping () -> Void) {
        self.appState = appState
        let activeIngest = WorkspaceWindowManager.shared.sharedHTTPIngestManager ?? appState.ingestManager
        self._ingest = ObservedObject(wrappedValue: activeIngest)
        self.onDismiss = onDismiss
    }

    private var strokeWidth: CGFloat {
        contrast == .increased ? 1.5 : 0.6
    }

    private var surfaceFill: Color {
        reduceTransparency ? Color(nsColor: .windowBackgroundColor) : TroveGlassTokens.canvasBackground
    }

    private var cardFill: Color {
        reduceTransparency ? Color(nsColor: .controlBackgroundColor) : TroveGlassTokens.recessedWellFill
    }

    private var cardBorder: Color {
        contrast == .increased ? Color.primary.opacity(0.45) : TroveGlassTokens.specularBorder
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            Divider()
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 16) {
                    stepTitleBlock
                    stepBodyContent
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footerSection
        }
        .background(surfaceFill)
        .frame(minWidth: 640, idealWidth: 700, maxWidth: 760, minHeight: 490, idealHeight: 550)
        .onAppear {
            cliInstaller.refreshStatus()
        }
        .onExitCommand {
            onDismiss()
        }
    }

    // MARK: - Zone 1: Header & Step Tabs

    private var headerSection: some View {
        HStack(spacing: 12) {
            Image(nsImage: TroveAppIconRenderer.previewImage(for: appState.appIconStyle, pixelSize: 96))
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(TroveL10n.t("onboarding.title", fallback: "欢迎使用 Trove"))
                    .font(.headline)
                    .foregroundStyle(.primary)
                Text(TroveL10n.f("onboarding.step_counter", fallback: "第 %d 步，共 %d 步", currentStep.rawValue + 1, OnboardingStep.allCases.count))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            HStack(spacing: 4) {
                ForEach(OnboardingStep.allCases) { step in
                    stepTabButton(step)
                }
            }
            .padding(4)
            .background(
                reduceTransparency ? Color(nsColor: .controlBackgroundColor) : TroveGlassTokens.recessedWellFill,
                in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius + 2, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius + 2, style: .continuous)
                    .strokeBorder(cardBorder, lineWidth: strokeWidth)
                    .allowsHitTesting(false)
            )
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func stepTabButton(_ step: OnboardingStep) -> some View {
        let isSelected = (currentStep == step)
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
        return Button {
            selectStep(step)
        } label: {
            Label(step.shortTitle, systemImage: step.sfSymbol)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    isSelected
                        ? (reduceTransparency ? Color(nsColor: .selectedControlColor).opacity(0.22) : TroveGlassTokens.segmentedActiveFill)
                        : Color.clear,
                    in: shape
                )
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func selectStep(_ next: OnboardingStep) {
        guard currentStep != next else { return }
        if let anim = TroveMotion.resolve(TroveMotion.selection, enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion) {
            withAnimation(anim) {
                currentStep = next
            }
        } else {
            currentStep = next
        }
    }

    // MARK: - Zone 2: Scrollable Step Content

    private var stepTitleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(currentStep.headline)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
            Text(currentStep.subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var stepBodyContent: some View {
        switch currentStep {
        case .libraryModes:
            step1LibraryModesContent
        case .shortcutsAndPrivacy:
            step2ShortcutsAndPrivacyContent
        case .ecosystemQuickStart:
            step3EcosystemQuickStartContent
        }
    }

    // Step 1: Three Library Modes & In-Place Zero-Pollution Promise
    private var step1LibraryModesContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                onboardingModeCard(
                    symbol: "shippingbox.fill",
                    tint: .accentColor,
                    title: TroveL10n.t("onboarding.mode.managed.title", fallback: "原生托管库 (.trovelib)"),
                    badge: TroveL10n.t("onboarding.mode.managed.badge", fallback: "推荐"),
                    points: [
                        TroveL10n.t("onboarding.mode.managed.p1", fallback: "单包便携，支持 APFS 零拷贝版本留痕"),
                        TroveL10n.t("onboarding.mode.managed.p2", fallback: "外部编辑自动保存历史快照"),
                        TroveL10n.t("onboarding.mode.managed.p3", fallback: "支持 iCloud Drive 与 Sync-Safe 同步"),
                    ]
                )

                onboardingModeCard(
                    symbol: "folder.badge.gearshape",
                    tint: .teal,
                    title: TroveL10n.t("onboarding.mode.inplace.title", fallback: "原位文件夹 (In-Place)"),
                    badge: TroveL10n.t("onboarding.mode.inplace.badge", fallback: "零污染"),
                    points: [
                        TroveL10n.t("onboarding.mode.inplace.p1", fallback: "100% 不写入私有隐藏文件，不改目录结构"),
                        TroveL10n.t("onboarding.mode.inplace.p2", fallback: "重命名默认仅改显示别名，不动原文件名"),
                        TroveL10n.t("onboarding.mode.inplace.p3", fallback: "删除默认仅索引隐藏，移废纸篓需二次确认"),
                    ]
                )

                onboardingModeCard(
                    symbol: "arrow.triangle.2.circlepath.circle.fill",
                    tint: .orange,
                    title: TroveL10n.t("onboarding.mode.eagle.title", fallback: "兼容 Eagle (.library)"),
                    badge: TroveL10n.t("onboarding.mode.eagle.badge", fallback: "免转换"),
                    points: [
                        TroveL10n.t("onboarding.mode.eagle.p1", fallback: "直接打开既有 .library，自动避让 Eagle 并发写锁"),
                        TroveL10n.t("onboarding.mode.eagle.p2", fallback: "随时可一键无损迁移为原生 .trovelib"),
                        TroveL10n.t("onboarding.mode.eagle.p3", fallback: "保持原库零私有文件污染"),
                    ]
                )
            }

            onboardingCalloutBanner(
                icon: "checkmark.shield.fill",
                tint: .teal,
                title: TroveL10n.t("onboarding.zero_pollution.title", fallback: "原位零污染与库外派生承诺"),
                message: TroveL10n.t(
                    "onboarding.zero_pollution.body",
                    fallback: "缩略图缓存、语义/人脸索引、AI 模型、日志与锁文件全部保存在库外应用支持目录（Application Support/Trove），永远不会污染你的原始素材文件夹。"
                )
            )

            if appState.libHandle == nil {
                HStack(spacing: 10) {
                    Button {
                        onDismiss()
                        appState.openSetupWizard(.create)
                    } label: {
                        Label(
                            TroveL10n.t("onboarding.action.create_lib", fallback: "新建 .trovelib 资源库…"),
                            systemImage: "plus.circle"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        onDismiss()
                        appState.openSetupWizard(.mountInPlace)
                    } label: {
                        Label(
                            TroveL10n.t("onboarding.action.mount_inplace", fallback: "挂载现有本地文件夹…"),
                            systemImage: "folder.badge.plus"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()
                }
            }
        }
    }

    private func onboardingModeCard(
        symbol: String,
        tint: Color,
        title: String,
        badge: String,
        points: [String]
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.cardRadius, style: .continuous)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Spacer(minLength: 4)
                Text(badge)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(tint.opacity(0.14), in: Capsule())
            }

            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(points, id: \.self) { point in
                    Label {
                        Text(point)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "checkmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(tint)
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 196, alignment: .topLeading)
        .background(cardFill, in: shape)
        .overlay(
            shape
                .strokeBorder(cardBorder, lineWidth: strokeWidth)
                .allowsHitTesting(false)
        )
    }

    // Step 2: Core Shortcuts & Private Vault
    private var step2ShortcutsAndPrivacyContent: some View {
        let shortcuts: [(keys: String, title: String, detail: String)] = [
            ("⌘K", TroveL10n.t("onboarding.key.quick_jump", fallback: "快速跳转与命令面板"), TroveL10n.t("onboarding.key.quick_jump_desc", fallback: "直达文件夹、标签、智能规则与操作命令")),
            ("⌘1 – ⌘4", TroveL10n.t("onboarding.key.layouts", fallback: "切换画布布局"), TroveL10n.t("onboarding.key.layouts_desc", fallback: "瀑布流、网格、等高对齐与列表")),
            ("Space / ⌥Space", TroveL10n.t("onboarding.key.preview", fallback: "内置灯箱 / 快速查看"), TroveL10n.t("onboarding.key.preview_desc", fallback: "即时展开全屏灯箱或系统 Quick Look")),
            ("⌥⌘I / ⌘J", TroveL10n.t("onboarding.key.inspector", fallback: "检查器 / 显示选项"), TroveL10n.t("onboarding.key.inspector_desc", fallback: "查看元数据、版本链、C2PA 与卡片样式")),
            ("⌘⇧H", TroveL10n.t("onboarding.key.boss_key", fallback: "一键隐身遮罩（老板键）"), TroveL10n.t("onboarding.key.boss_key_desc", fallback: "瞬间模糊全部窗口并静音音视频")),
            ("⌘⇧L", TroveL10n.t("onboarding.key.vault_lock", fallback: "锁定私密空间"), TroveL10n.t("onboarding.key.vault_lock_desc", fallback: "立即重锁，需触控 ID 或系统密码解锁")),
        ]

        return VStack(alignment: .leading, spacing: 14) {
            LazyVGrid(
                columns: [
                    GridItem(.flexible(minimum: 220), spacing: 12),
                    GridItem(.flexible(minimum: 220), spacing: 12),
                ],
                spacing: 10
            ) {
                ForEach(shortcuts, id: \.keys) { item in
                    let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.cardRadius, style: .continuous)
                    HStack(alignment: .top, spacing: 10) {
                        Text(item.keys)
                            .font(.caption.monospaced().weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                reduceTransparency ? Color(nsColor: .windowBackgroundColor) : TroveGlassTokens.controlSurfaceFill,
                                in: RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
                                    .strokeBorder(cardBorder, lineWidth: strokeWidth)
                                    .allowsHitTesting(false)
                            )
                            .fixedSize()

                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(item.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(cardFill, in: shape)
                    .overlay(
                        shape
                            .strokeBorder(cardBorder, lineWidth: strokeWidth)
                            .allowsHitTesting(false)
                    )
                }
            }

            onboardingCalloutBanner(
                icon: "touchid",
                tint: .purple,
                title: TroveL10n.t("onboarding.vault.title", fallback: "私密空间 · 全链路 0 字节隔离"),
                message: TroveL10n.t(
                    "onboarding.vault.body",
                    fallback: "在侧边栏右键任意文件夹即可设为私密空间。私密文件夹及其全部子目录永不进入 macOS Spotlight 索引、AI 扫描或 MCP Agent 查询，息屏与切换用户也会自动重锁。"
                )
            )
        }
    }

    // Step 3: Browser Extension, CLI & MCP Quick Entry
    private var step3EcosystemQuickStartContent: some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.cardRadius, style: .continuous)
        let hasExtDir = IngestManager.hasBundledOrLocalExtension()

        return VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                // Row 1: Browser Extension
                onboardingActionRow(
                    symbol: "puzzlepiece.extension.fill",
                    tint: .teal,
                    title: TroveL10n.t("onboarding.eco.ext.title", fallback: "浏览器采集扩展（Chrome / Arc / Edge）"),
                    subtitle: ingest.serverState.isRunning
                        ? TroveL10n.f("onboarding.eco.ext.running", fallback: "本机回环采集服务运行中（127.0.0.1:%d），支持网页原图、长截图与视频截帧", Int(ingest.activePort))
                        : TroveL10n.t("onboarding.eco.ext.ready", fallback: "零 Python 内嵌 127.0.0.1 回环服务，可在「采集与监控」设置页一键配对扩展")
                ) {
                    HStack(spacing: 6) {
                        if hasExtDir {
                            Button(TroveL10n.t("onboarding.eco.ext.reveal", fallback: "打开扩展目录")) {
                                ingest.revealExtensionDirectory()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Button(TroveL10n.t("onboarding.eco.ext.settings", fallback: "采集设置…")) {
                            onDismiss()
                            appState.openSettings(tab: .ingest)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                Divider().padding(.horizontal, 12)

                // Row 2: Single-Bundle `trove` CLI
                onboardingActionRow(
                    symbol: "terminal.fill",
                    tint: .accentColor,
                    title: TroveL10n.t("onboarding.eco.cli.title", fallback: "单包内置 trove 命令行工具"),
                    subtitle: cliInstaller.status.isInstalledForTrove
                        ? TroveL10n.f("onboarding.eco.cli.installed", fallback: "已安装至 %@，可在终端直接运行 trove search / stats / export", cliInstaller.selectedLocation.displayLabel)
                        : TroveL10n.t("onboarding.eco.cli.not_installed", fallback: "一键软链内置 trove CLI 至 ~/.local/bin 或 /usr/local/bin，无需单独安装")
                ) {
                    HStack(spacing: 6) {
                        if cliInstaller.isBundledCLIAvailable && !cliInstaller.status.isInstalledForTrove {
                            Button(TroveL10n.t("onboarding.eco.cli.install_btn", fallback: "一键安装 CLI")) {
                                _ = cliInstaller.install(appState: appState)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        } else {
                            Button(
                                cliInstaller.copiedCommandFeedback
                                    ? TroveL10n.t("cli.action.copied", fallback: "已复制命令")
                                    : TroveL10n.t("cli.action.copy_cmd", fallback: "复制安装命令")
                            ) {
                                cliInstaller.copyInstallCommand(appState: appState)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }

                Divider().padding(.horizontal, 12)

                // Row 3: MCP 2.5 AI Agent Integration
                onboardingActionRow(
                    symbol: "cpu",
                    tint: .orange,
                    title: TroveL10n.t("onboarding.eco.mcp.title", fallback: "MCP 2.5 · AI Agent 原生接入"),
                    subtitle: TroveL10n.t(
                        "onboarding.eco.mcp.sub",
                        fallback: "支持分级工具集（core / curate / full）与受控目录白名单，一键写入 Claude、Cursor、VS Code、Windsurf 与 Codex 配置"
                    )
                ) {
                    Button(TroveL10n.t("onboarding.eco.mcp.open_btn", fallback: "配置 MCP…")) {
                        onDismiss()
                        appState.openSettings(tab: .mcp)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .background(cardFill, in: shape)
            .overlay(
                shape
                    .strokeBorder(cardBorder, lineWidth: strokeWidth)
                    .allowsHitTesting(false)
            )

            onboardingCalloutBanner(
                icon: "magnifyingglass.circle.fill",
                tint: .blue,
                title: TroveL10n.t("onboarding.eco.system.title", fallback: "macOS 系统深度集成"),
                message: TroveL10n.t(
                    "onboarding.eco.system.body",
                    fallback: "支持在系统 Spotlight 直接搜图定位、在 Finder / 任意应用通过右键「服务 → 采集到 Trove」入库，以及通过 trove:// 链接串联自动化流程。随时可在「设置 → 通用」重新打开此引导。"
                )
            )
        }
    }

    private func onboardingActionRow<Trailing: View>(
        symbol: String,
        tint: Color,
        title: String,
        subtitle: String,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            trailing()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func onboardingCalloutBanner(
        icon: String,
        tint: Color,
        title: String,
        message: String
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.cardRadius, style: .continuous)
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.callout)
                .foregroundStyle(tint)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(tint.opacity(reduceTransparency ? 0.14 : 0.08), in: shape)
        .overlay(
            shape
                .strokeBorder(tint.opacity(contrast == .increased ? 0.55 : 0.22), lineWidth: strokeWidth)
                .allowsHitTesting(false)
        )
    }

    // MARK: - Zone 3: Sticky Footer (Standard macOS Sheet Order + Esc / Return Contracts)

    private var footerSection: some View {
        HStack(spacing: 10) {
            Button(TroveL10n.t("onboarding.action.skip", fallback: "跳过引导"), role: .cancel) {
                onDismiss()
            }
            .keyboardShortcut(.cancelAction)

            Spacer()

            if currentStep.rawValue > 0 {
                Button(TroveL10n.t("onboarding.action.previous", fallback: "上一步")) {
                    if let prev = OnboardingStep(rawValue: currentStep.rawValue - 1) {
                        selectStep(prev)
                    }
                }
            }

            if let next = OnboardingStep(rawValue: currentStep.rawValue + 1) {
                Button(TroveL10n.t("onboarding.action.next", fallback: "继续")) {
                    selectStep(next)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            } else {
                Button(TroveL10n.t("onboarding.action.finish", fallback: "开始使用 Trove")) {
                    onDismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
}
