import AppKit
import SwiftUI

// MARK: - Settings Pane: Capture & Watch Folders (`SettingsTab.ingest`)

struct IngestSettingsTab: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var ingest: IngestManager

    @ViewState private var portDraft: String = "8770"
    @ViewState private var defaultTagsDraft: String = ""
    @ViewState private var defaultTagsCommitTask: Task<Void, Never>? = nil
    @ViewState private var showPairingPopover: Bool = false
    @ViewState private var revealToken: Bool = false
    @ViewState private var copiedTokenFeedback: Bool = false
    @ViewState private var localPortWarning: String? = nil

    init(appState: AppState) {
        self.appState = appState
        let activeIngest = WorkspaceWindowManager.shared.sharedHTTPIngestManager ?? appState.ingestManager
        self._ingest = ObservedObject(wrappedValue: activeIngest)
    }

    var body: some View {
        TroveSettingsPaneShell(tab: .ingest, headerTrailing: {
            serverStatusBadge
        }) {
            browserExtensionSection
            watchFolderSection
            systemServicesAndAutomationSection
        }
        .onAppear {
            portDraft = "\(ingest.preferredPort)"
            defaultTagsDraft = ingest.defaultTags.joined(separator: ", ")
            localPortWarning = nil
        }
        .troveOnChange(of: ingest.preferredPort) { _, newPort in
            let s = "\(newPort)"
            if portDraft != s {
                portDraft = s
            }
        }
        .troveOnChange(of: ingest.defaultTags) { _, newTags in
            let joined = newTags.joined(separator: ", ")
            if TroveFormat.parseTags(defaultTagsDraft) != newTags {
                defaultTagsDraft = joined
            }
        }
        .onDisappear {
            defaultTagsCommitTask?.cancel()
            defaultTagsCommitTask = nil
            let parsed = TroveFormat.parseTags(defaultTagsDraft)
            if parsed != ingest.defaultTags {
                ingest.setDefaultTags(parsed)
            }
        }
    }

    // MARK: - Section 1: Browser Extension Local Ingest Server

    private var serverStatusBadge: some View {
        Group {
            switch ingest.serverState {
            case .running(let port, let isFallback):
                if isFallback {
                    AIStatusBadge(
                        TroveL10n.f("ingest.badge.fallback", fallback: "端口冲突已回落 · 127.0.0.1:%d", Int(port)),
                        style: .warning
                    )
                } else {
                    AIStatusBadge(
                        TroveL10n.f("ingest.badge.running", fallback: "运行中 · 127.0.0.1:%d", Int(port)),
                        style: .active
                    )
                }
            case .stopped:
                AIStatusBadge(TroveL10n.t("ingest.badge.stopped", fallback: "已停用"), style: .neutral)
            case .failed:
                AIStatusBadge(TroveL10n.t("ingest.badge.failed", fallback: "启动异常"), style: .warning)
            }
        }
    }

    private var browserExtensionSection: some View {
        let portSubtitle: String = {
            if ingest.isFallbackPort, let active = ingest.serverState.activePort {
                return TroveL10n.f(
                    "ingest.port.fallback",
                    fallback: "首选端口 %d 被占用，已自动回落至 %d",
                    Int(ingest.preferredPort),
                    Int(active)
                )
            }
            if let warn = localPortWarning {
                return warn
            }
            return TroveL10n.t("ingest.port.sub", fallback: "默认 8770，冲突时自动顺延尝试相邻端口")
        }()
        let portSubtitleColor: Color = (ingest.isFallbackPort || localPortWarning != nil) ? .orange : .secondary

        return TroveSettingsSection(
            TroveL10n.t("ingest.ext.sec", fallback: "浏览器扩展采集服务"),
            footer: TroveL10n.t(
                "ingest.ext.footer",
                fallback: "仅绑定 127.0.0.1 本机回环接口，强制 Host / Origin 白名单与零 CORS 防护。"
            )
        ) {
            if case .failed(let err) = ingest.serverState, !err.isEmpty {
                TroveSettingsInlineNotice(
                    icon: "exclamationmark.triangle.fill",
                    tint: .orange,
                    message: err
                )
                .padding(.horizontal, 14)
                .padding(.top, 12)
            }

            SettingsToggleRow(
                title: TroveL10n.t("ingest.ext.enable_title", fallback: "启用本地采集服务"),
                subtitle: TroveL10n.t(
                    "ingest.ext.enable_sub",
                    fallback: "零 Python 内嵌服务，供 Chrome / Arc / Edge 扩展直连入库，同时为 MCP 提供语义检索桥接"
                ),
                isOn: Binding(
                    get: { ingest.httpEnabled },
                    set: { ingest.setHTTPEnabled($0) }
                )
            )

            TroveSettingsRowDivider()

            TroveSettingsRow(
                TroveL10n.t("ingest.port.title", fallback: "首选监听端口"),
                subtitle: portSubtitle,
                subtitleColor: portSubtitleColor
            ) {
                let portDraftMatches = portDraft.trimmingCharacters(in: .whitespacesAndNewlines) == "\(ingest.preferredPort)"
                let canRetryServer = ingest.httpEnabled && !ingest.serverState.isRunning
                HStack(spacing: 6) {
                    Text("127.0.0.1 :")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    TroveGlassTextField(
                        placeholder: "8770",
                        text: $portDraft,
                        font: .caption.monospacedDigit(),
                        paddingH: 8,
                        paddingV: 4.5,
                        onSubmit: { commitPortDraft() }
                    )
                    .frame(width: 72)
                    TroveGlassPillButton(
                        title: (portDraftMatches && canRetryServer)
                            ? TroveL10n.t("ingest.retry", fallback: "重试")
                            : TroveL10n.t("common.apply", fallback: "应用"),
                        style: .subtle,
                        isDisabled: portDraftMatches && !canRetryServer,
                        compact: true
                    ) {
                        commitPortDraft()
                    }
                }
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(
                TroveL10n.t("ingest.folder.title", fallback: "默认归档文件夹"),
                subtitle: TroveL10n.t("ingest.folder.sub", fallback: "扩展未指定目标文件夹时自动归入该目录")
            ) {
                SearchableFolderPicker(
                    folders: appState.writableFolders,
                    checkedFolderIds: ingest.defaultFolderId.map { [$0] },
                    noneOptionTitle: TroveL10n.t("ingest.folder.root_none", fallback: "库根目录（未分类）"),
                    isNoneSelected: ingest.defaultFolderId == nil,
                    onSelectNone: { ingest.setDefaultFolderId(nil) },
                    arrowEdge: .bottom,
                    isDisabled: appState.libHandle == nil
                ) { folder in
                    ingest.setDefaultFolderId(folder.id)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: ingest.defaultFolderId == nil ? "tray" : "folder.fill")
                            .font(.caption)
                            .foregroundStyle(ingest.defaultFolderId == nil ? Color.secondary : Color.accentColor)
                        Text(folderTitle(for: ingest.defaultFolderId))
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
                .troveNoFocusRing()
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(
                TroveL10n.t("ingest.tags.title", fallback: "默认采集标签"),
                subtitle: TroveL10n.t("ingest.tags.sub", fallback: "逗号分隔，每次扩展采集自动追加")
            ) {
                TroveGlassTextField(
                    placeholder: TroveL10n.t("ingest.tags.ph", fallback: "如：灵感, 网页采集"),
                    text: $defaultTagsDraft,
                    font: .caption,
                    showsClearButton: true,
                    paddingH: 9,
                    paddingV: 5,
                    onSubmit: { commitDefaultTags() }
                )
                .frame(width: 210)
                .troveOnChange(of: defaultTagsDraft) { _, newVal in
                    defaultTagsCommitTask?.cancel()
                    let parsed = TroveFormat.parseTags(newVal)
                    guard parsed != ingest.defaultTags else { return }
                    defaultTagsCommitTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        guard !Task.isCancelled else { return }
                        if parsed != ingest.defaultTags {
                            ingest.setDefaultTags(parsed)
                        }
                    }
                }
            }

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("ingest.token.title", fallback: "要求本地配对码（X-Trove-Token）"),
                subtitle: TroveL10n.t(
                    "ingest.token.sub",
                    fallback: "默认关闭以便零配置即用；开启后需在浏览器扩展弹窗填入配对码"
                ),
                isOn: Binding(
                    get: { ingest.tokenRequired },
                    set: { ingest.setTokenRequired($0) }
                )
            )

            if ingest.tokenRequired {
                HStack(spacing: 8) {
                    Image(systemName: "key.fill")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                    Text(displayedToken)
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: 6)
                    TroveGlassIconButton(
                        systemImage: revealToken ? "eye.slash" : "eye",
                        size: 22,
                        iconSize: 11
                    ) {
                        revealToken.toggle()
                    }
                    .help(
                        revealToken
                            ? TroveL10n.t("ingest.token.hide_help", fallback: "隐藏配对码")
                            : TroveL10n.t("ingest.token.show_help", fallback: "显示配对码")
                    )

                    TroveGlassPillButton(
                        title: copiedTokenFeedback
                            ? TroveL10n.t("ingest.copied", fallback: "已复制")
                            : TroveL10n.t("common.copy", fallback: "复制"),
                        style: .subtle,
                        compact: true
                    ) {
                        ingest.copyAuthTokenToPasteboard()
                        copiedTokenFeedback = true
                        Task {
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            copiedTokenFeedback = false
                        }
                    }

                    TroveGlassPillButton(
                        title: TroveL10n.t("action.reset", fallback: "重置"),
                        style: .subtle,
                        compact: true
                    ) {
                        ingest.regenerateAuthToken()
                    }
                    .help(TroveL10n.t("ingest.token.reset_help", fallback: "生成新的 32 字节随机配对码"))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .troveRecessedWell(cornerRadius: 8)
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(
                TroveL10n.t("ingest.ui.s2.rules.title", fallback: "原图放大规则 (collect-rules.json)"),
                subtitle: TroveL10n.t("ingest.ui.s2.rules.subtitle", fallback: "内置已支持 Pinterest / 小红书，自定义站点正则保存后热重载生效")
            ) {
                HStack(spacing: 6) {
                    TroveGlassPillButton(
                        title: TroveL10n.t("ingest.ui.s2.rules.edit_btn", fallback: "编辑规则…"),
                        systemImage: "doc.text",
                        style: .subtle,
                        compact: true
                    ) {
                        openOrCreateCollectRulesFile()
                    }
                    .help(TroveL10n.f("ingest.ui.s2.rules.edit_help", fallback: "创建（如不存在）并打开 %@", TroveSettingsHelpers.abbreviatedPath(TrovePaths.collectRulesFile().path)))
                }
            }

            TroveSettingsRowDivider()

            HStack(spacing: 8) {
                TroveGlassPillButton(
                    title: ingest.isTestingConnection
                        ? TroveL10n.t("ingest.testing", fallback: "测试中…")
                        : TroveL10n.t("ingest.test_conn", fallback: "测试连接"),
                    systemImage: "antenna.radiowaves.left.and.right",
                    style: .subtle,
                    isDisabled: ingest.isTestingConnection || !ingest.serverState.isRunning,
                    compact: true
                ) {
                    Task {
                        _ = await ingest.testConnection()
                    }
                }

                TroveGlassPillButton(
                    title: TroveL10n.t("ingest.pair.btn", fallback: "配对说明…"),
                    style: .subtle,
                    compact: true
                ) {
                    showPairingPopover.toggle()
                }
                .popover(isPresented: $showPairingPopover, arrowEdge: .bottom) {
                    pairingGuidePopover
                }

                Spacer(minLength: 6)

                if let health = ingest.lastHealthResult {
                    if health.ok {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                            let libSuffix = health.libraryName.flatMap { $0.isEmpty ? nil : " · \($0)" } ?? ""
                            Text(TroveL10n.f("ingest.health.ok", fallback: "已连通 · %.1f ms", health.latencyMs) + libSuffix)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    } else {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Text(health.errorMessage ?? TroveL10n.t("ingest.health.failed", fallback: "连接失败"))
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private var displayedToken: String {
        let tok = ingest.authToken
        guard !tok.isEmpty else { return TroveL10n.t("ingest.token.empty", fallback: "（尚未生成）") }
        if revealToken || tok.count <= 10 {
            return tok
        }
        return "\(tok.prefix(4))••••••••\(tok.suffix(4))"
    }

    private var pairingGuidePopover: some View {
        let displayPort = ingest.serverState.activePort ?? ingest.preferredPort
        let hasExtDir = IngestManager.hasBundledOrLocalExtension()

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "puzzlepiece.extension.fill")
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.t("ingest.pair.title", fallback: "浏览器扩展配对说明"))
                    .font(.headline)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(TroveL10n.t(
                    "ingest.pair.step1",
                    fallback: "1. 打开 chrome://extensions（或 Arc / Edge 扩展页）并启用右上角「开发者模式」。"
                ))
                Text(TroveL10n.t(
                    "ingest.pair.step2",
                    fallback: "2. 点击下方按钮打开内置扩展目录，在浏览器中点击「加载已解压的扩展程序」并选择该 extension 文件夹。"
                ))
                Text(TroveL10n.f(
                    "ingest.pair.step3",
                    fallback: "3. 扩展将自动发现本机 127.0.0.1:%d 上的 Trove Native 服务；若已开启配对码，在扩展弹窗粘贴 Token 即可。",
                    Int(displayPort)
                ))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            TroveGlassDivider()

            HStack(spacing: 8) {
                TroveGlassPillButton(
                    title: TroveL10n.t("ingest.pair.reveal_ext", fallback: "打开浏览器扩展目录"),
                    systemImage: "folder",
                    style: .accent,
                    isDisabled: !hasExtDir,
                    compact: true
                ) {
                    ingest.revealExtensionDirectory()
                }

                if ingest.tokenRequired {
                    TroveGlassPillButton(
                        title: TroveL10n.t("ingest.pair.copy_token", fallback: "复制配对码"),
                        style: .subtle,
                        compact: true
                    ) {
                        ingest.copyAuthTokenToPasteboard()
                    }
                }
                Spacer()
            }

            if !hasExtDir {
                Text(TroveL10n.t(
                    "ingest.pair.no_ext",
                    fallback: "当前安装包未包含内置浏览器扩展，请重新安装或更新官方 Trove 安装包。"
                ))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    // MARK: - Section 2: Watch Folders

    private var watchFolderSection: some View {
        TroveSettingsSection(
            TroveL10n.t("ingest.watch.sec", fallback: "监控文件夹"),
            footer: TroveL10n.t(
                "ingest.watch.footer",
                fallback: "目录监控仅在新文件写入静默后触发入库；如需将资产开放给外部 AI 客户端，请前往侧边栏「MCP 服务」。"
            ),
            headerTrailing: {
                HStack(spacing: 6) {
                    if ingest.watchEnabled && !ingest.watchRules.isEmpty {
                        TroveGlassPillButton(
                            title: TroveL10n.t("ingest.watch.scan_all", fallback: "全部扫描"),
                            systemImage: "arrow.clockwise",
                            style: .subtle,
                            isDisabled: ingest.isScanningWatch || appState.libHandle == nil || !appState.isWritable,
                            compact: true
                        ) {
                            _ = ingest.scanWatchFoldersNow()
                        }
                        .help(
                            appState.isWritable
                                ? TroveL10n.t("ingest.watch.scan_all_help", fallback: "立即扫描全部已启用的监控文件夹")
                                : appState.readOnlyReasonMessage
                        )
                    }

                    TroveGlassPillButton(
                        title: TroveL10n.t("ingest.watch.add", fallback: "添加监控文件夹…"),
                        systemImage: "plus",
                        style: .subtle,
                        isDisabled: appState.libHandle == nil,
                        compact: true
                    ) {
                        ingest.promptAddWatchFolderPanel()
                    }
                }
            }
        ) {
            if let err = ingest.lastErrorMessage, !err.isEmpty {
                TroveSettingsInlineNotice(
                    icon: "exclamationmark.triangle.fill",
                    tint: .orange,
                    message: err
                )
                .padding(.horizontal, 14)
                .padding(.top, 12)
            }

            SettingsToggleRow(
                title: TroveL10n.t("ingest.watch.enable_title", fallback: "启用本地目录监控"),
                subtitle: TroveL10n.t(
                    "ingest.watch.enable_sub",
                    fallback: "自动导入新落盘素材（跳过 .crdownload / .part 临时文件，不回溯历史旧文件）"
                ),
                isOn: Binding(
                    get: { ingest.watchEnabled },
                    set: { ingest.setWatchEnabled($0) }
                ),
                disabled: appState.libHandle == nil
            )

            if !ingest.watchEnabled && !ingest.watchRules.isEmpty {
                TroveSettingsInlineNotice(
                    icon: "pause.circle.fill",
                    tint: .orange,
                    message: TroveL10n.f(
                        "ingest.watch.disabled_notice",
                        fallback: "目录监控总开关当前已关闭，以下 %d 条规则暂不生效。打开上方开关即可恢复自动监控。",
                        ingest.watchRules.count
                    )
                )
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }

            TroveSettingsRowDivider()

            if ingest.watchRules.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "folder.badge.gearshape")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                    Text(TroveL10n.t(
                        "ingest.watch.empty",
                        fallback: "尚未添加监控文件夹。点击右上角「添加监控文件夹…」选择下载或导出目录。"
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            } else {
                ForEach(Array(ingest.watchRules.enumerated()), id: \.element.id) { idx, rule in
                    if idx > 0 {
                        TroveSettingsRowDivider()
                    }
                    WatchFolderRuleRow(
                        rule: rule,
                        appState: appState,
                        ingest: ingest
                    )
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
        }
    }

    // MARK: - Section 3: macOS System Services & `trove://` Automation Routes

    private var systemServicesAndAutomationSection: some View {
        let routeTemplates: [(title: String, uri: String)] = [
            (TroveL10n.t("ingest.auto.route_search", fallback: "检索素材"), "trove://search?q="),
            (TroveL10n.t("ingest.auto.route_collect", fallback: "采集链接"), "trove://collect?url="),
            (TroveL10n.t("ingest.auto.route_clip", fallback: "剪藏文本 / Prompt"), "trove://clip?text="),
            (TroveL10n.t("ingest.auto.route_capture", fallback: "截屏入库"), "trove://capture?mode=selection"),
        ]

        return TroveSettingsSection(
            TroveL10n.t("ingest.auto.section", fallback: "macOS 系统服务与 trove:// 自动化"),
            footer: TroveL10n.t(
                "ingest.auto.footer",
                fallback: "所有系统服务与 URL 自动化路由均受老板键隐私遮罩（⌘⇧H）、私密空间锁与只读资源库守卫保护。"
            )
        ) {
            TroveSettingsRow(
                TroveL10n.t("ingest.auto.services_title", fallback: "系统右键「服务 → 采集到 Trove」"),
                subtitle: TroveL10n.t(
                    "ingest.auto.services_sub",
                    fallback: "已在 Finder、Safari 与任意文本应用中注册系统服务，可直接采集文件列表、网页链接与选定文本 / Prompt"
                )
            ) {
                AIStatusBadge(TroveL10n.t("ingest.auto.services_ready", fallback: "已注册"), style: .active)
            }

            TroveSettingsRowDivider()

            VStack(alignment: .leading, spacing: 8) {
                Text(TroveL10n.t("ingest.auto.routes_title", fallback: "常用自动化 URL 路由（适用于 Raycast / 快捷指令 / 脚本）"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                VStack(spacing: 6) {
                    ForEach(routeTemplates, id: \.uri) { item in
                        HStack(spacing: 8) {
                            Text(item.title)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .frame(width: 112, alignment: .leading)
                            Text(item.uri)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            Spacer(minLength: 6)
                            TroveGlassPillButton(
                                title: TroveL10n.t("common.copy", fallback: "复制"),
                                style: .subtle,
                                compact: true
                            ) {
                                TrovePasteboard.copy(item.uri)
                                appState.showToast(
                                    TroveL10n.f("ingest.auto.copied_uri", fallback: "已复制 %@", item.uri)
                                )
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .troveRecessedWell(cornerRadius: 8)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    // MARK: - Helpers

    private func folderTitle(for folderId: String?) -> String {
        guard let fid = folderId, !fid.isEmpty else {
            return TroveL10n.t("ingest.folder.uncat", fallback: "未分类")
        }
        return appState.flatFolders.first(where: { $0.id == fid })?.name
            ?? TroveL10n.t("ingest.folder.selected", fallback: "已选文件夹")
    }

    private func commitPortDraft() {
        let trimmed = portDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let num = Int(trimmed), (1024...65535).contains(num) else {
            localPortWarning = TroveL10n.t("ingest.port.invalid", fallback: "请输入 1024–65535 之间的有效端口号")
            return
        }
        localPortWarning = nil
        ingest.setPreferredPort(UInt16(num))
    }

    private func commitDefaultTags() {
        defaultTagsCommitTask?.cancel()
        defaultTagsCommitTask = nil
        ingest.setDefaultTags(TroveFormat.parseTags(defaultTagsDraft))
    }

    private func openOrCreateCollectRulesFile() {
        let rulesURL = TrovePaths.collectRulesFile()
        let fm = FileManager.default
        if !fm.fileExists(atPath: rulesURL.path) {
            let rulesNote = TroveL10n.t(
                "ingest.ui.s2.rules.template_note",
                fallback: "Trove 原图放大规则（内置已支持 Pinterest / 小红书，保存后热重载生效）。在 rules 数组中添加自定义站点规则：match 为 URL 正则，sub 为 [查找正则, 替换模板]，strip 可选截断分隔符，referer 可选请求头。"
            )
            let template = """
            {
              "_note": "\(rulesNote)",
              "_example": {
                "name": "my-site",
                "match": "^https?://cdn\\\\.example\\\\.com/",
                "sub": ["_thumb\\\\.(jpg|png|webp)$", ".$1"],
                "strip": "?",
                "referer": "https://example.com/"
              },
              "rules": []
            }
            """
            do {
                try fm.createDirectory(
                    at: rulesURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try Data((template + "\n").utf8).write(to: rulesURL, options: .atomic)
            } catch {
                appState.showToast(
                    TroveL10n.f("ingest.ui.s2.rules.create_failed", fallback: "创建 collect-rules.json 失败：%@", error.localizedDescription),
                    severity: .warning
                )
                return
            }
        }
        if !NSWorkspace.shared.open(rulesURL) {
            NSWorkspace.shared.activateFileViewerSelecting([rulesURL])
        }
    }
}

// MARK: - Compact Two-Tier Watch Folder Rule Row

private struct WatchFolderRuleRow: View {
    let rule: WatchFolderRule
    @ObservedObject var appState: AppState
    @ObservedObject var ingest: IngestManager

    @ViewState private var tagsDraft: String = ""
    @ViewState private var tagCommitTask: Task<Void, Never>? = nil
    @ViewState private var showDeleteConfirm: Bool = false
    @ViewState private var showMoveModeConfirm: Bool = false

    private var targetFolderName: String {
        guard let fid = rule.folderId, !fid.isEmpty else {
            return TroveL10n.t("ingest.folder.uncat", fallback: "未分类")
        }
        return appState.flatFolders.first(where: { $0.id == fid })?.name
            ?? TroveL10n.t("ingest.folder.selected", fallback: "已选文件夹")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Tier 1: Enable switch + directory + Scan Now + Delete
            HStack(spacing: 8) {
                Toggle(
                    "",
                    isOn: Binding(
                        get: { rule.enabled },
                        set: { next in
                            var updated = rule
                            updated.enabled = next
                            ingest.updateWatchRule(updated)
                        }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)

                Image(systemName: "folder.fill")
                    .font(.caption)
                    .foregroundStyle(rule.enabled && ingest.watchEnabled ? Color.accentColor : Color.secondary)

                VStack(alignment: .leading, spacing: 1) {
                    Text(rule.displayName)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(TroveSettingsHelpers.abbreviatedPath(rule.dir))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .help(rule.dir)

                Spacer(minLength: 6)

                Button {
                    _ = ingest.scanWatchFoldersNow()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(!ingest.watchEnabled || !rule.enabled || ingest.isScanningWatch || !appState.isWritable)
                .accessibilityLabel(TroveL10n.t("ingest.ui.s2.rule.scan_a11y", fallback: "立即扫描所有已启用的监控文件夹"))
                .help(
                    appState.isWritable
                        ? TroveL10n.t("ingest.ui.s2.rule.scan_help", fallback: "立即扫描监控文件夹（将同步检查全部已启用规则的新文件）")
                        : appState.readOnlyReasonMessage
                )

                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(TroveL10n.t("ingest.rule.del_help", fallback: "删除此监控规则"))
                .help(TroveL10n.t("ingest.rule.del_help", fallback: "删除此监控规则"))
            }

            // Tier 2: Mode (Copy/Move) + Target Folder + Preserve Subdirs + Auto Tags
            HStack(spacing: 8) {
                TroveGlassSegmentedControl(
                    options: WatchImportMode.allCases,
                    selection: Binding(
                        get: { rule.mode },
                        set: { next in
                            guard next != rule.mode else { return }
                            if next == .move {
                                showMoveModeConfirm = true
                            } else {
                                var updated = rule
                                updated.mode = next
                                ingest.updateWatchRule(updated)
                            }
                        }
                    ),
                    title: { $0.label },
                    compact: true,
                    animationsEnabled: appState.displayOptions.enableAnimations
                )

                SearchableFolderPicker(
                    folders: appState.writableFolders,
                    checkedFolderIds: rule.folderId.map { [$0] },
                    noneOptionTitle: TroveL10n.t("ingest.folder.uncat", fallback: "未分类"),
                    isNoneSelected: rule.folderId == nil,
                    onSelectNone: {
                        var updated = rule
                        updated.folderId = nil
                        ingest.updateWatchRule(updated)
                    },
                    arrowEdge: .bottom
                ) { folder in
                    var updated = rule
                    updated.folderId = folder.id
                    ingest.updateWatchRule(updated)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: rule.folderId == nil ? "tray" : "folder")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(targetFolderName)
                            .font(.caption)
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
                .troveNoFocusRing()
                .frame(maxWidth: 120, alignment: .leading)

                TroveSettingsCheckChip(
                    title: TroveL10n.t("ingest.rule.keep_subdirs", fallback: "保留子目录"),
                    isOn: Binding(
                        get: { rule.preserveSubdirs },
                        set: { next in
                            var updated = rule
                            updated.preserveSubdirs = next
                            ingest.updateWatchRule(updated)
                        }
                    )
                )

                TroveGlassTextField(
                    placeholder: TroveL10n.t("ingest.rule.auto_tags", fallback: "自动标签"),
                    text: $tagsDraft,
                    font: .caption,
                    cornerRadius: 6,
                    paddingH: 7,
                    paddingV: 4,
                    onSubmit: { commitRuleTagsImmediately() }
                )
                .frame(minWidth: 88, maxWidth: .infinity)
                .troveOnChange(of: tagsDraft) { _, newVal in
                    tagCommitTask?.cancel()
                    let parsed = TroveFormat.parseTags(newVal)
                    guard parsed != rule.autoTags else { return }
                    let ruleId = rule.id
                    tagCommitTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        guard !Task.isCancelled else { return }
                        commitRuleTags(parsed, ruleId: ruleId)
                    }
                }
            }
            .padding(.leading, 30)
        }
        .padding(.vertical, 2)
        .opacity(ingest.watchEnabled ? (rule.enabled ? 1.0 : 0.65) : 0.55)
        .onAppear {
            tagsDraft = rule.autoTags.joined(separator: ", ")
        }
        .troveOnChange(of: rule.autoTags) { _, next in
            if TroveFormat.parseTags(tagsDraft) != next {
                tagsDraft = next.joined(separator: ", ")
            }
        }
        .onDisappear {
            tagCommitTask?.cancel()
            tagCommitTask = nil
            let parsed = TroveFormat.parseTags(tagsDraft)
            if parsed != rule.autoTags {
                commitRuleTags(parsed, ruleId: rule.id)
            }
        }
        .alert(TroveL10n.t("ingest.rule.move_title", fallback: "切换为「移动入库」模式？"), isPresented: $showMoveModeConfirm) {
            Button(TroveL10n.t("ingest.rule.move_confirm", fallback: "确认移动入库"), role: .destructive) {
                if var latest = ingest.watchRules.first(where: { $0.id == rule.id }) {
                    latest.mode = .move
                    ingest.updateWatchRule(latest)
                }
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
        } message: {
            Text(TroveL10n.f(
                "ingest.rule.move_msg",
                fallback: "「移动入库」会在素材导入资源库后移除原目录「%@」中的源文件。请确认该目录无需保留原始文件副本。",
                rule.displayName
            ))
        }
        .alert(
            TroveL10n.f("ingest.rule.del_title", fallback: "删除监控规则「%@」？", rule.displayName),
            isPresented: $showDeleteConfirm
        ) {
            Button(TroveL10n.t("ingest.rule.del_confirm", fallback: "删除规则"), role: .destructive) {
                tagCommitTask?.cancel()
                tagCommitTask = nil
                ingest.removeWatchRule(id: rule.id)
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
        } message: {
            Text(TroveL10n.t("ingest.rule.del_msg", fallback: "仅删除此监控规则，不会删除文件夹中原文件或已导入的素材。"))
        }
    }

    private func commitRuleTagsImmediately() {
        tagCommitTask?.cancel()
        tagCommitTask = nil
        commitRuleTags(TroveFormat.parseTags(tagsDraft), ruleId: rule.id)
    }

    private func commitRuleTags(_ parsed: [String], ruleId: String) {
        guard var latest = ingest.watchRules.first(where: { $0.id == ruleId }) else { return }
        guard latest.autoTags != parsed else { return }
        latest.autoTags = parsed
        ingest.updateWatchRule(latest)
    }
}

// MARK: - Sidebar 26pt Non-Intrusive Ingest Status Micro-Strip

struct SidebarIngestStatusStrip: View {
    @ObservedObject var appState: AppState
    @ObservedObject var ingest: IngestManager

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var isHovered: Bool = false
    @ViewState private var showPopover: Bool = false
    @ViewState private var isPulsing: Bool = false
    @ViewState private var pulseResetTask: Task<Void, Never>? = nil

    private var activeWatchCount: Int {
        guard ingest.watchEnabled else { return 0 }
        return ingest.watchRules.filter(\.enabled).count
    }

    private var dotColor: Color {
        switch ingest.serverState {
        case .running(_, let isFallback):
            return isFallback ? .orange : .green
        case .failed:
            return .orange
        case .stopped:
            return activeWatchCount > 0 ? .green : Color.secondary.opacity(0.45)
        }
    }

    private var statusSummaryText: String {
        switch ingest.serverState {
        case .running(let port, _):
            if activeWatchCount > 0 {
                return TroveL10n.f(
                    "ingest.strip.run_watch",
                    fallback: "采集 :%d · 监控 %d",
                    Int(port),
                    activeWatchCount
                )
            }
            return TroveL10n.f("ingest.strip.run", fallback: "采集 :%d", Int(port))
        case .failed:
            return TroveL10n.t("ingest.strip.failed", fallback: "采集服务异常")
        case .stopped:
            if activeWatchCount > 0 {
                return TroveL10n.f("ingest.strip.watch_only", fallback: "监控 %d 个目录", activeWatchCount)
            }
            return TroveL10n.t("ingest.strip.stopped", fallback: "采集已停用")
        }
    }

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                    .scaleEffect(isPulsing ? 1.45 : 1.0)
                    .opacity(isPulsing ? 0.7 : 1.0)

                Text(statusSummaryText)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if ingest.sessionIngestedCount > 0 {
                    Text("+\(ingest.sessionIngestedCount)")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .frame(height: 26)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered ? Color.primary.opacity(0.06) : Color.clear)
                    .padding(.horizontal, 6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .troveOnChange(of: ingest.lastIngestPulseAt) { _, newPulse in
            guard newPulse != nil else { return }
            pulseResetTask?.cancel()
            pulseResetTask = nil
            let animationsOn = appState.displayOptions.enableAnimations && !reduceMotion
            guard animationsOn else {
                if isPulsing { isPulsing = false }
                return
            }
            troveWithAnimation(
                enabled: appState.displayOptions.enableAnimations,
                reduceMotion: reduceMotion,
                .easeInOut(duration: 0.25)
            ) {
                isPulsing = true
            }
            pulseResetTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 550_000_000)
                guard !Task.isCancelled else { return }
                troveWithAnimation(
                    enabled: appState.displayOptions.enableAnimations,
                    reduceMotion: reduceMotion,
                    .easeOut(duration: 0.25)
                ) {
                    isPulsing = false
                }
            }
        }
        .onDisappear {
            pulseResetTask?.cancel()
            pulseResetTask = nil
        }
        .help(TroveL10n.t("ingest.strip.help", fallback: "查看本地采集服务与监控目录状态"))
        .popover(isPresented: $showPopover, arrowEdge: .trailing) {
            statusPopoverContent
        }
    }

    private var statusPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(TroveL10n.t("ingest.pop.title", fallback: "本地采集与监控"))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                switch ingest.serverState {
                case .running(let port, let isFallback):
                    AIStatusBadge("127.0.0.1:\(port)", style: isFallback ? .warning : .active)
                case .stopped:
                    AIStatusBadge(TroveL10n.t("ingest.badge.stopped", fallback: "已停用"), style: .neutral)
                case .failed:
                    AIStatusBadge(TroveL10n.t("ingest.badge.err", fallback: "异常"), style: .warning)
                }
            }

            HStack(spacing: 8) {
                Image(systemName: "folder.badge.gearshape")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(
                    ingest.watchEnabled
                        ? TroveL10n.f(
                            "ingest.pop.watch_on",
                            fallback: "目录监控已开启（%d / %d 条生效）",
                            activeWatchCount,
                            ingest.watchRules.count
                        )
                        : TroveL10n.t("ingest.pop.watch_off", fallback: "目录监控未开启")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(TroveL10n.t("ingest.pop.recent", fallback: "最近自动入库"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if ingest.sessionIngestedCount > 0 {
                        Text(TroveL10n.f(
                            "ingest.pop.session_cnt",
                            fallback: "本次会话共 %d 项",
                            ingest.sessionIngestedCount
                        ))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }

                let recent = Array(ingest.recentIngests.prefix(5))
                if recent.isEmpty {
                    Text(TroveL10n.t("ingest.pop.recent_empty", fallback: "暂无最近自动入库记录"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, 6)
                } else {
                    VStack(spacing: 3) {
                        ForEach(recent) { rec in
                            let inCurrentLib = ingest.isRecentIngest(rec, matchingLibraryPath: appState.libraryPath)
                            let otherLibName = inCurrentLib ? nil : ingest.libraryDisplayName(forRecentIngest: rec)
                            Button {
                                if ingest.revealRecentIngest(rec, in: appState) {
                                    showPopover = false
                                }
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: sourceSymbol(for: rec.source))
                                        .font(.caption)
                                        .foregroundStyle(inCurrentLib ? Color.accentColor : Color.secondary)
                                        .frame(width: 14)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(rec.name)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(inCurrentLib ? .primary : .secondary)
                                            .lineLimit(1)
                                        HStack(spacing: 4) {
                                            Text(sourceLabel(for: rec.source))
                                            if let otherLibName, !otherLibName.isEmpty {
                                                Text("· \(otherLibName)")
                                            } else if let fname = rec.folderName, !fname.isEmpty {
                                                Text("· \(fname)")
                                            }
                                        }
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                    }

                                    Spacer(minLength: 4)

                                    Text(relativeTime(rec.timestamp))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(rec.itemId == nil)
                            .help(
                                inCurrentLib
                                    ? TroveL10n.t("ingest.pop.reveal_cur", fallback: "在当前资源库中定位该素材")
                                    : TroveL10n.f(
                                        "ingest.pop.reveal_other",
                                        fallback: "该素材位于「%@」，点击尝试切换或提示",
                                        otherLibName ?? TroveL10n.t("ingest.pop.other_lib", fallback: "其他资源库")
                                    )
                            )
                        }
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                Button(TroveL10n.t("ingest.test_conn", fallback: "测试连接")) {
                    Task { _ = await ingest.testConnection() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!ingest.serverState.isRunning || ingest.isTestingConnection)

                if let health = ingest.lastHealthResult {
                    Text(
                        health.ok
                            ? String(format: "%.0f ms", health.latencyMs)
                            : TroveL10n.t("ingest.pop.test_fail", fallback: "失败")
                    )
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(health.ok ? .green : .orange)
                }

                Spacer()

                Button(TroveL10n.t("ingest.pop.settings", fallback: "采集设置…")) {
                    showPopover = false
                    appState.openSettings(tab: .ingest)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 300)
    }

    private func sourceSymbol(for source: String) -> String {
        switch source.lowercased() {
        case "watch": return "folder.badge.plus"
        case "clipboard": return "doc.on.clipboard"
        default: return "globe"
        }
    }

    private func sourceLabel(for source: String) -> String {
        switch source.lowercased() {
        case "watch": return TroveL10n.t("ingest.src.watch", fallback: "监控目录")
        case "clipboard": return TroveL10n.t("ingest.src.clip", fallback: "剪贴板")
        default: return TroveL10n.t("ingest.src.ext", fallback: "浏览器扩展")
        }
    }

    private func relativeTime(_ date: Date) -> String {
        let sec = max(0, Int(Date().timeIntervalSince(date)))
        if sec < 60 { return TroveL10n.t("ingest.time.now", fallback: "刚刚") }
        if sec < 3600 { return TroveL10n.f("ingest.time.mins", fallback: "%d分钟前", sec / 60) }
        return TroveL10n.f("ingest.time.hrs", fallback: "%d小时前", sec / 3600)
    }
}
