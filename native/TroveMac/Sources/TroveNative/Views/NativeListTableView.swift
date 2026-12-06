import AppKit
import Foundation
import SwiftUI

private final class ListNameCellView: NSTableCellView {
    let thumbView = NSImageView()
    let titleField = NSTextField(labelWithString: "")
    let subtitleField = NSTextField(labelWithString: "")
    var representedItemId: String = ""

    private var titleTopConstraint: NSLayoutConstraint?
    private var titleCenterYConstraint: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .none

        thumbView.translatesAutoresizingMaskIntoConstraints = false
        thumbView.focusRingType = .none
        thumbView.imageScaling = .scaleProportionallyUpOrDown
        thumbView.wantsLayer = true
        thumbView.layer?.cornerRadius = 7
        thumbView.layer?.cornerCurve = .continuous
        thumbView.layer?.masksToBounds = true
        thumbView.layer?.borderWidth = 0.5

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.focusRingType = .none
        titleField.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1

        subtitleField.translatesAutoresizingMaskIntoConstraints = false
        subtitleField.focusRingType = .none
        subtitleField.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        subtitleField.textColor = .secondaryLabelColor
        subtitleField.lineBreakMode = .byTruncatingTail
        subtitleField.maximumNumberOfLines = 1

        addSubview(thumbView)
        addSubview(titleField)
        addSubview(subtitleField)

        let topC = titleField.topAnchor.constraint(equalTo: topAnchor, constant: 8)
        let centerC = titleField.centerYAnchor.constraint(equalTo: centerYAnchor)
        centerC.isActive = false
        titleTopConstraint = topC
        titleCenterYConstraint = centerC

        NSLayoutConstraint.activate([
            thumbView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            thumbView.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumbView.widthAnchor.constraint(equalToConstant: 38),
            thumbView.heightAnchor.constraint(equalToConstant: 38),

            titleField.leadingAnchor.constraint(equalTo: thumbView.trailingAnchor, constant: 10),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            topC,

            subtitleField.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            subtitleField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            subtitleField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 2),
        ])

        refreshThumbAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshThumbAppearance()
    }

    private func refreshThumbAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            thumbView.layer?.backgroundColor = NSColor(white: isDark ? 1.0 : 0.0, alpha: isDark ? 0.055 : 0.04).cgColor
            thumbView.layer?.borderColor = NSColor(white: isDark ? 1.0 : 0.0, alpha: isDark ? 0.10 : 0.06).cgColor
        }
    }

    func configure(title: String, subtitle: String) {
        titleField.stringValue = title
        subtitleField.stringValue = subtitle
        let hasSubtitle = !subtitle.isEmpty
        subtitleField.isHidden = !hasSubtitle
        titleTopConstraint?.isActive = hasSubtitle
        titleCenterYConstraint?.isActive = !hasSubtitle
    }
}

private final class ListStarCellView: NSTableCellView {
    private let labelField = NSTextField(labelWithString: "")
    private var currentStar: Int = 0
    private var hoveredStar: Int? = nil
    private var trackingArea: NSTrackingArea?
    var onRate: ((Int) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .none
        labelField.translatesAutoresizingMaskIntoConstraints = false
        labelField.focusRingType = .none
        labelField.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        labelField.lineBreakMode = .byClipping
        labelField.maximumNumberOfLines = 1
        addSubview(labelField)
        textField = labelField
        NSLayoutConstraint.activate([
            labelField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            labelField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            labelField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(star: Int, onRate: @escaping (Int) -> Void) {
        self.currentStar = max(0, min(5, star))
        self.hoveredStar = nil
        self.onRate = onRate
        refreshText()
    }

    private func refreshText() {
        let display = hoveredStar ?? currentStar
        labelField.textColor = display > 0 ? .systemYellow : .tertiaryLabelColor
        labelField.stringValue = display > 0
            ? String(repeating: "★", count: display) + String(repeating: "☆", count: 5 - display)
            : "☆☆☆☆☆"
    }

    private func starIndex(at point: NSPoint) -> Int? {
        let textRect = labelField.frame
        let startX = textRect.minX
        let totalW = max(55.0, textRect.width)
        let relX = point.x - startX
        guard relX >= -4 && relX <= totalW + 6 else { return nil }
        let slotW = totalW / 5.0
        let idx = Int(floor(max(0, relX) / slotW)) + 1
        return max(1, min(5, idx))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let next = starIndex(at: pt)
        if next != hoveredStar {
            hoveredStar = next
            refreshText()
        }
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredStar != nil {
            hoveredStar = nil
            refreshText()
        }
        super.mouseExited(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let clicked = starIndex(at: pt) {
            let nextStar = (clicked == currentStar) ? 0 : clicked
            currentStar = nextStar
            hoveredStar = nil
            refreshText()
            onRate?(nextStar)
            return
        }
        super.mouseDown(with: event)
    }
}

private final class TroveTableRowView: NSTableRowView {
    var isHovered: Bool = false {
        didSet {
            if oldValue != isHovered {
                needsDisplay = true
            }
        }
    }

    var isAlternateRow: Bool = false {
        didSet {
            if oldValue != isAlternateRow {
                needsDisplay = true
            }
        }
    }

    override var focusRingType: NSFocusRingType {
        get { .none }
        set {}
    }

    /// Keeps semantic star/triage/metadata colors crisp over translucent tinted Liquid Glass selection capsules.
    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        .normal
    }

    private var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private var pillRect: NSRect {
        bounds.insetBy(dx: 8, dy: 1.5)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard !isSelected else { return }
        let isDark = isDarkAppearance
        let rect = pillRect
        guard rect.width > 4, rect.height > 4 else { return }

        if isHovered {
            let path = NSBezierPath(roundedRect: rect, xRadius: TroveGlassTokens.controlRadius, yRadius: TroveGlassTokens.controlRadius)
            let fill = isDark ? NSColor(white: 1.0, alpha: 0.06) : NSColor(white: 0.0, alpha: 0.04)
            fill.setFill()
            path.fill()
        } else if isAlternateRow {
            let path = NSBezierPath(roundedRect: rect, xRadius: TroveGlassTokens.controlRadius, yRadius: TroveGlassTokens.controlRadius)
            let fill = isDark ? NSColor(white: 1.0, alpha: 0.02) : NSColor(white: 0.0, alpha: 0.015)
            fill.setFill()
            path.fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let isDark = isDarkAppearance
        let rect = pillRect
        guard rect.width > 4, rect.height > 4 else { return }

        let path = NSBezierPath(roundedRect: rect, xRadius: TroveGlassTokens.controlRadius, yRadius: TroveGlassTokens.controlRadius)
        let active = window?.isKeyWindow ?? true

        let fillColor: NSColor
        if active {
            fillColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.22 : 0.13)
        } else {
            fillColor = isDark ? NSColor(white: 1.0, alpha: 0.08) : NSColor(white: 0.0, alpha: 0.06)
        }

        fillColor.setFill()
        path.fill()
    }
}

final class TroveTableView: NSTableView {
    weak var coordinator: NativeListTableHostView?
    private var hoverTrackingArea: NSTrackingArea?
    private(set) var hoveredRow: Int = -1

    override var focusRingType: NSFocusRingType {
        get { .none }
        set {}
    }

    override var focusRingMaskBounds: NSRect {
        .zero
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let nextRow = row(at: pt)
        updateHoveredRow(nextRow)
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        clearHoveredRow()
        super.mouseExited(with: event)
    }

    func clearHoveredRow() {
        updateHoveredRow(-1)
    }

    private func updateHoveredRow(_ nextRow: Int) {
        guard nextRow != hoveredRow else { return }
        let prev = hoveredRow
        hoveredRow = nextRow
        if prev >= 0, prev < numberOfRows, let prevView = rowView(atRow: prev, makeIfNecessary: false) as? TroveTableRowView {
            prevView.isHovered = false
        }
        if nextRow >= 0, nextRow < numberOfRows, let nextView = rowView(atRow: nextRow, makeIfNecessary: false) as? TroveTableRowView {
            nextView.isHovered = true
        }
    }

    override func keyDown(with event: NSEvent) {
        if coordinator?.handleKeyDown(event) == true {
            return
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        coordinator?.buildContextMenu(for: event)
    }

    @objc func copy(_ sender: Any?) {
        coordinator?.handleCopy(sender)
    }

    @objc func paste(_ sender: Any?) {
        coordinator?.handlePaste(sender)
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard let action = item.action else { return false }
        if action == #selector(copy(_:)) {
            return coordinator?.canCopySelection() ?? false
        }
        if action == #selector(paste(_:)) {
            return coordinator?.canPasteFromClipboard() ?? false
        }
        if action == #selector(selectAll(_:)) {
            return numberOfRows > 0
        }
        return super.validateUserInterfaceItem(item)
    }
}

final class NativeListTableHostView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private static let maxBriefCacheEntries = 1024
    private static let maxExifCacheEntries = 2048

    weak var appState: AppState?
    private let scrollView = NSScrollView()
    private let tableView = TroveTableView()
    private var briefCache: [UInt32: ItemBrief] = [:]
    private var exifCameraCache: [UInt32: String] = [:]
    private var exifCameraAttempted: Set<UInt32> = []
    private var exifCameraInFlight: Set<UInt32> = []
    private var columnResizePersistWorkItem: DispatchWorkItem?
    private var folderNameById: [String: String] = [:]
    private var cachedFlatFolders: [FlatFolderItem] = []
    private var lastQueryPtr: OpaquePointer?
    private var lastRev: UInt64 = UInt64.max
    private var lastMetaRev: UInt64 = UInt64.max
    private var lastCloudSignature: CloudVisibleSignature?
    private var isSyncingSelection = false
    private var isSyncingSortDescriptors = false

    private struct CloudVisibleSignature: Equatable {
        let isICloud: Bool
        let trackedCount: Int
        let cloudOnlyCount: Int
        let activeDownloadCount: Int
        let visibleResidencies: [CloudItemResidency]
    }

    override var focusRingType: NSFocusRingType {
        get { .none }
        set {}
    }

    var topContentInset: CGFloat = 58.0 {
        didSet {
            if abs(topContentInset - oldValue) > 0.5 {
                applyScrollInsets(previousEffectiveTop: oldValue + floatingTopExtra)
            }
        }
    }

    var floatingTopExtra: CGFloat = 0.0 {
        didSet {
            if abs(floatingTopExtra - oldValue) > 0.5 {
                applyScrollInsets(previousEffectiveTop: topContentInset + oldValue)
            }
        }
    }

    var floatingBottomExtra: CGFloat = 0.0 {
        didSet {
            if abs(floatingBottomExtra - oldValue) > 0.5 {
                applyScrollInsets(previousEffectiveTop: topContentInset + floatingTopExtra)
            }
        }
    }

    private static let hiddenColumnsDefaultsKey = "trove.v08.listHiddenColumns"
    private static let columnWidthsDefaultsKey = "trove.v08.listColumnWidths"
    private static let columnOrderDefaultsKey = "trove.v08.listColumnOrder"

    private struct ColumnSpec {
        let id: String
        let titleKey: String
        let titleFallback: String
        let width: CGFloat
        let minW: CGFloat
        let maxW: CGFloat
        let sortKey: String?
        let defaultHidden: Bool
        let alwaysVisible: Bool

        var title: String {
            TroveL10n.t(titleKey, fallback: titleFallback)
        }
    }

    private static let allColumnSpecs: [ColumnSpec] = [
        ColumnSpec(id: "name", titleKey: "list.col.name", titleFallback: "名称", width: 300, minW: 180, maxW: 900, sortKey: "name", defaultHidden: false, alwaysVisible: true),
        ColumnSpec(id: "ext", titleKey: "list.col.ext", titleFallback: "格式", width: 64, minW: 52, maxW: 96, sortKey: "ext", defaultHidden: false, alwaysVisible: false),
        ColumnSpec(id: "dims", titleKey: "list.col.dims", titleFallback: "分辨率", width: 108, minW: 80, maxW: 160, sortKey: "px", defaultHidden: false, alwaysVisible: false),
        ColumnSpec(id: "size", titleKey: "list.col.size", titleFallback: "大小", width: 82, minW: 64, maxW: 120, sortKey: "size", defaultHidden: false, alwaysVisible: false),
        ColumnSpec(id: "star", titleKey: "list.col.star", titleFallback: "评分", width: 82, minW: 68, maxW: 110, sortKey: "star", defaultHidden: false, alwaysVisible: false),
        ColumnSpec(id: "triage", titleKey: "list.col.triage", titleFallback: "审片", width: 64, minW: 52, maxW: 92, sortKey: nil, defaultHidden: false, alwaysVisible: false),
        ColumnSpec(id: "cloud", titleKey: "list.col.cloud", titleFallback: "iCloud 状态", width: 88, minW: 68, maxW: 140, sortKey: nil, defaultHidden: true, alwaysVisible: false),
        ColumnSpec(id: "tags", titleKey: "list.col.tags", titleFallback: "标签", width: 180, minW: 90, maxW: 500, sortKey: nil, defaultHidden: false, alwaysVisible: false),
        ColumnSpec(id: "folders", titleKey: "list.col.folders", titleFallback: "文件夹", width: 140, minW: 80, maxW: 320, sortKey: nil, defaultHidden: true, alwaysVisible: false),
        ColumnSpec(id: "camera", titleKey: "list.col.camera", titleFallback: "相机", width: 130, minW: 80, maxW: 260, sortKey: nil, defaultHidden: true, alwaysVisible: false),
        ColumnSpec(id: "duration", titleKey: "list.col.duration", titleFallback: "时长", width: 72, minW: 56, maxW: 110, sortKey: "duration", defaultHidden: true, alwaysVisible: false),
        ColumnSpec(id: "btime", titleKey: "list.col.btime", titleFallback: "导入时间", width: 136, minW: 108, maxW: 200, sortKey: "btime", defaultHidden: false, alwaysVisible: false),
    ]

    private func applyScrollInsets(previousEffectiveTop: CGFloat) {
        let effectiveTop = topContentInset + floatingTopExtra
        let effectiveBottom = 72.0 + floatingBottomExtra
        let curY = scrollView.contentView.bounds.origin.y
        let wasAtTop = curY <= -previousEffectiveTop + 8.0
        scrollView.contentInsets = NSEdgeInsets(top: effectiveTop, left: 0, bottom: effectiveBottom, right: 0)
        scrollView.scrollerInsets = NSEdgeInsets(top: effectiveTop, left: 0, bottom: max(16.0, floatingBottomExtra * 0.25), right: 0)
        if wasAtTop {
            scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: -effectiveTop))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    init(appState: AppState) {
        self.appState = appState
        super.init(frame: .zero)
        focusRingType = .none

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.focusRingType = .none
        scrollView.contentView.focusRingType = .none
        scrollView.contentView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: topContentInset + floatingTopExtra, left: 0, bottom: 72 + floatingBottomExtra, right: 0)
        scrollView.scrollerInsets = NSEdgeInsets(top: topContentInset + floatingTopExtra, left: 0, bottom: 16, right: 0)

        tableView.coordinator = self
        tableView.style = .inset
        tableView.backgroundColor = .clear
        tableView.focusRingType = .none
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.gridStyleMask = []
        tableView.intercellSpacing = NSSize(width: 8, height: 2)
        tableView.rowHeight = 52
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = true
        tableView.allowsColumnResizing = true
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(tableDoubleClicked(_:))
        tableView.setDraggingSourceOperationMask(.copy, forLocal: false)
        tableView.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        tableView.registerForDraggedTypes([.fileURL])
        tableView.setAccessibilityLabel(TroveL10n.t("list.a11y.table", fallback: "素材列表"))

        let savedHidden: Set<String> = {
            if let arr = UserDefaults.standard.stringArray(forKey: Self.hiddenColumnsDefaultsKey) {
                return Set(arr)
            }
            return Set(Self.allColumnSpecs.filter(\.defaultHidden).map(\.id))
        }()
        let savedWidths = (UserDefaults.standard.dictionary(forKey: Self.columnWidthsDefaultsKey) as? [String: Double]) ?? [:]
        let savedOrder = UserDefaults.standard.stringArray(forKey: Self.columnOrderDefaultsKey) ?? []
        let specById = Dictionary(uniqueKeysWithValues: Self.allColumnSpecs.map { ($0.id, $0) })
        var orderedSpecs: [ColumnSpec] = []
        var seenSpecIds = Set<String>()
        for cid in savedOrder {
            if let spec = specById[cid], seenSpecIds.insert(cid).inserted {
                orderedSpecs.append(spec)
            }
        }
        for spec in Self.allColumnSpecs where seenSpecIds.insert(spec.id).inserted {
            orderedSpecs.append(spec)
        }

        for c in orderedSpecs {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(c.id))
            col.title = c.title
            let w = savedWidths[c.id].map { CGFloat($0) } ?? c.width
            col.width = min(c.maxW, max(c.minW, w))
            col.minWidth = c.minW
            col.maxWidth = c.maxW
            col.isHidden = !c.alwaysVisible && savedHidden.contains(c.id)
            if let sk = c.sortKey {
                col.sortDescriptorPrototype = NSSortDescriptor(key: sk, ascending: sk == "name")
            }
            tableView.addTableColumn(col)
        }

        // Right-click header menu for column visibility customization
        let headerMenu = NSMenu(title: TroveL10n.t("list.header_menu.title", fallback: "显示列"))
        for c in Self.allColumnSpecs where !c.alwaysVisible {
            let item = headerMenu.addItem(withTitle: c.title, action: #selector(toggleTableColumn(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = c.id
            item.state = savedHidden.contains(c.id) ? .off : .on
        }
        tableView.headerView?.menu = headerMenu

        scrollView.documentView = tableView
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @objc private func toggleTableColumn(_ sender: NSMenuItem) {
        guard let colId = sender.representedObject as? String,
              let col = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(colId))
        else { return }
        col.isHidden.toggle()
        sender.state = col.isHidden ? .off : .on
        persistColumnPreferences()
    }

    private func persistColumnPreferences() {
        guard appState?.shouldPersistUserPreferences == true else { return }
        let order = tableView.tableColumns.map(\.identifier.rawValue)
        let hidden = tableView.tableColumns.filter(\.isHidden).map(\.identifier.rawValue)
        var widths: [String: Double] = [:]
        for col in tableView.tableColumns {
            widths[col.identifier.rawValue] = Double(col.width)
        }
        UserDefaults.standard.set(order, forKey: Self.columnOrderDefaultsKey)
        UserDefaults.standard.set(hidden, forKey: Self.hiddenColumnsDefaultsKey)
        UserDefaults.standard.set(widths, forKey: Self.columnWidthsDefaultsKey)
    }

    func tableViewColumnDidMove(_ notification: Notification) {
        persistColumnPreferences()
    }

    func tableViewColumnDidResize(_ notification: Notification) {
        columnResizePersistWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.columnResizePersistWorkItem = nil
            self?.persistColumnPreferences()
        }
        columnResizePersistWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            QuickLookPresenter.shared.detachIfOwner(self)
        }
    }

    func teardownForRemoval() {
        if let pending = columnResizePersistWorkItem {
            pending.cancel()
            columnResizePersistWorkItem = nil
            persistColumnPreferences()
        }
        QuickLookPresenter.shared.detachIfOwner(self)
        briefCache.removeAll(keepingCapacity: false)
        exifCameraCache.removeAll(keepingCapacity: false)
        exifCameraAttempted.removeAll(keepingCapacity: false)
        exifCameraInFlight.removeAll(keepingCapacity: false)
        folderNameById.removeAll(keepingCapacity: false)
        cachedFlatFolders.removeAll(keepingCapacity: false)
    }

    private func syncFolderNameCacheIfNeeded(from st: AppState) -> Bool {
        if cachedFlatFolders == st.flatFolders && (!folderNameById.isEmpty || st.flatFolders.isEmpty) {
            return false
        }
        cachedFlatFolders = st.flatFolders
        var map: [String: String] = [:]
        map.reserveCapacity(st.flatFolders.count)
        for f in st.flatFolders {
            map[f.id] = f.name
        }
        folderNameById = map
        return true
    }

    private func computeCloudVisibleSignature(for st: AppState) -> CloudVisibleSignature {
        guard st.isICloudLibrary else {
            return CloudVisibleSignature(
                isICloud: false,
                trackedCount: 0,
                cloudOnlyCount: 0,
                activeDownloadCount: 0,
                visibleResidencies: []
            )
        }
        var visibleResidencies: [CloudItemResidency] = []
        let rowCount = tableView.numberOfRows
        if rowCount > 0, let qh = st.queryHandle, let lib = st.libHandle {
            let vis = tableView.rows(in: tableView.visibleRect)
            let start = max(0, vis.location)
            let end = vis.length > 0 ? min(rowCount, vis.location + vis.length) : min(rowCount, 32)
            if start < end {
                visibleResidencies.reserveCapacity(end - start)
                for row in start..<end {
                    if let idx = qh.itemIdx(at: row), let iid = lib.itemId(itemIdx: idx) {
                        visibleResidencies.append(st.cloudResidency(forItemId: iid))
                    }
                }
            }
        }
        return CloudVisibleSignature(
            isICloud: true,
            trackedCount: st.cloudItemResidencyById.count,
            cloudOnlyCount: st.cloudOnlyCount,
            activeDownloadCount: st.cloudHydration.activeItemIds.count,
            visibleResidencies: visibleResidencies
        )
    }

    private func reloadVisibleRows(columnIds: [String]) {
        let rowCount = tableView.numberOfRows
        guard rowCount > 0 else { return }
        var colSet = IndexSet()
        for cid in columnIds {
            let colIdx = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier(cid))
            if colIdx >= 0 {
                colSet.insert(colIdx)
            }
        }
        guard !colSet.isEmpty else { return }
        let vis = tableView.rows(in: tableView.visibleRect)
        let start = max(0, vis.location)
        let end = vis.length > 0 ? min(rowCount, vis.location + vis.length) : min(rowCount, 32)
        guard start < end else { return }
        tableView.reloadData(forRowIndexes: IndexSet(integersIn: start..<end), columnIndexes: colSet)
    }

    private func syncSortDescriptorsFromAppState() {
        guard let st = appState else { return }
        let desired: [NSSortDescriptor]
        if st.videoShuffleSeed != nil || st.watchSortOverride != nil {
            desired = []
        } else if Self.allColumnSpecs.contains(where: { $0.sortKey == st.sortField.rawValue }) {
            desired = [NSSortDescriptor(key: st.sortField.rawValue, ascending: st.sortDirection == .asc)]
        } else {
            desired = []
        }
        let current = tableView.sortDescriptors
        let matches: Bool = {
            guard current.count == desired.count else { return false }
            if current.isEmpty { return true }
            return current[0].key == desired[0].key && current[0].ascending == desired[0].ascending
        }()
        guard !matches else { return }
        isSyncingSortDescriptors = true
        tableView.sortDescriptors = desired
        isSyncingSortDescriptors = false
    }

    func syncState() {
        guard let st = appState else { return }
        let curQ = st.queryHandle?.ptr
        let curRev = st.libHandle?.rev ?? 0
        let curMetaRev = st.extendedMeta.revision
        let foldersChanged = syncFolderNameCacheIfNeeded(from: st)

        if curRev != lastRev {
            lastRev = curRev
            lastQueryPtr = curQ
            lastMetaRev = curMetaRev
            briefCache.removeAll(keepingCapacity: true)
            exifCameraCache.removeAll(keepingCapacity: true)
            exifCameraAttempted.removeAll(keepingCapacity: true)
            exifCameraInFlight.removeAll(keepingCapacity: true)
            tableView.clearHoveredRow()
            tableView.reloadData()
            lastCloudSignature = computeCloudVisibleSignature(for: st)
        } else if curQ != lastQueryPtr {
            lastQueryPtr = curQ
            lastMetaRev = curMetaRev
            tableView.clearHoveredRow()
            tableView.reloadData()
            lastCloudSignature = computeCloudVisibleSignature(for: st)
        } else {
            var colsToReload: [String] = []
            if curMetaRev != lastMetaRev {
                lastMetaRev = curMetaRev
                colsToReload.append("triage")
            }
            let curCloudSig = computeCloudVisibleSignature(for: st)
            if curCloudSig != lastCloudSignature {
                lastCloudSignature = curCloudSig
                colsToReload.append("cloud")
            }
            if foldersChanged {
                colsToReload.append("folders")
            }
            if !colsToReload.isEmpty {
                reloadVisibleRows(columnIds: colsToReload)
            }
        }
        lastQueryPtr = curQ
        syncSortDescriptorsFromAppState()
        syncSelectionFromAppState()
    }

    func resetForLibraryChange() {
        briefCache.removeAll(keepingCapacity: true)
        exifCameraCache.removeAll(keepingCapacity: true)
        exifCameraAttempted.removeAll(keepingCapacity: true)
        exifCameraInFlight.removeAll(keepingCapacity: true)
        folderNameById.removeAll(keepingCapacity: true)
        cachedFlatFolders.removeAll(keepingCapacity: true)
        AsyncThumbnailCache.shared.clear()
        lastQueryPtr = nil
        lastRev = UInt64.max
        lastMetaRev = UInt64.max
        lastCloudSignature = nil
        tableView.clearHoveredRow()
        tableView.reloadData()
    }

    private func syncSelectionFromAppState() {
        guard let st = appState, let qh = st.queryHandle else { return }
        var targetSet = IndexSet()
        for idx in st.selectedItemIndices {
            if let row = qh.pos(for: idx) {
                targetSet.insert(row)
            }
        }
        if tableView.selectedRowIndexes != targetSet {
            isSyncingSelection = true
            tableView.selectRowIndexes(targetSet, byExtendingSelection: false)
            isSyncingSelection = false
        }
    }

    private func brief(forRow row: Int) -> (idx: UInt32, brief: ItemBrief)? {
        guard let st = appState,
              let qh = st.queryHandle,
              let lib = st.libHandle,
              let itemIdx = qh.itemIdx(at: row)
        else { return nil }

        if let cached = briefCache[itemIdx] {
            return (itemIdx, cached)
        }
        if let loaded = lib.itemBrief(itemIdx: itemIdx) {
            if briefCache.count >= Self.maxBriefCacheEntries {
                briefCache.removeAll(keepingCapacity: true)
            }
            briefCache[itemIdx] = loaded
            return (itemIdx, loaded)
        }
        return nil
    }

    /// Non-blocking EXIF camera reader: returns cached value immediately and hydrates missing rows off-main
    /// so 120Hz scrolling never executes synchronous SQLite/FFI `itemExif` queries on `@MainActor`.
    private func cachedCameraOrScheduleLoad(forItemIdx idx: UInt32) -> String? {
        if let cached = exifCameraCache[idx] {
            return cached
        }
        if exifCameraAttempted.contains(idx) || exifCameraInFlight.contains(idx) {
            return nil
        }
        guard let lib = appState?.libHandle else { return nil }
        let targetRev = lib.rev
        exifCameraInFlight.insert(idx)

        Task.detached(priority: .utility) { [weak self] in
            let camera = lib.itemExif(itemIdx: idx)?.camera
            await MainActor.run { [weak self] in
                guard let self, self.appState?.libHandle?.rev == targetRev else { return }
                self.exifCameraInFlight.remove(idx)
                self.exifCameraAttempted.insert(idx)
                if let camera, !camera.isEmpty {
                    if self.exifCameraCache.count >= Self.maxExifCacheEntries {
                        self.exifCameraCache.removeAll(keepingCapacity: true)
                        self.exifCameraAttempted.removeAll(keepingCapacity: true)
                    }
                    self.exifCameraCache[idx] = camera
                    if let row = self.appState?.queryHandle?.pos(for: idx) {
                        let colIdx = self.tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("camera"))
                        if colIdx >= 0 {
                            self.tableView.reloadData(
                                forRowIndexes: IndexSet(integer: row),
                                columnIndexes: IndexSet(integer: colIdx)
                            )
                        }
                    }
                }
            }
        }
        return nil
    }

    // MARK: - NSTableViewDataSource

    func numberOfRows(in tableView: NSTableView) -> Int {
        appState?.queryHandle?.total ?? 0
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard let st = appState,
              let qh = st.queryHandle,
              let lib = st.libHandle,
              let idx = qh.itemIdx(at: row)
        else { return nil }
        let itemId = lib.itemId(itemIdx: idx)
        let rawOrig = lib.originalPath(itemIdx: idx)
        let rawThumb = lib.thumbPath(itemIdx: idx)
        let localDiskPath: String? = {
            if let p = rawOrig, !p.isEmpty, !ApplePhotosURI.isApplePhotosPath(p) { return p }
            if let p = rawThumb, !p.isEmpty, !ApplePhotosURI.isApplePhotosPath(p) { return p }
            return nil
        }()
        guard itemId != nil || localDiskPath != nil else { return nil }
        let pbItem = NSPasteboardItem()
        if let path = localDiskPath {
            let url = URL(fileURLWithPath: path)
            pbItem.setString(url.absoluteString, forType: .fileURL)
        }
        if let itemId {
            pbItem.setString(itemId, forType: NSPasteboard.PasteboardType("com.trove.item-id"))
        }
        return pbItem
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !isSyncingSortDescriptors else { return }
        guard let first = tableView.sortDescriptors.first,
              let key = first.key,
              let field = SortField(rawValue: key)
        else { return }
        let dir: SortDirection = first.ascending ? .asc : .desc
        appState?.setSort(field: field, direction: dir)
    }

    private func droppedLibraryPackage(from urls: [URL], currentLibraryPath: String) -> (url: URL, kind: LibraryKind)? {
        guard urls.count == 1 else { return nil }
        let cand = urls[0].standardizedFileURL
        if !currentLibraryPath.isEmpty,
           ImportPipelineController.isSameOrInsideLibrary(cand, libraryPath: currentLibraryPath)
        {
            return nil
        }
        guard let kind = AppState.detectLibraryKind(cand.path) else {
            return nil
        }
        return (cand, kind)
    }

    private func promptHandleDroppedLibraryPackage(url: URL, kind: LibraryKind, appState st: AppState) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        switch kind {
        case .troveManaged, .inPlaceFolder:
            alert.messageText = TroveL10n.t("wall.drop_library.title", fallback: "切换打开资源库？")
            alert.informativeText = TroveL10n.f("wall.drop_library.body", fallback: "检测到「%@」是 Trove 资源库包体，是否切换打开该资源库（而非作为普通素材导入）？", url.lastPathComponent)
            alert.addButton(withTitle: TroveL10n.t("wall.drop_library.switch_open", fallback: "切换打开"))
            alert.addButton(withTitle: TroveL10n.t("common.cancel", fallback: "取消"))
        case .eagleLegacy:
            alert.messageText = TroveL10n.t("wall.drop_eagle.title", fallback: "检测到 Eagle 资源库")
            alert.informativeText = TroveL10n.f("wall.drop_eagle.body", fallback: "「%@」是 Eagle .library 资源库。推荐一键迁移为 .trovelib 原生库（同卷 APFS 零占盘），也可以兼容模式直接切换打开。", url.lastPathComponent)
            alert.addButton(withTitle: TroveL10n.t("wall.drop_eagle.migrate", fallback: "一键迁移为原生库"))
            alert.addButton(withTitle: TroveL10n.t("wall.drop_eagle.compat_open", fallback: "兼容模式打开"))
            alert.addButton(withTitle: TroveL10n.t("common.cancel", fallback: "取消"))
        }

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            switch kind {
            case .troveManaged, .inPlaceFolder:
                if response == .alertFirstButtonReturn {
                    st.openLibrary(path: url.path)
                }
            case .eagleLegacy:
                if response == .alertFirstButtonReturn {
                    st.openSetupWizard(.migrate(preselectedSource: url.path))
                } else if response == .alertSecondButtonReturn {
                    st.openLibrary(path: url.path)
                }
            }
        }

        if let hostWindow = window {
            alert.beginSheetModal(for: hostWindow, completionHandler: handleResponse)
        } else {
            handleResponse(alert.runModal())
        }
    }

    func tableView(
        _ tableView: NSTableView,
        validateDrop info: NSDraggingInfo,
        proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        if info.draggingSource is TroveTableView || info.draggingSource is MetalWallHostView {
            return []
        }
        guard let st = appState, st.libHandle != nil else {
            return []
        }
        guard let urls = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty else {
            return []
        }
        if droppedLibraryPackage(from: urls, currentLibraryPath: st.libraryPath) != nil {
            tableView.setDropRow(-1, dropOperation: .on)
            return .copy
        }
        guard st.isWritable else {
            return []
        }
        if !st.libraryPath.isEmpty,
           urls.allSatisfy({ ImportPipelineController.isSameOrInsideLibrary($0, libraryPath: st.libraryPath) })
        {
            return []
        }
        tableView.setDropRow(-1, dropOperation: .on)
        return .copy
    }

    func tableView(
        _ tableView: NSTableView,
        acceptDrop info: NSDraggingInfo,
        row: Int,
        dropOperation: NSTableView.DropOperation
    ) -> Bool {
        if info.draggingSource is TroveTableView || info.draggingSource is MetalWallHostView {
            return false
        }
        guard let st = appState, st.libHandle != nil else {
            return false
        }
        guard let urls = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty else {
            return false
        }
        if let pkg = droppedLibraryPackage(from: urls, currentLibraryPath: st.libraryPath) {
            promptHandleDroppedLibraryPackage(url: pkg.url, kind: pkg.kind, appState: st)
            return true
        }
        guard st.isWritable else {
            return false
        }
        if !st.libraryPath.isEmpty,
           urls.allSatisfy({ ImportPipelineController.isSameOrInsideLibrary($0, libraryPath: st.libraryPath) })
        {
            return false
        }
        st.importExternalURLs(urls)
        return true
    }

    // MARK: - NSTableViewDelegate

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rowId = NSUserInterfaceItemIdentifier("TroveGlassRow")
        let rowView = (tableView.makeView(withIdentifier: rowId, owner: self) as? TroveTableRowView)
            ?? TroveTableRowView(frame: .zero)
        rowView.identifier = rowId
        rowView.isAlternateRow = (row % 2 == 1)
        rowView.isHovered = (row == self.tableView.hoveredRow)
        return rowView
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let colId = tableColumn?.identifier.rawValue,
              let info = brief(forRow: row)
        else { return nil }
        let item = info.brief

        if colId == "name" {
            let cellId = NSUserInterfaceItemIdentifier("NameCell")
            let cell = (tableView.makeView(withIdentifier: cellId, owner: self) as? ListNameCellView)
                ?? ListNameCellView(frame: .zero)
            cell.identifier = cellId
            cell.representedItemId = item.id

            var subParts: [String] = []
            if let dur = item.duration, dur > 0.5 {
                subParts.append("▶ \(TroveFormat.duration(dur))")
            }
            if !item.folders.isEmpty {
                subParts.append(TroveL10n.f("list.subtitle.folders_count", fallback: "%d 个文件夹", item.folders.count))
            }
            if item.missing == true {
                subParts.append(TroveL10n.t("list.subtitle.missing_file", fallback: "原文件缺失"))
            }
            cell.configure(title: item.name, subtitle: subParts.joined(separator: " · "))

            if let lib = appState?.libHandle {
                let path = lib.thumbPath(itemIdx: info.idx) ?? lib.originalPath(itemIdx: info.idx)
                let itemId = item.id
                let cached = AsyncThumbnailCache.shared.requestThumbnail(
                    itemId: itemId,
                    path: path,
                    maxPixel: 96,
                    fallbackToFileIcon: true
                ) { [weak cell] img in
                    guard let cell, cell.representedItemId == itemId else { return }
                    cell.thumbView.image = img
                }
                cell.thumbView.image = cached
            } else {
                cell.thumbView.image = nil
            }
            return cell
        }

        if colId == "star" {
            let cellId = NSUserInterfaceItemIdentifier("StarCell")
            let cell = (tableView.makeView(withIdentifier: cellId, owner: self) as? ListStarCellView)
                ?? ListStarCellView(frame: .zero)
            cell.identifier = cellId
            let itemIdx = info.idx
            let itemId = item.id
            cell.configure(star: item.star ?? 0) { [weak self] nextStar in
                guard let self, let st = self.appState else { return }
                guard st.isWritable else {
                    st.showToast(st.readOnlyReasonMessage, severity: .warning)
                    self.reloadVisibleRows(columnIds: ["star"])
                    return
                }
                self.briefCache.removeValue(forKey: itemIdx)
                st.updateItems(ids: [itemId], spec: ["star": nextStar])
            }
            return cell
        }

        let cellId = NSUserInterfaceItemIdentifier("TextCell_\(colId)")
        let cell: NSTableCellView
        let field: NSTextField
        if let existing = tableView.makeView(withIdentifier: cellId, owner: self) as? NSTableCellView,
           let tf = existing.textField {
            cell = existing
            field = tf
        } else {
            cell = NSTableCellView(frame: .zero)
            cell.identifier = cellId
            cell.focusRingType = .none
            field = NSTextField(labelWithString: "")
            field.translatesAutoresizingMaskIntoConstraints = false
            field.focusRingType = .none
            field.lineBreakMode = .byTruncatingTail
            field.maximumNumberOfLines = 1
            cell.addSubview(field)
            cell.textField = field
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }

        switch colId {
        case "ext":
            field.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
            field.textColor = .secondaryLabelColor
            field.stringValue = item.ext.isEmpty ? "—" : item.ext.uppercased()
        case "dims":
            field.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            field.textColor = .secondaryLabelColor
            if let w = item.width, let h = item.height, w > 0, h > 0 {
                field.stringValue = "\(Int(w)) × \(Int(h))"
            } else {
                field.stringValue = "—"
            }
        case "size":
            field.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            field.textColor = .secondaryLabelColor
            field.stringValue = item.size.map { TroveFormat.bytes($0) } ?? "—"
        case "star":
            let s = max(0, min(5, item.star ?? 0))
            field.font = NSFont.systemFont(ofSize: 12, weight: .regular)
            field.textColor = s > 0 ? .systemYellow : .tertiaryLabelColor
            field.stringValue = s > 0 ? String(repeating: "★", count: s) + String(repeating: "☆", count: 5 - s) : "☆☆☆☆☆"
        case "triage":
            let flag = appState?.extendedMeta.triageFlag(for: item.id) ?? .none
            field.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
            switch flag {
            case .pick:
                field.textColor = .systemGreen
                field.stringValue = TroveL10n.t("list.triage.pick", fallback: "精选")
            case .reject:
                field.textColor = .systemRed
                field.stringValue = TroveL10n.t("list.triage.reject", fallback: "淘汰")
            case .none:
                field.textColor = .tertiaryLabelColor
                field.stringValue = "—"
            }
        case "tags":
            field.font = NSFont.systemFont(ofSize: 12, weight: .regular)
            field.textColor = .secondaryLabelColor
            field.stringValue = item.tags.isEmpty ? "—" : item.tags.joined(separator: ", ")
        case "cloud":
            field.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
            if let st = appState, st.isICloudLibrary {
                let res = st.cloudResidency(forItemId: item.id)
                switch res {
                case .downloadedSynced:
                    field.textColor = .systemGreen
                    field.stringValue = TroveL10n.t("list.cloud.downloaded", fallback: "☁ 已下载")
                case .cloudOnly:
                    field.textColor = .controlAccentColor
                    field.stringValue = TroveL10n.t("list.cloud.cloud_only", fallback: "☁ 仅云端")
                case .downloading(let pct):
                    field.textColor = .controlAccentColor
                    field.stringValue = "↓ \(Int((pct * 100).rounded()))%"
                case .uploading:
                    field.textColor = .controlAccentColor
                    field.stringValue = TroveL10n.t("list.cloud.uploading", fallback: "↑ 上传中")
                case .conflicted:
                    field.textColor = .systemRed
                    field.stringValue = TroveL10n.t("list.cloud.conflicted", fallback: "⚠ 冲突")
                case .error:
                    field.textColor = .systemOrange
                    field.stringValue = TroveL10n.t("list.cloud.error", fallback: "⚠ 异常")
                case .localOnly:
                    field.textColor = .secondaryLabelColor
                    field.stringValue = TroveL10n.t("list.cloud.local_only", fallback: "本地")
                }
            } else {
                field.textColor = .tertiaryLabelColor
                field.stringValue = "—"
            }
        case "folders":
            field.font = NSFont.systemFont(ofSize: 12, weight: .regular)
            field.textColor = .secondaryLabelColor
            if let st = appState, !item.folders.isEmpty {
                if folderNameById.isEmpty && !st.flatFolders.isEmpty {
                    _ = syncFolderNameCacheIfNeeded(from: st)
                }
                let names = item.folders.compactMap { folderNameById[$0] }
                field.stringValue = names.isEmpty ? "—" : names.joined(separator: ", ")
            } else {
                field.stringValue = "—"
            }
        case "camera":
            field.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
            field.textColor = .secondaryLabelColor
            field.stringValue = cachedCameraOrScheduleLoad(forItemIdx: info.idx) ?? "—"
        case "duration":
            field.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
            field.textColor = .secondaryLabelColor
            if let dur = item.duration, dur > 0.1 {
                field.stringValue = TroveFormat.duration(dur)
            } else {
                field.stringValue = "—"
            }
        case "btime":
            field.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
            field.textColor = .secondaryLabelColor
            field.stringValue = TroveFormat.dateMs(item.btime)
        default:
            field.stringValue = ""
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if isSyncingSelection { return }
        guard let st = appState, let qh = st.queryHandle else { return }
        var nextSel = Set<UInt32>()
        var lastIdx: UInt32?
        for row in tableView.selectedRowIndexes {
            if let idx = qh.itemIdx(at: row) {
                nextSel.insert(idx)
                lastIdx = idx
            }
        }
        if tableView.clickedRow >= 0, let clickedIdx = qh.itemIdx(at: tableView.clickedRow), nextSel.contains(clickedIdx) {
            lastIdx = clickedIdx
        }
        st.setSelection(nextSel, primary: lastIdx)
    }

    @objc private func tableDoubleClicked(_ sender: Any?) {
        let row = tableView.clickedRow
        guard row >= 0, let idx = appState?.queryHandle?.itemIdx(at: row) else { return }
        appState?.performAssetOpenTrigger(.doubleClick, targetItemIdx: idx, quickLookOwner: self)
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard let st = appState else { return false }
        if PrivacyVaultController.shared.isPrivacyShieldActive {
            return false
        }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

        // Esc -> Close Lightbox or clear selection
        if event.keyCode == 53 && mods.isEmpty {
            if st.lightboxItemIdx != nil {
                st.closeLightbox()
                return true
            }
            if !st.selectedItemIndices.isEmpty {
                st.clearSelection()
                return true
            }
            return false
        }
        // ⌥⌘R -> Reveal in Finder
        if mods == [.command, .option] && event.charactersIgnoringModifiers?.lowercased() == "r" {
            if let p = st.primarySelectedIndex {
                st.libHandle?.revealItem(itemIdx: p)
            }
            return true
        }
        // ⌘⌫ / ⌘⌦ -> Trash / Hide (NEVER restores in Trash scope, matching MainApp.swift)
        if mods == .command && (event.keyCode == 51 || event.keyCode == 117) {
            if st.scope == .trash {
                return false
            }
            if !st.selectedItemIndices.isEmpty && st.isWritable {
                st.moveSelectedToTrash()
                return true
            }
            return false
        }
        // ⇧⌘E -> Export
        if mods == [.command, .shift] && event.charactersIgnoringModifiers?.lowercased() == "e" {
            if !st.selectedItemIndices.isEmpty && !st.isInPlaceOfflineReadOnly {
                st.openExportSheet()
                return true
            }
            return false
        }
        // ⌘G / ⇧⌘G -> Stack / Dissolve
        if mods == .command && event.charactersIgnoringModifiers?.lowercased() == "g" {
            st.createStackFromSelection()
            return true
        }
        if mods == [.command, .shift] && event.charactersIgnoringModifiers?.lowercased() == "g" {
            st.dissolveStackContainingSelection()
            return true
        }

        // ⌥Space -> Always QuickLook
        if mods == .option && event.keyCode == 49 {
            toggleQuickLook()
            return true
        }

        guard mods.isEmpty else { return false }

        if event.keyCode == 49 { // Space -> Configured action (default: Trove Lightbox)
            return st.performAssetOpenTrigger(.space, quickLookOwner: self)
        }
        if event.keyCode == 36 || event.keyCode == 76 { // Return -> Configured action
            if st.performAssetOpenTrigger(.enter, quickLookOwner: self) {
                return true
            }
        }

        if let ch = event.charactersIgnoringModifiers?.lowercased() {
            if ch == "b" {
                if !st.selectedItemIndices.isEmpty {
                    st.toggleShelfForSelection()
                } else {
                    st.showShelf.toggle()
                }
                return true
            }
            if !st.selectedItemIndices.isEmpty {
                switch ch {
                case "0", "1", "2", "3", "4", "5":
                    if let star = Int(ch) {
                        st.updateSelectedItems(spec: ["star": star])
                        return true
                    }
                case "p":
                    st.setTriageForSelection(.pick)
                    return true
                case "x":
                    st.setTriageForSelection(.reject)
                    return true
                case "u":
                    st.setTriageForSelection(.none)
                    return true
                case "c":
                    st.openCompare()
                    return true
                case "n":
                    st.openSurvey()
                    return true
                default:
                    break
                }
            }
        }
        return false
    }

    func buildContextMenu(for event: NSEvent) -> NSMenu? {
        guard let st = appState, let qh = st.queryHandle else { return nil }
        let pt = tableView.convert(event.locationInWindow, from: nil)
        let row = tableView.row(at: pt)
        if row >= 0 && !tableView.isRowSelected(row) {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        guard !st.selectedItemIndices.isEmpty else { return nil }

        let menu = NSMenu()
        menu.autoenablesItems = false
        let writable = st.isWritable
        let roReason = st.readOnlyReasonMessage

        let targetIdx: UInt32? = (st.selectedItemIndices.count == 1)
            ? st.primarySelectedIndex
            : (row >= 0 ? qh.itemIdx(at: row) : nil)
        if let targetIdx {
            let openItem = menu.addItem(withTitle: TroveL10n.t("list.menu.view_lightbox", fallback: "查看大图"), action: #selector(ctxOpenLightbox), keyEquivalent: "")
            openItem.target = self
            openItem.representedObject = NSNumber(value: targetIdx)

            if let ext = st.libHandle?.itemBrief(itemIdx: targetIdx)?.ext,
               AssetTaxonomy.videoExts.contains(AssetTaxonomy.normalizeExt(ext))
            {
                let peekItem = menu.addItem(
                    withTitle: TroveL10n.t("video.peek.context_menu", fallback: "全片 16 帧速览"),
                    action: #selector(ctxOpenVideoContactPeek(_:)),
                    keyEquivalent: ""
                )
                peekItem.target = self
                peekItem.representedObject = NSNumber(value: targetIdx)
            }
        }

        let ql = menu.addItem(withTitle: TroveL10n.termQuickLook, action: #selector(ctxQuickLook), keyEquivalent: "")
        ql.target = self

        let openExt = menu.addItem(withTitle: TroveL10n.t("menu.open_default_app", fallback: "用默认应用打开"), action: #selector(ctxOpenExternal), keyEquivalent: "")
        openExt.target = self

        let cmpItem = menu.addItem(withTitle: "\(TroveL10n.termCompare) (C)", action: #selector(ctxOpenCompare), keyEquivalent: "")
        cmpItem.target = self

        let srvItem = menu.addItem(withTitle: "\(TroveL10n.termSurvey) (N)", action: #selector(ctxOpenSurvey), keyEquivalent: "")
        srvItem.target = self

        menu.addItem(.separator())

        // Rating submenu
        let starSub = NSMenu()
        starSub.autoenablesItems = false
        for n in 0...5 {
            let title = n == 0 ? TroveL10n.t("list.menu.clear_rating", fallback: "清除评分 (0)") : String(repeating: "★", count: n) + " (\(n))"
            let mi = starSub.addItem(withTitle: title, action: #selector(ctxSetStar(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = n
            mi.isEnabled = writable
            if !writable { mi.toolTip = roReason }
        }
        let starRoot = menu.addItem(withTitle: TroveL10n.t("list.menu.rating", fallback: "星级评分"), action: nil, keyEquivalent: "")
        starRoot.submenu = starSub

        // Triage submenu
        let triSub = NSMenu()
        triSub.autoenablesItems = false
        let tPick = triSub.addItem(withTitle: TroveL10n.t("list.menu.triage_pick", fallback: "标记为精选 (P)"), action: #selector(ctxTriagePick), keyEquivalent: "")
        tPick.target = self
        tPick.isEnabled = writable
        if !writable { tPick.toolTip = roReason }
        let tRej = triSub.addItem(withTitle: TroveL10n.t("list.menu.triage_reject", fallback: "标记为淘汰 (X)"), action: #selector(ctxTriageReject), keyEquivalent: "")
        tRej.target = self
        tRej.isEnabled = writable
        if !writable { tRej.toolTip = roReason }
        let tClr = triSub.addItem(withTitle: TroveL10n.t("list.menu.triage_clear", fallback: "清除审片标记 (U)"), action: #selector(ctxTriageClear), keyEquivalent: "")
        tClr.target = self
        tClr.isEnabled = writable
        if !writable { tClr.toolTip = roReason }
        let triRoot = menu.addItem(withTitle: TroveL10n.t("list.menu.triage", fallback: "审片标记"), action: nil, keyEquivalent: "")
        triRoot.submenu = triSub

        // Writable folders archive submenu (excludes read-only physical FS folders; overflows > 40 into "More folders…")
        let writableFolders = st.writableFolders
        if !writableFolders.isEmpty {
            let fSub = NSMenu()
            fSub.autoenablesItems = false
            let directLimit = 40
            for f in writableFolders.prefix(directLimit) {
                let indent = String(repeating: "  ", count: min(f.depth, 4))
                let mi = fSub.addItem(withTitle: "\(indent)\(f.name)", action: #selector(ctxAddToFolder(_:)), keyEquivalent: "")
                mi.target = self
                mi.representedObject = f.id
                mi.isEnabled = writable
                if !writable { mi.toolTip = roReason }
            }
            if writableFolders.count > directLimit {
                fSub.addItem(.separator())
                let overflow = Array(writableFolders.dropFirst(directLimit))
                let moreSub = NSMenu()
                moreSub.autoenablesItems = false
                for f in overflow {
                    let indent = String(repeating: "  ", count: min(f.depth, 4))
                    let mi = moreSub.addItem(withTitle: "\(indent)\(f.name)", action: #selector(ctxAddToFolder(_:)), keyEquivalent: "")
                    mi.target = self
                    mi.representedObject = f.id
                    mi.isEnabled = writable
                    if !writable { mi.toolTip = roReason }
                }
                let moreTitle = TroveL10n.f("list.menu.more_folders", fallback: "更多文件夹（%d）…", overflow.count)
                let moreRoot = fSub.addItem(withTitle: moreTitle, action: nil, keyEquivalent: "")
                moreRoot.submenu = moreSub
            }
            let fRoot = menu.addItem(
                withTitle: st.isInPlaceLibrary
                    ? TroveL10n.t("list.menu.archive_collection", fallback: "归档到虚拟合集")
                    : TroveL10n.t("list.menu.archive_folder", fallback: "归档到文件夹"),
                action: nil,
                keyEquivalent: ""
            )
            fRoot.submenu = fSub
        }

        menu.addItem(.separator())

        let shelfItem = menu.addItem(withTitle: TroveL10n.t("list.menu.toggle_shelf", fallback: "加入 / 移出暂存架 (B)"), action: #selector(ctxToggleShelf), keyEquivalent: "")
        shelfItem.target = self

        if st.selectedItemIndices.count >= 2 {
            let stackItem = menu.addItem(withTitle: TroveL10n.t("list.menu.create_stack", fallback: "创建叠放组 (⌘G)"), action: #selector(ctxCreateStack), keyEquivalent: "")
            stackItem.target = self
            stackItem.isEnabled = writable
            if !writable { stackItem.toolTip = roReason }
        }

        let moodItem = menu.addItem(withTitle: TroveL10n.t("list.menu.add_moodboard", fallback: "加入情绪板"), action: #selector(ctxAddToMoodboard), keyEquivalent: "")
        moodItem.target = self
        moodItem.isEnabled = writable
        if !writable { moodItem.toolTip = roReason }

        let renameItem = menu.addItem(withTitle: TroveL10n.t("menu.batch_rename", fallback: "批量重命名…"), action: #selector(ctxBatchRename), keyEquivalent: "")
        renameItem.target = self
        renameItem.isEnabled = writable
        if !writable { renameItem.toolTip = roReason }

        let exportItem = menu.addItem(withTitle: TroveL10n.t("list.menu.export_selected", fallback: "导出选中素材… (⇧⌘E)"), action: #selector(ctxExport), keyEquivalent: "")
        exportItem.target = self
        exportItem.isEnabled = !st.isInPlaceOfflineReadOnly

        menu.addItem(.separator())

        let reveal = menu.addItem(withTitle: TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示"), action: #selector(ctxReveal), keyEquivalent: "")
        reveal.target = self
        let copyAssets = menu.addItem(withTitle: TroveL10n.t("list.menu.copy_assets", fallback: "复制素材"), action: #selector(ctxCopyAssets), keyEquivalent: "c")
        copyAssets.keyEquivalentModifierMask = .command
        copyAssets.target = self
        let copyPaths = menu.addItem(withTitle: TroveL10n.t("menu.copy_file_paths", fallback: "复制文件路径"), action: #selector(ctxCopyPaths), keyEquivalent: "c")
        copyPaths.keyEquivalentModifierMask = [.command, .option]
        copyPaths.target = self

        let selectedIds = st.selectedItemIds()
        let beforeCloudCount = menu.items.count
        ICloudContextMenuBuilder.appendCloudSubmenuIfRelevant(
            to: menu,
            appState: st,
            itemIds: selectedIds,
            target: self,
            downloadAction: #selector(ctxCloudDownload),
            evictAction: #selector(ctxCloudEvict),
            resolveConflictAction: #selector(ctxCloudResolveConflict)
        )
        if menu.items.count > beforeCloudCount, let cloudSub = menu.items.last?.submenu {
            let downloadingCount = selectedIds.reduce(0) { $0 + (st.cloudResidency(forItemId: $1).isDownloading ? 1 : 0) }
            if downloadingCount > 0 {
                let cancelTitle = downloadingCount > 1
                    ? TroveL10n.f("list.menu.cancel_download_n", fallback: "取消下载（%d 项）", downloadingCount)
                    : TroveL10n.t("list.menu.cancel_download", fallback: "取消下载")
                let cancelItem = NSMenuItem(title: cancelTitle, action: #selector(ctxCloudCancelDownload), keyEquivalent: "")
                cancelItem.target = self
                cancelItem.isEnabled = true
                cloudSub.insertItem(cancelItem, at: min(1, cloudSub.items.count))
            }
        }

        menu.addItem(.separator())
        if st.scope == .trash {
            let restore = menu.addItem(withTitle: st.restoreFromTrashActionTitle, action: #selector(ctxRestore), keyEquivalent: "")
            restore.target = self
            restore.isEnabled = writable
            if !writable { restore.toolTip = roReason }
        } else {
            let trash = menu.addItem(withTitle: st.moveToTrashActionTitle, action: #selector(ctxTrash), keyEquivalent: "")
            trash.target = self
            trash.isEnabled = writable
            if !writable { trash.toolTip = roReason }
        }
        return menu
    }

    @objc private func ctxOpenLightbox(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            appState?.openLightbox(itemIdx: n.uint32Value)
        }
    }

    @objc private func ctxOpenVideoContactPeek(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            appState?.openVideoContactPeek(itemIdx: Int(n.uint32Value))
        }
    }

    @objc private func ctxOpenCompare() { appState?.openCompare() }
    @objc private func ctxOpenSurvey() { appState?.openSurvey() }
    @objc private func ctxCloudDownload() {
        guard let st = appState else { return }
        let ids = st.selectedItemIds()
        Task { @MainActor in
            _ = await st.hydrateItems(ids: ids)
        }
    }
    @objc private func ctxCloudCancelDownload() {
        guard let st = appState else { return }
        let downloadingIds = st.selectedItemIds().filter { st.cloudResidency(forItemId: $0).isDownloading }
        if !downloadingIds.isEmpty {
            st.cancelHydration(ids: downloadingIds)
        }
    }
    @objc private func ctxCloudEvict() {
        guard let st = appState else { return }
        let ids = st.selectedItemIds()
        Task { @MainActor in
            _ = await st.evictItems(ids: ids)
        }
    }
    @objc private func ctxCloudResolveConflict() {
        appState?.openBatchSheet(.syncConflict)
    }
    @objc private func ctxSetStar(_ sender: NSMenuItem) { appState?.updateSelectedItems(spec: ["star": sender.tag]) }
    @objc private func ctxTriagePick() { appState?.setTriageForSelection(.pick) }
    @objc private func ctxTriageReject() { appState?.setTriageForSelection(.reject) }
    @objc private func ctxTriageClear() { appState?.setTriageForSelection(.none) }
    @objc private func ctxAddToFolder(_ sender: NSMenuItem) {
        if let fid = sender.representedObject as? String {
            appState?.addSelectedToFolder(folderId: fid)
        }
    }
    @objc private func ctxToggleShelf() { appState?.toggleShelfForSelection() }
    @objc private func ctxCreateStack() { appState?.createStackFromSelection() }
    @objc private func ctxBatchRename() { appState?.openBatchSheet(.batchRename) }
    @objc private func ctxExport() { appState?.openExportSheet() }

    @objc private func ctxAddToMoodboard() {
        _ = appState?.addSelectedToMoodboard(boardId: appState?.activeMoodboardId)
    }

    @objc private func ctxQuickLook() { toggleQuickLook() }
    @objc private func ctxOpenExternal() { appState?.openSelectedInDefaultApp() }

    @objc private func ctxReveal() {
        if let p = appState?.primarySelectedIndex { appState?.libHandle?.revealItem(itemIdx: p) }
    }

    @objc private func ctxCopyAssets() {
        handleCopy(nil)
    }

    @objc private func ctxCopyPaths() {
        appState?.copySelectedFilePaths()
    }

    @objc private func ctxTrash() { appState?.moveSelectedToTrash() }
    @objc private func ctxRestore() { appState?.restoreSelectedFromTrash() }

    func canCopySelection() -> Bool {
        guard let st = appState else { return false }
        return ClipboardService.canCopy(from: st)
    }

    func canPasteFromClipboard() -> Bool {
        guard let st = appState, st.libHandle != nil, st.isWritable else { return false }
        return ClipboardService.canPaste()
    }

    func handleCopy(_ sender: Any?) {
        guard let st = appState else { return }
        _ = ClipboardService.copySelection(from: st)
    }

    func handlePaste(_ sender: Any?) {
        guard let st = appState, st.libHandle != nil, st.isWritable else { return }
        let allowDup = NSApp.currentEvent?.modifierFlags.contains([.option, .shift]) == true
        ClipboardService.triggerPaste(into: st, allowSelfDuplicate: allowDup)
    }

    func toggleQuickLook() {
        appState?.toggleQuickLook(owner: self)
    }
}

struct NativeListTableRepresentable: NSViewRepresentable {
    let appState: AppState
    var topContentInset: CGFloat
    var floatingTopExtra: CGFloat = 0
    var floatingBottomExtra: CGFloat = 0
    var layoutRevision: UInt64
    var selection: Set<UInt32>

    final class Coordinator {
        var lastTopInset: CGFloat = -1
        var lastFloatingTopExtra: CGFloat = -1
        var lastFloatingBottomExtra: CGFloat = -1
        var lastLayoutRevision: UInt64 = UInt64.max
        var lastMetaRevision: UInt64 = UInt64.max
        var lastSortKey: String = ""
        var lastCloudStamp: (Bool, Int, Int, Int) = (false, -1, -1, -1)
        var lastSelection: Set<UInt32> = []
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NativeListTableHostView {
        let v = NativeListTableHostView(appState: appState)
        v.topContentInset = topContentInset
        v.floatingTopExtra = floatingTopExtra
        v.floatingBottomExtra = floatingBottomExtra
        appState.listView = v
        context.coordinator.lastTopInset = topContentInset
        context.coordinator.lastFloatingTopExtra = floatingTopExtra
        context.coordinator.lastFloatingBottomExtra = floatingBottomExtra
        context.coordinator.lastLayoutRevision = layoutRevision
        context.coordinator.lastMetaRevision = appState.extendedMeta.revision
        context.coordinator.lastSortKey = appState.sortKey
        context.coordinator.lastCloudStamp = (
            appState.isICloudLibrary,
            appState.cloudItemResidencyById.count,
            appState.cloudOnlyCount,
            appState.cloudHydration.activeItemIds.count
        )
        context.coordinator.lastSelection = selection
        v.syncState()
        return v
    }

    func updateNSView(_ nsView: NativeListTableHostView, context: Context) {
        let c = context.coordinator
        var needsSync = false
        if abs(c.lastTopInset - topContentInset) > 0.5 {
            c.lastTopInset = topContentInset
            nsView.topContentInset = topContentInset
        }
        if abs(c.lastFloatingTopExtra - floatingTopExtra) > 0.5 {
            c.lastFloatingTopExtra = floatingTopExtra
            nsView.floatingTopExtra = floatingTopExtra
        }
        if abs(c.lastFloatingBottomExtra - floatingBottomExtra) > 0.5 {
            c.lastFloatingBottomExtra = floatingBottomExtra
            nsView.floatingBottomExtra = floatingBottomExtra
        }
        if c.lastLayoutRevision != layoutRevision {
            c.lastLayoutRevision = layoutRevision
            needsSync = true
        }
        if c.lastMetaRevision != appState.extendedMeta.revision {
            c.lastMetaRevision = appState.extendedMeta.revision
            needsSync = true
        }
        if c.lastSortKey != appState.sortKey {
            c.lastSortKey = appState.sortKey
            needsSync = true
        }
        let curCloudStamp = (
            appState.isICloudLibrary,
            appState.cloudItemResidencyById.count,
            appState.cloudOnlyCount,
            appState.cloudHydration.activeItemIds.count
        )
        if c.lastCloudStamp != curCloudStamp {
            c.lastCloudStamp = curCloudStamp
            needsSync = true
        }
        if c.lastSelection != selection {
            c.lastSelection = selection
            needsSync = true
        }
        if needsSync {
            nsView.syncState()
        }
    }

    static func dismantleNSView(_ nsView: NativeListTableHostView, coordinator: Coordinator) {
        nsView.teardownForRemoval()
        if nsView.appState?.listView === nsView {
            nsView.appState?.listView = nil
        }
    }
}
