import AppKit
import Combine
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    /// Posted when clicking a `.pageExcerpt` moodboard node to jump back to the exact source book & page.
    static let troveJumpToBookPage = Notification.Name("com.trove.jumpToBookPage")
    /// Posted by `FloatingMoodboardWindow` right before mutating a board so `MoodboardCanvasView` captures an Undo snapshot.
    static let troveMoodboardWillMutateFromFloating = Notification.Name("com.trove.moodboardWillMutateFromFloating")
    /// Routed from main Edit -> Undo / Redo menu while Moodboard scope is active so menu clicks never leak to SQLite Undo.
    static let troveMoodboardUndoRequested = Notification.Name("com.trove.moodboardUndoRequested")
    static let troveMoodboardRedoRequested = Notification.Name("com.trove.moodboardRedoRequested")
}

// MARK: - Moodboard Node Connectors Store (Library-External STATE_DIR, Zero Library Pollution)

struct MoodboardConnector: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var fromNodeId: String
    var toNodeId: String
    var label: String = ""
    var colorHex: String = "#38BDF8"
}

@MainActor
final class MoodboardConnectorStore: ObservableObject {
    static let shared = MoodboardConnectorStore()

    @Published private(set) var revision: UInt64 = 0
    /// Keyed by `libraryKey -> [boardId: [MoodboardConnector]]`
    private var storage: [String: [String: [MoodboardConnector]]] = [:]
    private var loadStarted: Bool = false
    private var mutatedLibKeys: Set<String> = []

    private static var storeURL: URL {
        TrovePaths.stateRoot().appendingPathComponent("moodboard_connectors.json")
    }

    private func ensureLoaded() {
        guard !loadStarted else { return }
        loadStarted = true
        let url = Self.storeURL
        Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode([String: [String: [MoodboardConnector]]].self, from: data)
            else { return }
            await MainActor.run {
                var merged = decoded
                for (k, v) in self.storage where self.mutatedLibKeys.contains(k) {
                    merged[k] = v
                }
                self.storage = merged
                self.revision &+= 1
            }
        }
    }

    private func persist() {
        let snap = storage
        let url = Self.storeURL
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snap) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    func connectors(forBoardId boardId: String, libKey: String) -> [MoodboardConnector] {
        ensureLoaded()
        return storage[libKey]?[boardId] ?? []
    }

    func snapshot(forLibKey libKey: String) -> [String: [MoodboardConnector]] {
        ensureLoaded()
        return storage[libKey] ?? [:]
    }

    func restoreSnapshot(_ snap: [String: [MoodboardConnector]], forLibKey libKey: String) {
        ensureLoaded()
        mutatedLibKeys.insert(libKey)
        storage[libKey] = snap
        revision &+= 1
        persist()
    }

    func hasConnector(between a: String, and b: String, boardId: String, libKey: String) -> Bool {
        let list = connectors(forBoardId: boardId, libKey: libKey)
        return list.contains {
            ($0.fromNodeId == a && $0.toNodeId == b) || ($0.fromNodeId == b && $0.toNodeId == a)
        }
    }

    /// Toggles a connector between `fromId` and `toId`. Returns `true` if created, `false` if removed.
    @discardableResult
    func toggleConnector(from fromId: String, to toId: String, boardId: String, libKey: String) -> Bool {
        ensureLoaded()
        guard fromId != toId else { return false }
        mutatedLibKeys.insert(libKey)
        var byBoard = storage[libKey] ?? [:]
        var list = byBoard[boardId] ?? []
        if let idx = list.firstIndex(where: {
            ($0.fromNodeId == fromId && $0.toNodeId == toId) || ($0.fromNodeId == toId && $0.toNodeId == fromId)
        }) {
            list.remove(at: idx)
            byBoard[boardId] = list
            storage[libKey] = byBoard
            revision &+= 1
            persist()
            return false
        } else {
            let conn = MoodboardConnector(
                id: "c_\(UUID().uuidString.prefix(8))",
                fromNodeId: fromId,
                toNodeId: toId
            )
            list.append(conn)
            byBoard[boardId] = list
            storage[libKey] = byBoard
            revision &+= 1
            persist()
            return true
        }
    }

    func pruneOrphans(validNodeIds: Set<String>, boardId: String, libKey: String) {
        ensureLoaded()
        guard var byBoard = storage[libKey], var list = byBoard[boardId] else { return }
        let before = list.count
        list.removeAll { !validNodeIds.contains($0.fromNodeId) || !validNodeIds.contains($0.toNodeId) }
        if list.count != before {
            byBoard[boardId] = list
            storage[libKey] = byBoard
            revision &+= 1
            persist()
        }
    }

    func copyConnectors(from oldBoardId: String, to newBoardId: String, idMap: [String: String], libKey: String) {
        ensureLoaded()
        let src = storage[libKey]?[oldBoardId] ?? []
        guard !src.isEmpty else { return }
        let copied: [MoodboardConnector] = src.compactMap { c in
            guard let nf = idMap[c.fromNodeId], let nt = idMap[c.toNodeId] else { return nil }
            return MoodboardConnector(id: "c_\(UUID().uuidString.prefix(8))", fromNodeId: nf, toNodeId: nt, label: c.label, colorHex: c.colorHex)
        }
        guard !copied.isEmpty else { return }
        var byBoard = storage[libKey] ?? [:]
        byBoard[newBoardId] = copied
        storage[libKey] = byBoard
        revision &+= 1
        persist()
    }
}

// MARK: - Phase 4 Book Page Excerpt -> Moodboard Persistence Service (STATE_DIR Zero Pollution)

enum MoodboardPageExcerptService {
    /// Renders a Display P3 PNG excerpt of a book page into `<STATE_DIR>/moodboard_excerpts/<libKey>/`,
    /// appends a `.pageExcerpt` node to the target moodboard, and records `asset_links(book_excerpt)`.
    @MainActor
    @discardableResult
    static func addPageExcerpt(
        cgImage: CGImage,
        bookItemId: String,
        bookTitle: String,
        pageNumber: Int,
        boardId: String? = nil,
        appState: AppState
    ) -> MoodboardNode? {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return nil
        }
        let libKey = appState.libraryPath.isEmpty
            ? "default"
            : TrovePaths.libraryKey(for: URL(fileURLWithPath: appState.libraryPath))
        let outDir = TrovePaths.stateRoot()
            .appendingPathComponent("moodboard_excerpts", isDirectory: true)
            .appendingPathComponent(libKey, isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let nodeId = "ex_\(UUID().uuidString.prefix(10))"
        let pngURL = outDir.appendingPathComponent("\(nodeId).png")

        // Ensure Display P3 PNG serialization
        guard writeDisplayP3PNG(cgImage: cgImage, to: pngURL) else {
            return nil
        }

        let targetBoardId = boardId ?? appState.activeMoodboardId
        var board = targetBoardId.flatMap { bid in appState.extendedMeta.doc.moodboards.first { $0.id == bid } }
            ?? appState.extendedMeta.doc.moodboards.first
            ?? MoodboardDoc(id: "mb_\(UUID().uuidString.prefix(8))", name: TroveL10n.t("moodboard.s2.default_name", fallback: "默认情绪板"), items: [])

        let col = board.items.count
        let aspect = max(0.45, min(2.2, Double(cgImage.width) / Double(max(1, cgImage.height))))
        let w = 260.0
        let h = max(140.0, min(420.0, w / aspect))
        let maxZ = (board.items.map(\.zIndex).max() ?? 0) + 1
        let cleanTitle = bookTitle.isEmpty ? TroveL10n.t("moodboard.s2.excerpt.default_title", fallback: "画册摘页") : bookTitle
        let node = MoodboardNode(
            id: nodeId,
            itemId: bookItemId,
            x: Double(col % 4) * 280.0 + 48.0,
            y: Double(col / 4) * 320.0 + 48.0,
            w: w,
            h: h,
            zIndex: maxZ,
            note: "P.\(pageNumber)",
            kind: .pageExcerpt,
            title: "\(cleanTitle) · P.\(pageNumber)",
            excerptImagePath: pngURL.path,
            sourcePageNumber: pageNumber
        )
        board.items.append(node)
        _ = appState.extendedMeta.upsertMoodboard(board)
        appState.activeMoodboardId = board.id

        // Record bidirectional `asset_links(book_excerpt)` in SQLite when writable
        if appState.isWritable, !bookItemId.isEmpty, let lib = appState.libHandle {
            let jDir = appState.journalDir
            let dstId = "moodboard:\(board.id):\(nodeId)"
            let meta: [String: Any] = [
                "page": pageNumber,
                "boardId": board.id,
                "nodeId": nodeId,
                "excerptPath": pngURL.path,
            ]
            Task.detached(priority: .utility) {
                _ = lib.runAction(
                    name: "asset.link",
                    params: [
                        "src_id": bookItemId,
                        "dst_id": dstId,
                        "link_kind": "book_excerpt",
                        "meta_json": meta,
                    ],
                    dryRun: false,
                    journalDir: jDir
                )
            }
        }
        return node
    }

    static func writeDisplayP3PNG(cgImage: CGImage, to url: URL) -> Bool {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return false }
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let p3Image: CGImage
        if let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: p3, bitmapInfo: bitmapInfo) {
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            p3Image = ctx.makeImage() ?? cgImage
        } else {
            p3Image = cgImage
        }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(dest, p3Image, nil)
        return CGImageDestinationFinalize(dest)
    }

    @MainActor
    static func jumpBackToBook(node: MoodboardNode, appState: AppState) {
        guard !node.itemId.isEmpty, let idx = appState.itemIndex(forItemId: node.itemId) else { return }
        appState.openLightbox(itemIdx: idx)
        if let page = node.sourcePageNumber, page >= 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                NotificationCenter.default.post(
                    name: .troveJumpToBookPage,
                    object: nil,
                    userInfo: ["itemId": node.itemId, "page": page]
                )
            }
        }
    }
}

// MARK: - Display P3 High-DPI Moodboard 2.0 PNG Exporter

enum MoodboardCanvasExporter {
    struct RenderNodeInput: Sendable {
        let kind: MoodboardNodeKind
        let x: Double
        let y: Double
        let w: Double
        let h: Double
        let zIndex: Int
        let rotation: Double
        let title: String
        let note: String
        let colorHex: String
        let imagePath: String?
    }

    struct RenderConnectorInput: Sendable {
        let fromX: Double
        let fromY: Double
        let toX: Double
        let toY: Double
        let colorHex: String
    }

    /// Collects resolved disk image paths & connector endpoints on `@MainActor` so heavy decode & PNG/PDF rasterization
    /// can execute completely off-MainActor inside `Task.detached`.
    @MainActor
    static func collectRenderInputs(
        board: MoodboardDoc,
        appState: AppState,
        connectors: [MoodboardConnector] = []
    ) -> (nodes: [RenderNodeInput], connectors: [RenderConnectorInput], isDark: Bool) {
        let dark = (NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) ?? .aqua) == .darkAqua
        let resolveSafeMediaPath: (UInt32) -> String? = { idx in
            if let op = appState.libHandle?.originalPath(itemIdx: idx), !op.isEmpty, !ICloudPlatformService.isDataless(path: op) {
                return op
            }
            if let tp = appState.libHandle?.thumbPath(itemIdx: idx), !tp.isEmpty, !ICloudPlatformService.isDataless(path: tp) {
                return tp
            }
            return nil
        }
        let sorted = board.items
            .filter { node in
                if (node.kind == .image || node.kind == .pageExcerpt),
                   !node.itemId.isEmpty,
                   appState.isItemHiddenInLockedVault(itemId: node.itemId)
                {
                    return false
                }
                return true
            }
            .sorted { $0.zIndex < $1.zIndex }
        let nodesById = Dictionary(sorted.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let inputs: [RenderNodeInput] = sorted.map { node in
            let path: String? = {
                if node.kind == .pageExcerpt {
                    if let ep = node.excerptImagePath, !ep.isEmpty, !ICloudPlatformService.isDataless(path: ep) { return ep }
                    if let idx = appState.itemIndex(forItemId: node.itemId) {
                        return resolveSafeMediaPath(idx)
                    }
                    return nil
                }
                guard node.kind == .image, let idx = appState.itemIndex(forItemId: node.itemId) else { return nil }
                return resolveSafeMediaPath(idx)
            }()
            return RenderNodeInput(
                kind: node.kind,
                x: node.x,
                y: node.y,
                w: max(40.0, node.w),
                h: max(40.0, node.h),
                zIndex: node.zIndex,
                rotation: node.rotation,
                title: node.title,
                note: node.note,
                colorHex: node.colorHex,
                imagePath: path
            )
        }
        let connInputs: [RenderConnectorInput] = connectors.compactMap { c in
            guard let a = nodesById[c.fromNodeId], let b = nodesById[c.toNodeId] else { return nil }
            return RenderConnectorInput(
                fromX: a.x + max(40.0, a.w) * 0.5,
                fromY: a.y + max(40.0, a.h) * 0.5,
                toX: b.x + max(40.0, b.w) * 0.5,
                toY: b.y + max(40.0, b.h) * 0.5,
                colorHex: c.colorHex
            )
        }
        return (inputs, connInputs, dark)
    }

    /// Collects resolved disk image paths on `@MainActor` and renders a crisp high-DPI Display P3 PNG
    /// supporting all Moodboard 2.0 node types (images with rotation/notes, sticky notes, frames, swatches, connectors).
    @MainActor
    static func renderPNGData(
        board: MoodboardDoc,
        appState: AppState,
        scale: CGFloat = 2.0,
        padding: CGFloat = 48.0,
        isDark: Bool? = nil,
        connectors: [MoodboardConnector] = []
    ) -> Data? {
        guard !board.items.isEmpty else { return nil }
        let collected = collectRenderInputs(board: board, appState: appState, connectors: connectors)
        return renderPNGDataSync(
            nodes: collected.nodes,
            connectors: collected.connectors,
            scale: scale,
            padding: padding,
            isDark: isDark ?? collected.isDark
        )
    }

    @MainActor
    @discardableResult
    static func exportPNG(
        board: MoodboardDoc,
        appState: AppState,
        to url: URL,
        scale: CGFloat = 2.0,
        padding: CGFloat = 48.0,
        isDark: Bool? = nil
    ) -> Bool {
        guard let data = renderPNGData(
            board: board,
            appState: appState,
            scale: scale,
            padding: padding,
            isDark: isDark
        ) else {
            return false
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            fputs("[MoodboardCanvasExporter] write PNG failed: \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    nonisolated static func renderPNGDataSync(
        nodes: [RenderNodeInput],
        connectors: [RenderConnectorInput] = [],
        scale: CGFloat = 2.0,
        padding: CGFloat = 48.0,
        isDark: Bool = true
    ) -> Data? {
        guard !nodes.isEmpty else { return nil }

        let minX = nodes.map(\.x).min() ?? 0
        let minY = nodes.map(\.y).min() ?? 0
        let maxX = nodes.map { $0.x + $0.w }.max() ?? 400
        let maxY = nodes.map { $0.y + $0.h }.max() ?? 400

        let logicalW = max(160.0, (maxX - minX) + Double(padding) * 2.0)
        let logicalH = max(160.0, (maxY - minY) + Double(padding) * 2.0)

        let maxOutputPx = 8192.0
        let maxLogical = max(logicalW, logicalH)
        let effectiveScale = min(Double(max(1.0, scale)), maxOutputPx / max(1.0, maxLogical))
        let pxW = max(64, Int((logicalW * effectiveScale).rounded()))
        let pxH = max(64, Int((logicalH * effectiveScale).rounded()))

        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // Flip to top-left logical coordinate space matching SwiftUI canvas.
        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: CGFloat(effectiveScale), y: -CGFloat(effectiveScale))

        drawBoardScene(
            ctx: ctx,
            nodes: nodes,
            connectors: connectors,
            minX: minX,
            minY: minY,
            logicalW: logicalW,
            logicalH: logicalH,
            effectiveScale: effectiveScale,
            padding: padding,
            isDark: isDark,
            colorSpace: colorSpace
        )

        guard let rendered = ctx.makeImage() else { return nil }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, rendered, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutable as Data
    }

    nonisolated static func renderPDFDataSync(
        nodes: [RenderNodeInput],
        connectors: [RenderConnectorInput] = [],
        padding: CGFloat = 48.0,
        isDark: Bool = false
    ) -> Data? {
        guard !nodes.isEmpty else { return nil }
        let minX = nodes.map(\.x).min() ?? 0
        let minY = nodes.map(\.y).min() ?? 0
        let maxX = nodes.map { $0.x + $0.w }.max() ?? 400
        let maxY = nodes.map { $0.y + $0.h }.max() ?? 400

        let logicalW = max(240.0, (maxX - minX) + Double(padding) * 2.0)
        let logicalH = max(240.0, (maxY - minY) + Double(padding) * 2.0)
        var mediaBox = CGRect(x: 0, y: 0, width: logicalW, height: logicalH)

        let pdfData = NSMutableData()
        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)
        else { return nil }

        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        ctx.beginPDFPage(nil)
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(logicalH))
        ctx.scaleBy(x: 1.0, y: -1.0)
        drawBoardScene(
            ctx: ctx,
            nodes: nodes,
            connectors: connectors,
            minX: minX,
            minY: minY,
            logicalW: logicalW,
            logicalH: logicalH,
            effectiveScale: 2.0,
            padding: padding,
            isDark: isDark,
            colorSpace: colorSpace
        )
        ctx.restoreGState()
        ctx.endPDFPage()
        ctx.closePDF()
        return pdfData as Data
    }

    private nonisolated static func drawBoardScene(
        ctx: CGContext,
        nodes: [RenderNodeInput],
        connectors: [RenderConnectorInput],
        minX: Double,
        minY: Double,
        logicalW: Double,
        logicalH: Double,
        effectiveScale: Double,
        padding: CGFloat,
        isDark: Bool,
        colorSpace: CGColorSpace
    ) {
        // Background fill
        let bgVal: CGFloat = isDark ? (22.0 / 255.0) : (244.0 / 255.0)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [bgVal, bgVal, bgVal, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 0, width: logicalW, height: logicalH))

        let cornerRadius: CGFloat = 10.0

        func cgColor(hex: String, fallback: [CGFloat], alpha: CGFloat = 1.0) -> CGColor {
            var clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.hasPrefix("#") { clean.removeFirst() }
            guard clean.count == 6, let val = UInt64(clean, radix: 16) else {
                return CGColor(colorSpace: colorSpace, components: [fallback[0], fallback[1], fallback[2], alpha])!
            }
            let r = CGFloat((val >> 16) & 0xFF) / 255.0
            let g = CGFloat((val >> 8) & 0xFF) / 255.0
            let b = CGFloat(val & 0xFF) / 255.0
            return CGColor(colorSpace: colorSpace, components: [r, g, b, alpha])!
        }

        func drawText(_ text: String, in rect: CGRect, font: NSFont, color: NSColor) {
            guard !text.isEmpty else { return }
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byTruncatingTail
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: para,
            ]
            (text as NSString).draw(in: rect, withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()
        }

        for node in nodes {
            let drawX = CGFloat(node.x - minX) + padding
            let drawY = CGFloat(node.y - minY) + padding
            let cardRect = CGRect(x: drawX, y: drawY, width: CGFloat(node.w), height: CGFloat(node.h))
            let cardPath = CGPath(
                roundedRect: cardRect,
                cornerWidth: cornerRadius,
                cornerHeight: cornerRadius,
                transform: nil
            )

            ctx.saveGState()
            if abs(node.rotation) > 0.01 {
                ctx.translateBy(x: cardRect.midX, y: cardRect.midY)
                ctx.rotate(by: CGFloat(node.rotation * .pi / 180.0))
                ctx.translateBy(x: -cardRect.midX, y: -cardRect.midY)
            }

            switch node.kind {
            case .image, .pageExcerpt:
                ctx.saveGState()
                ctx.setShadow(
                    offset: CGSize(width: 0, height: -4),
                    blur: 14,
                    color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.24])
                )
                let fillGray: CGFloat = isDark ? 0.16 : 0.90
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [fillGray, fillGray, fillGray, 1.0])!)
                ctx.addPath(cardPath)
                ctx.fillPath()
                ctx.restoreGState()

                ctx.saveGState()
                ctx.addPath(cardPath)
                ctx.clip()

                let decodeMaxPx = max(256, min(2048, Int(max(node.w, node.h) * effectiveScale * 1.2)))
                if let path = node.imagePath,
                   !ICloudPlatformService.isDataless(path: path),
                   let cg = MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: decodeMaxPx)
                {
                    let imgW = CGFloat(max(1, cg.width))
                    let imgH = CGFloat(max(1, cg.height))
                    let imgAspect = imgW / imgH
                    let rectAspect = cardRect.width / max(1.0, cardRect.height)
                    var destRect = cardRect
                    if imgAspect > rectAspect {
                        let scaledW = cardRect.height * imgAspect
                        destRect = CGRect(
                            x: cardRect.midX - scaledW * 0.5,
                            y: cardRect.minY,
                            width: scaledW,
                            height: cardRect.height
                        )
                    } else {
                        let scaledH = cardRect.width / max(0.01, imgAspect)
                        destRect = CGRect(
                            x: cardRect.minX,
                            y: cardRect.midY - scaledH * 0.5,
                            width: cardRect.width,
                            height: scaledH
                        )
                    }
                    ctx.saveGState()
                    ctx.translateBy(x: 0, y: destRect.minY + destRect.maxY)
                    ctx.scaleBy(x: 1, y: -1)
                    ctx.draw(cg, in: destRect)
                    ctx.restoreGState()
                }

                let trimmedNote = node.note.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedNote.isEmpty {
                    let inset: CGFloat = 8
                    let pillH: CGFloat = 24
                    let pillRect = CGRect(
                        x: cardRect.minX + inset,
                        y: cardRect.maxY - pillH - inset,
                        width: max(40, cardRect.width - inset * 2),
                        height: pillH
                    )
                    let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 7, cornerHeight: 7, transform: nil)
                    ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.06, 0.06, 0.07, 0.78])!)
                    ctx.addPath(pillPath)
                    ctx.fillPath()
                    drawText(trimmedNote, in: pillRect.insetBy(dx: 7, dy: 4), font: .systemFont(ofSize: 11, weight: .medium), color: .white)
                }
                ctx.restoreGState()

                ctx.saveGState()
                let strokeAlpha: CGFloat = isDark ? 0.18 : 0.14
                let strokeVal: CGFloat = isDark ? 1.0 : 0.0
                ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [strokeVal, strokeVal, strokeVal, strokeAlpha])!)
                ctx.setLineWidth(1.0)
                ctx.addPath(cardPath)
                ctx.strokePath()
                ctx.restoreGState()

            case .frame:
                let hex = node.colorHex.isEmpty ? "#BAE6FD" : node.colorHex
                ctx.setFillColor(cgColor(hex: hex, fallback: [0.73, 0.90, 0.99], alpha: 0.16))
                ctx.addPath(cardPath)
                ctx.fillPath()
                ctx.saveGState()
                ctx.setStrokeColor(cgColor(hex: hex, fallback: [0.73, 0.90, 0.99], alpha: 0.65))
                ctx.setLineWidth(1.5)
                ctx.setLineDash(phase: 0, lengths: [6, 4])
                ctx.addPath(cardPath)
                ctx.strokePath()
                ctx.restoreGState()
                drawText(
                    node.title.isEmpty ? TroveL10n.t("moodboard.s2.frame.default_title", fallback: "分组区域") : node.title,
                    in: cardRect.insetBy(dx: 12, dy: 10),
                    font: .systemFont(ofSize: 13, weight: .semibold),
                    color: isDark ? .white : .black
                )

            case .note:
                let hex = node.colorHex.isEmpty ? "#FEF08A" : node.colorHex
                ctx.saveGState()
                ctx.setShadow(
                    offset: CGSize(width: 0, height: -4),
                    blur: 10,
                    color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.20])
                )
                ctx.setFillColor(cgColor(hex: hex, fallback: [0.99, 0.94, 0.54], alpha: 1.0))
                ctx.addPath(cardPath)
                ctx.fillPath()
                ctx.restoreGState()
                drawText(
                    node.title.isEmpty ? TroveL10n.t("moodboard.s2.note.default_title", fallback: "便签") : node.title,
                    in: CGRect(x: cardRect.minX + 12, y: cardRect.minY + 10, width: max(20, cardRect.width - 24), height: 22),
                    font: .systemFont(ofSize: 13, weight: .semibold),
                    color: .black
                )
                drawText(
                    node.note,
                    in: CGRect(x: cardRect.minX + 12, y: cardRect.minY + 34, width: max(20, cardRect.width - 24), height: max(20, cardRect.height - 44)),
                    font: .systemFont(ofSize: 12),
                    color: NSColor.black.withAlphaComponent(0.82)
                )

            case .swatch:
                let cardBg: CGFloat = isDark ? 0.16 : 0.97
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [cardBg, cardBg, cardBg, 1.0])!)
                ctx.addPath(cardPath)
                ctx.fillPath()
                let hexes = node.colorHex
                    .split(separator: ",")
                    .map { String($0).trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                let cols = max(1, hexes.count)
                let swW = (cardRect.width - 20) / CGFloat(cols)
                for (k, hex) in hexes.enumerated() {
                    let sr = CGRect(
                        x: cardRect.minX + 10 + CGFloat(k) * swW,
                        y: cardRect.minY + 28,
                        width: max(8, swW - 4),
                        height: max(20, cardRect.height - 42)
                    )
                    ctx.setFillColor(cgColor(hex: hex, fallback: [0.5, 0.5, 0.5], alpha: 1.0))
                    ctx.fill(sr)
                }
                drawText(
                    node.title.isEmpty ? TroveL10n.t("moodboard.s2.swatch.short_title", fallback: "主色卡") : node.title,
                    in: CGRect(x: cardRect.minX + 10, y: cardRect.minY + 6, width: max(20, cardRect.width - 20), height: 18),
                    font: .systemFont(ofSize: 11, weight: .semibold),
                    color: isDark ? .white : .black
                )
            }

            ctx.restoreGState()
        }

        // Draw curved cubic Bezier connectors with arrowheads on top
        for conn in connectors {
            let p0 = CGPoint(x: CGFloat(conn.fromX - minX) + padding, y: CGFloat(conn.fromY - minY) + padding)
            let p1 = CGPoint(x: CGFloat(conn.toX - minX) + padding, y: CGFloat(conn.toY - minY) + padding)
            let dx = p1.x - p0.x
            let dy = p1.y - p0.y
            let ctrlOffset = max(40.0, min(180.0, hypot(dx, dy) * 0.32))
            let cp1 = CGPoint(x: p0.x + (dx >= 0 ? ctrlOffset : -ctrlOffset), y: p0.y)
            let cp2 = CGPoint(x: p1.x - (dx >= 0 ? ctrlOffset : -ctrlOffset), y: p1.y)

            let strokeCol = cgColor(hex: conn.colorHex, fallback: [0.22, 0.74, 0.97], alpha: 0.88)
            ctx.saveGState()
            ctx.setStrokeColor(strokeCol)
            ctx.setLineWidth(2.2)
            ctx.setLineCap(.round)
            ctx.move(to: p0)
            ctx.addCurve(to: p1, control1: cp1, control2: cp2)
            ctx.strokePath()

            // Arrowhead at p1 oriented along (p1 - cp2)
            let angle = atan2(p1.y - cp2.y, p1.x - cp2.x)
            let headLen: CGFloat = 10.0
            let spread: CGFloat = 0.45
            let a1 = CGPoint(x: p1.x - headLen * cos(angle - spread), y: p1.y - headLen * sin(angle - spread))
            let a2 = CGPoint(x: p1.x - headLen * cos(angle + spread), y: p1.y - headLen * sin(angle + spread))
            ctx.setFillColor(strokeCol)
            ctx.move(to: p1)
            ctx.addLine(to: a1)
            ctx.addLine(to: a2)
            ctx.closePath()
            ctx.fillPath()
            ctx.restoreGState()
        }
    }
}

// MARK: - Moodboard 2.0 Canvas View

enum MoodboardCoordinateSpace {
    static let viewport = "trove.moodboard.viewport"
    static let floatingViewport = "trove.floatingMoodboard.viewport"
}

enum MoodboardDragGeometry {
    static let minScale: Double = 0.25

    /// Converts a pointer translation measured in the unscaled viewport coordinate space
    /// into canvas-space displacement (pre-`scaleEffect`).
    static func canvasDelta(fromViewportTranslation translation: CGSize, canvasScale: CGFloat) -> CGSize {
        let s = max(minScale, Double(canvasScale))
        return CGSize(
            width: Double(translation.width) / s,
            height: Double(translation.height) / s
        )
    }

    /// Converts a resize handle translation measured in the unscaled viewport coordinate space
    /// into the node's local width/height delta, accounting for both canvas zoom and node rotation.
    static func localResizeDelta(
        fromViewportTranslation translation: CGSize,
        canvasScale: CGFloat,
        nodeRotationDegrees: Double
    ) -> CGSize {
        let canvas = canvasDelta(fromViewportTranslation: translation, canvasScale: canvasScale)
        guard abs(nodeRotationDegrees) > 0.001 else { return canvas }
        let rad = -nodeRotationDegrees * .pi / 180.0
        let c = cos(rad)
        let sn = sin(rad)
        return CGSize(
            width: Double(canvas.width) * c - Double(canvas.height) * sn,
            height: Double(canvas.width) * sn + Double(canvas.height) * c
        )
    }
}

private final class MoodboardHostWindowRef {
    weak var window: NSWindow?
}

private final class MoodboardScrollMonitorBox {
    var token: Any?
    func detach() {
        if let token {
            NSEvent.removeMonitor(token)
            self.token = nil
        }
    }
    deinit {
        detach()
    }
}

private struct MoodboardWindowAccessor: NSViewRepresentable {
    let ref: MoodboardHostWindowRef

    final class ProbeView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }

    func makeNSView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.onWindowChange = { win in ref.window = win }
        return v
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.onWindowChange = { win in ref.window = win }
        if nsView.window !== ref.window {
            ref.window = nsView.window
        }
    }
}

struct MoodboardCanvasView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var connectorStore = MoodboardConnectorStore.shared
    @ObservedObject private var privacyVault = PrivacyVaultController.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var hasAmbientAudioDock: Bool = AmbientAudioEngine.shared.currentAssetId != nil

    @ViewState private var canvasOffset: CGSize = .zero
    @ViewState private var dragStartOffset: CGSize = .zero
    @ViewState private var canvasScale: CGFloat = 1.0
    @ViewState private var settledCanvasScale: CGFloat = 1.0
    @ViewState private var scaleBase: CGFloat = 1.0
    @ViewState private var pinchStartOffset: CGSize? = nil
    @ViewState private var viewportSize: CGSize = CGSize(width: 900, height: 640)

    // Pre-sorted node list & pre-resolved image paths (avoids sort + FFI + lstat on every pan/zoom frame)
    private struct BoardCacheKey: Equatable {
        let boardId: String
        let itemCount: Int
        let metaRevision: UInt64
        let libraryPath: String?
        let layoutRevision: UInt64
        let libRev: UInt64
        let vaultStateRevision: UInt64
    }
    @ViewState private var cachedSortedNodes: [MoodboardNode] = []
    @ViewState private var cachedImagePaths: [String: MoodboardResolvedImagePaths] = [:]
    @ViewState private var cachedPathsLibKey: String = ""
    @ViewState private var cachedBoardKey: BoardCacheKey? = nil
    @ViewState private var colorArrangeTask: Task<Void, Never>? = nil
    @ViewState private var semanticWorkbenchTask: Task<Void, Never>? = nil
    @ViewState private var isSemanticWorkbenchBusy: Bool = false
    @ViewState private var isExportingBoard: Bool = false

    // Board management prompts
    @ViewState private var newBoardName: String = ""
    @ViewState private var showNewBoardPrompt: Bool = false
    @ViewState private var renameBoardDraft: String = ""
    @ViewState private var showRenameBoardPrompt: Bool = false
    @ViewState private var showDeleteBoardConfirm: Bool = false

    // Selection, marquee, drag & snap guides
    @ViewState private var selectedNodeIds: Set<String> = []
    @ViewState private var isMarqueeMode: Bool = false
    @ViewState private var isPanningCanvas: Bool = false
    @ViewState private var marqueeOrigin: CGPoint? = nil
    @ViewState private var marqueeCurrent: CGPoint? = nil
    @ViewState private var groupDragDelta: CGSize = .zero
    @ViewState private var activeDraggingNodeId: String? = nil
    @ViewState private var activeDraggingMovingIds: Set<String> = []
    @ViewState private var guideX: Double? = nil
    @ViewState private var guideY: Double? = nil
    @ViewState private var isDropTargeted: Bool = false

    // Editing sticky note / frame
    @ViewState private var editingNodeId: String? = nil
    @ViewState private var editTitleDraft: String = ""
    @ViewState private var editNoteDraft: String = ""
    @ViewState private var editColorHexDraft: String = "#FEF08A"

    // Multi-step local Undo & Redo stacks for Moodboard node/board/connector mutations (⌘Z / ⇧⌘Z)
    private struct MoodboardUndoEntry {
        let boards: [MoodboardDoc]
        let activeBoardId: String?
        let connectorsByBoard: [String: [MoodboardConnector]]
        let label: String
    }
    @ViewState private var undoStack: [MoodboardUndoEntry] = []
    @ViewState private var redoStack: [MoodboardUndoEntry] = []

    // Local key & scroll-wheel monitors for ⌘V/⌘Z/⇧⌘Z/⌘A/⌘D/Arrows/Option-Scroll zoom
    @StateObject private var keyMonitor = TroveLocalKeyMonitor()
    @ViewState private var scrollMonitorBox = MoodboardScrollMonitorBox()
    @ViewState private var hostWindowRef = MoodboardHostWindowRef()

    private var currentLibKey: String {
        appState.libraryPath.isEmpty
            ? "default"
            : TrovePaths.libraryKey(for: URL(fileURLWithPath: appState.libraryPath))
    }

    private var activeBoard: MoodboardDoc {
        let boards = appState.extendedMeta.doc.moodboards
        if let aid = appState.activeMoodboardId,
           let hit = boards.first(where: { $0.id == aid }) {
            return hit
        }
        return boards.first ?? MoodboardDoc(id: "default", name: TroveL10n.t("moodboard.default_name", fallback: "默认情绪板"), items: [])
    }

    private var selectedNodes: [MoodboardNode] {
        activeBoard.items.filter { selectedNodeIds.contains($0.id) }
    }

    var body: some View {
        let board = activeBoard
        let boardCacheKey = BoardCacheKey(
            boardId: board.id,
            itemCount: board.items.count,
            metaRevision: appState.extendedMeta.revision,
            libraryPath: appState.libraryPath,
            layoutRevision: appState.layoutRevision,
            libRev: appState.libHandle?.rev ?? 0,
            vaultStateRevision: privacyVault.stateRevision
        )
        let sortedNodes = (cachedBoardKey == boardCacheKey)
            ? cachedSortedNodes
            : MoodboardNodeCacheBuilder.sortedVisibleNodes(for: board, appState: appState)
        let isWritable = appState.isWritable
        let readOnlyReason = appState.readOnlyReasonMessage

        ZStack(alignment: .top) {
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    // Canvas background
                    Color(nsColor: .underPageBackgroundColor)
                        .overlay(
                            MoodboardDotGrid(scale: canvasScale, offset: canvasOffset)
                                .opacity(0.28)
                                .allowsHitTesting(false)
                        )
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .simultaneousGesture(
                            TapGesture().onEnded {
                                selectedNodeIds.removeAll()
                            }
                        )
                        .gesture(
                            DragGesture(minimumDistance: 2, coordinateSpace: .named(MoodboardCoordinateSpace.viewport))
                                .onChanged { val in
                                    let shiftDown = NSEvent.modifierFlags.contains(.shift)
                                    if marqueeOrigin != nil {
                                        marqueeCurrent = val.location
                                        updateMarqueeSelection(board: board)
                                    } else if isPanningCanvas {
                                        canvasOffset = CGSize(
                                            width: dragStartOffset.width + val.translation.width,
                                            height: dragStartOffset.height + val.translation.height
                                        )
                                    } else if isMarqueeMode || shiftDown {
                                        marqueeOrigin = val.startLocation
                                        marqueeCurrent = val.location
                                        updateMarqueeSelection(board: board)
                                    } else {
                                        isPanningCanvas = true
                                        canvasOffset = CGSize(
                                            width: dragStartOffset.width + val.translation.width,
                                            height: dragStartOffset.height + val.translation.height
                                        )
                                    }
                                }
                                .onEnded { val in
                                    if marqueeOrigin != nil {
                                        marqueeCurrent = val.location
                                        updateMarqueeSelection(board: board)
                                        marqueeOrigin = nil
                                        marqueeCurrent = nil
                                    } else if isPanningCanvas {
                                        let finalOffset = CGSize(
                                            width: dragStartOffset.width + val.translation.width,
                                            height: dragStartOffset.height + val.translation.height
                                        )
                                        canvasOffset = finalOffset
                                        dragStartOffset = finalOffset
                                        isPanningCanvas = false
                                    }
                                }
                        )

                    if board.items.isEmpty {
                        emptyBoardView(board: board, size: geo.size)
                    } else {
                        let boardConnectors = connectorStore.connectors(forBoardId: board.id, libKey: currentLibKey)
                        let nodesById = Dictionary(uniqueKeysWithValues: sortedNodes.map { ($0.id, $0) })

                        ZStack(alignment: .topLeading) {
                            ForEach(sortedNodes) { node in
                                let isSelected = selectedNodeIds.contains(node.id)
                                let isMoving = activeDraggingNodeId != nil && (activeDraggingMovingIds.contains(node.id) || activeDraggingNodeId == node.id)
                                let effectiveDrag = isMoving ? groupDragDelta : .zero

                                MoodboardNodeView(
                                    boardId: board.id,
                                    node: node,
                                    resolutionScale: settledCanvasScale,
                                    resolvedPaths: cachedImagePaths[node.itemId],
                                    isSelected: isSelected,
                                    isWritable: isWritable,
                                    readOnlyReason: readOnlyReason,
                                    externalDragDelta: effectiveDrag,
                                    dragCoordinateSpaceName: MoodboardCoordinateSpace.viewport,
                                    liveScaleProvider: { canvasScale },
                                    onSelect: { toggleMulti in
                                        if toggleMulti {
                                            if selectedNodeIds.contains(node.id) {
                                                selectedNodeIds.remove(node.id)
                                            } else {
                                                selectedNodeIds.insert(node.id)
                                            }
                                        } else if !selectedNodeIds.contains(node.id) {
                                            selectedNodeIds = [node.id]
                                        }
                                    },
                                    onEditText: {
                                        beginEditingNode(node)
                                    },
                                    onOpenLightbox: {
                                        guard !appState.isItemHiddenInLockedVault(itemId: node.itemId) else { return }
                                        if let idx = appState.itemIndex(forItemId: node.itemId) {
                                            appState.openLightbox(itemIdx: idx)
                                        }
                                    },
                                    onDoubleClickImage: {
                                        guard !appState.isItemHiddenInLockedVault(itemId: node.itemId) else { return }
                                        if let idx = appState.itemIndex(forItemId: node.itemId) {
                                            appState.performAssetOpenTrigger(.doubleClick, targetItemIdx: idx)
                                        }
                                    },
                                    onJumpBackToBook: {
                                        guard !appState.isItemHiddenInLockedVault(itemId: node.itemId) else { return }
                                        MoodboardPageExcerptService.jumpBackToBook(node: node, appState: appState)
                                    },
                                    onCopySwatchHex: { hex in
                                        TrovePasteboard.copy(hex)
                                        appState.showToast(TroveL10n.f("moodboard.toast.copied_swatch", fallback: "已复制主色 %@", hex))
                                    },
                                    onDragChanged: { rawDx, rawDy in
                                        handleNodeDragChanged(board: activeBoard, leadNode: node, rawDx: rawDx, rawDy: rawDy)
                                    },
                                    onDragEnded: { rawDx, rawDy in
                                        commitActiveDrag(board: activeBoard, leadNode: node, rawDx: rawDx, rawDy: rawDy)
                                    },
                                    onResizeCommit: { newW, newH in
                                        commitResize(board: activeBoard, nodeId: node.id, newW: newW, newH: newH)
                                    },
                                    onNodeAction: { action in
                                        applyNodeAction(action, to: [node.id], in: activeBoard)
                                    }
                                )
                                .equatable()
                            }

                            // Curved Bezier Node Connectors Overlay
                            if !boardConnectors.isEmpty {
                                ForEach(boardConnectors) { conn in
                                    if let a = nodesById[conn.fromNodeId], let b = nodesById[conn.toNodeId] {
                                        let aOff = (activeDraggingNodeId != nil && activeDraggingMovingIds.contains(a.id)) ? groupDragDelta : .zero
                                        let bOff = (activeDraggingNodeId != nil && activeDraggingMovingIds.contains(b.id)) ? groupDragDelta : .zero
                                        let p0 = CGPoint(x: a.x + a.w * 0.5 + Double(aOff.width), y: a.y + a.h * 0.5 + Double(aOff.height))
                                        let p1 = CGPoint(x: b.x + b.w * 0.5 + Double(bOff.width), y: b.y + b.h * 0.5 + Double(bOff.height))
                                        let dx = p1.x - p0.x
                                        let dy = p1.y - p0.y
                                        let ctrl = max(40.0, min(180.0, hypot(dx, dy) * 0.32))
                                        let cp1 = CGPoint(x: p0.x + (dx >= 0 ? ctrl : -ctrl), y: p0.y)
                                        let cp2 = CGPoint(x: p1.x - (dx >= 0 ? ctrl : -ctrl), y: p1.y)
                                        let lineColor = Self.colorFromHex(conn.colorHex)

                                        Path { path in
                                            path.move(to: p0)
                                            path.addCurve(to: p1, control1: cp1, control2: cp2)
                                        }
                                        .stroke(lineColor.opacity(0.85), style: StrokeStyle(lineWidth: 2.2 / max(0.4, canvasScale), lineCap: .round))
                                        .allowsHitTesting(false)

                                        // Arrowhead at destination center
                                        Path { path in
                                            let angle = atan2(p1.y - cp2.y, p1.x - cp2.x)
                                            let headLen = 10.0 / max(0.5, Double(canvasScale))
                                            let spread = 0.45
                                            path.move(to: p1)
                                            path.addLine(to: CGPoint(x: p1.x - headLen * cos(angle - spread), y: p1.y - headLen * sin(angle - spread)))
                                            path.addLine(to: CGPoint(x: p1.x - headLen * cos(angle + spread), y: p1.y - headLen * sin(angle + spread)))
                                            path.closeSubpath()
                                        }
                                        .fill(lineColor.opacity(0.92))
                                        .allowsHitTesting(false)
                                    }
                                }
                            }

                            // Snap alignment guides (canvas coordinates)
                            if let gx = guideX {
                                Path { p in
                                    p.move(to: CGPoint(x: gx, y: -4000))
                                    p.addLine(to: CGPoint(x: gx, y: 6000))
                                }
                                .stroke(Color.cyan.opacity(0.85), style: StrokeStyle(lineWidth: 1 / max(0.3, canvasScale), dash: [4, 3]))
                                .allowsHitTesting(false)
                            }
                            if let gy = guideY {
                                Path { p in
                                    p.move(to: CGPoint(x: -4000, y: gy))
                                    p.addLine(to: CGPoint(x: 6000, y: gy))
                                }
                                .stroke(Color.cyan.opacity(0.85), style: StrokeStyle(lineWidth: 1 / max(0.3, canvasScale), dash: [4, 3]))
                                .allowsHitTesting(false)
                            }
                        }
                        .scaleEffect(canvasScale, anchor: .topLeading)
                        .offset(canvasOffset)
                    }

                    // Marquee overlay (viewport coordinates)
                    if let rect = currentMarqueeRect {
                        Rectangle()
                            .fill(Color.accentColor.opacity(0.14))
                            .overlay(
                                Rectangle()
                                    .strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 1)
                            )
                            .frame(width: rect.width, height: rect.height)
                            .offset(x: rect.minX, y: rect.minY)
                            .allowsHitTesting(false)
                    }

                    // Drop target highlight ring
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 5]))
                            .padding(12)
                            .allowsHitTesting(false)
                    }
                }
                .coordinateSpace(name: MoodboardCoordinateSpace.viewport)
                .troveMagnifyGesture(
                    simultaneous: true,
                    onChanged: { mag in
                        if pinchStartOffset == nil {
                            pinchStartOffset = canvasOffset
                            scaleBase = canvasScale
                        }
                        let startScale = max(0.25, scaleBase)
                        let startOffset = pinchStartOffset ?? canvasOffset
                        let clamped = min(3.0, max(0.25, startScale * mag))
                        let ratio = clamped / startScale
                        let vx = geo.size.width * 0.5
                        let vy = geo.size.height * 0.5
                        canvasScale = clamped
                        canvasOffset = CGSize(
                            width: vx - (vx - startOffset.width) * ratio,
                            height: vy - (vy - startOffset.height) * ratio
                        )
                    },
                    onEnded: { _ in
                        scaleBase = canvasScale
                        settledCanvasScale = canvasScale
                        dragStartOffset = canvasOffset
                        pinchStartOffset = nil
                    }
                )
                .clipped()
                .onAppear {
                    if geo.size.width > 10 && geo.size.height > 10 {
                        viewportSize = geo.size
                    }
                }
                .troveOnChange(of: geo.size) { _, nextSize in
                    if nextSize.width > 10 && nextSize.height > 10 {
                        viewportSize = nextSize
                    }
                }
                .onDrop(of: [.fileURL, .plainText], isTargeted: $isDropTargeted) { providers in
                    handleDrop(providers: providers, board: board, viewportSize: geo.size)
                }
            }

            // Top Floating Liquid Glass Control Bar
            topToolbar(board: board)
                .padding(.horizontal, 16)
                .padding(.top, 10)

            // Bottom Floating Selection Action Bar (when >= 1 node selected)
            if !selectedNodes.isEmpty {
                VStack {
                    Spacer()
                    selectionHudBar(board: board)
                        .padding(.bottom, hasAmbientAudioDock ? 74 : 16)
                }
                .allowsHitTesting(true)
            }
        }
        .onReceive(
            AmbientAudioEngine.shared.$currentAssetId
                .map { $0 != nil }
                .removeDuplicates()
        ) { hasDock in
            hasAmbientAudioDock = hasDock
        }
        .background(
            MoodboardWindowAccessor(ref: hostWindowRef)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        )
        .onAppear {
            if appState.extendedMeta.doc.moodboards.isEmpty {
                if appState.isWritable {
                    let b = appState.extendedMeta.ensureDefaultMoodboard()
                    appState.activeMoodboardId = b.id
                }
            } else if appState.activeMoodboardId == nil {
                appState.activeMoodboardId = appState.extendedMeta.doc.moodboards.first?.id
            }
            refreshBoardCache(for: boardCacheKey, board: activeBoard)
            installKeyMonitor()
            installScrollWheelMonitor()
        }
        .troveOnChange(of: boardCacheKey) { _, nextKey in
            refreshBoardCache(for: nextKey, board: activeBoard)
        }
        .troveOnChange(of: appState.libraryPath) { _, _ in
            colorArrangeTask?.cancel()
            colorArrangeTask = nil
            semanticWorkbenchTask?.cancel()
            semanticWorkbenchTask = nil
            isSemanticWorkbenchBusy = false
            undoStack.removeAll()
            redoStack.removeAll()
            selectedNodeIds.removeAll()
            cachedImagePaths.removeAll()
            cachedPathsLibKey = ""
            cachedBoardKey = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveMoodboardWillMutateFromFloating)) { note in
            let label = (note.userInfo?["label"] as? String)
                ?? TroveL10n.t("moodboard.undo.floating_edit", fallback: "悬浮参考板编辑")
            pushUndoSnapshot(label: label)
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveMoodboardUndoRequested)) { note in
            if let targetWin = note.object as? NSWindow, let ownWin = hostWindowRef.window, targetWin !== ownWin {
                return
            }
            if !undoStack.isEmpty {
                performLocalUndo()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveMoodboardRedoRequested)) { note in
            if let targetWin = note.object as? NSWindow, let ownWin = hostWindowRef.window, targetWin !== ownWin {
                return
            }
            if !redoStack.isEmpty {
                performLocalRedo()
            }
        }
        .onDisappear {
            colorArrangeTask?.cancel()
            colorArrangeTask = nil
            semanticWorkbenchTask?.cancel()
            semanticWorkbenchTask = nil
            isSemanticWorkbenchBusy = false
            removeKeyMonitor()
            removeScrollWheelMonitor()
        }
        .sheet(isPresented: $showNewBoardPrompt) {
            TextInputSheet(
                title: TroveL10n.t("moodboard.s2.sheet.new_title", fallback: "新建情绪板"),
                placeholder: TroveL10n.t("moodboard.s2.sheet.board_name_ph", fallback: "画板名称"),
                confirmTitle: TroveL10n.t("moodboard.s2.btn.create", fallback: "创建"),
                width: 320,
                allowEmpty: true,
                text: $newBoardName,
                onCancel: { showNewBoardPrompt = false },
                onConfirm: {
                    guard guardWritableForMoodboard() else {
                        showNewBoardPrompt = false
                        return
                    }
                    let trimmed = newBoardName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let nb = MoodboardDoc(
                        id: "mb_\(UUID().uuidString.prefix(8))",
                        name: trimmed.isEmpty ? TroveL10n.t("moodboard.s2.new_board_fallback", fallback: "新情绪板") : trimmed,
                        items: []
                    )
                    pushUndoSnapshot(label: TroveL10n.f("moodboard.s2.undo.create_board", fallback: "新建画板「%@」", nb.name))
                    _ = appState.extendedMeta.upsertMoodboard(nb)
                    appState.activeMoodboardId = nb.id
                    selectedNodeIds.removeAll()
                    showNewBoardPrompt = false
                }
            )
        }
        .sheet(isPresented: $showRenameBoardPrompt) {
            TextInputSheet(
                title: TroveL10n.t("moodboard.s2.sheet.rename_title", fallback: "重命名情绪板"),
                placeholder: TroveL10n.t("moodboard.s2.sheet.rename_ph", fallback: "输入新的画板名称"),
                confirmTitle: TroveL10n.t("moodboard.s2.btn.save", fallback: "保存"),
                width: 320,
                allowEmpty: false,
                text: $renameBoardDraft,
                onCancel: { showRenameBoardPrompt = false },
                onConfirm: {
                    guard guardWritableForMoodboard() else {
                        showRenameBoardPrompt = false
                        return
                    }
                    let trimmed = renameBoardDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    var updated = activeBoard
                    pushUndoSnapshot(label: TroveL10n.t("moodboard.s2.undo.rename_board", fallback: "重命名画板"))
                    updated.name = trimmed
                    _ = appState.extendedMeta.upsertMoodboard(updated)
                    showRenameBoardPrompt = false
                    appState.showToast(TroveL10n.f("moodboard.s2.toast.renamed_board", fallback: "已将画板重命名为「%@」", trimmed))
                }
            )
        }
        .sheet(isPresented: Binding(
            get: { editingNodeId != nil },
            set: { if !$0 { editingNodeId = nil } }
        )) {
            nodeTextEditorSheet(board: activeBoard)
        }
        .alert(TroveL10n.f("moodboard.s2.alert.delete_title", fallback: "删除情绪板「%@」？", activeBoard.name), isPresented: $showDeleteBoardConfirm) {
            Button(TroveL10n.t("moodboard.s2.alert.delete_confirm", fallback: "删除画板"), role: .destructive) {
                deleteCurrentBoard()
            }
            Button(TroveL10n.t("moodboard.s2.btn.cancel", fallback: "取消"), role: .cancel) {}
        } message: {
            Text(TroveL10n.t("moodboard.s2.alert.delete_msg", fallback: "仅删除该画板排布与便签，不会删除资源库中的任何原始素材。"))
        }
    }

    // MARK: - Top Toolbar

    private func topToolbar(board: MoodboardDoc) -> some View {
        HStack(spacing: 8) {
            // Board selector + management menu
            Menu {
                ForEach(appState.extendedMeta.doc.moodboards) { b in
                    Button {
                        appState.activeMoodboardId = b.id
                        selectedNodeIds.removeAll()
                    } label: {
                        HStack {
                            Text("\(b.name) (\(b.items.count))")
                            if b.id == board.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                Divider()
                Button {
                    guard guardWritableForMoodboard() else { return }
                    newBoardName = ""
                    showNewBoardPrompt = true
                } label: {
                    Label(TroveL10n.t("moodboard.s2.menu.new_board", fallback: "新建情绪板…"), systemImage: "plus")
                }
                .disabled(!appState.isWritable)
                Button {
                    guard guardWritableForMoodboard() else { return }
                    renameBoardDraft = board.name
                    showRenameBoardPrompt = true
                } label: {
                    Label(TroveL10n.t("moodboard.s2.menu.rename_board", fallback: "重命名当前画板…"), systemImage: "pencil")
                }
                .disabled(!appState.isWritable)
                Button {
                    duplicateBoard(board)
                } label: {
                    Label(TroveL10n.t("moodboard.s2.menu.duplicate_board", fallback: "复制当前画板"), systemImage: "plus.square.on.square")
                }
                .disabled(!appState.isWritable)
                Divider()
                Button(role: .destructive) {
                    guard guardWritableForMoodboard() else { return }
                    showDeleteBoardConfirm = true
                } label: {
                    Label(TroveL10n.t("moodboard.s2.menu.delete_board", fallback: "删除当前画板…"), systemImage: "trash")
                }
                .disabled(!appState.isWritable)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.3.group")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(board.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text("\(board.items.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .troveGlassCapsule(interactive: true)
            .accessibilityLabel(TroveL10n.f("moodboard.s2.board_menu.a11y", fallback: "切换或管理情绪板，当前为 %@", board.name))

            Spacer(minLength: 8)

            TroveGlassContainer(spacing: 8) {
                HStack(spacing: 8) {
                    // Add & Create Pill
                    HStack(spacing: 3) {
                        let candidateCount = appState.moodboardCandidateSelectionCount
                        Button {
                            guard guardWritableForMoodboard() else { return }
                            pushUndoSnapshot(label: TroveL10n.t("moodboard.s2.undo.add_assets", fallback: "添加素材到画板"))
                            _ = appState.addSelectedToMoodboard(boardId: board.id)
                        } label: {
                            Label(
                                candidateCount > 0
                                    ? TroveL10n.f("moodboard.s2.toolbar.selected_count", fallback: "已选 (%lld)", candidateCount)
                                    : TroveL10n.t("moodboard.s2.toolbar.add_selected", fallback: "添加已选"),
                                systemImage: "plus.rectangle.on.rectangle"
                            )
                            .font(.caption.weight(.medium))
                            .foregroundStyle((appState.canAddSelectionToMoodboard && appState.isWritable) ? Color.accentColor : Color.primary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        .disabled(!appState.isWritable)
                        .opacity(appState.isWritable ? 1.0 : 0.45)
                        .help(
                            !appState.isWritable
                                ? appState.readOnlyReasonMessage
                                : (appState.canAddSelectionToMoodboard
                                    ? TroveL10n.f("moodboard.s2.toolbar.add_selected_help_n", fallback: "将图库中已选中的 %lld 项素材添加到当前画板", candidateCount)
                                    : TroveL10n.t("moodboard.s2.toolbar.add_selected_help_empty", fallback: "先在图库视图选中素材，再添加到情绪板"))
                        )
                        .accessibilityLabel(TroveL10n.t("moodboard.s2.toolbar.add_selected_a11y", fallback: "添加图库中已选素材到情绪板"))

                        Divider().frame(height: 14)

                        Menu {
                            Button {
                                addNoteNode(to: board)
                            } label: {
                                Label(TroveL10n.t("moodboard.s2.insert.note", fallback: "添加便签文字"), systemImage: "note.text")
                            }
                            Button {
                                addFrameNode(to: board)
                            } label: {
                                Label(TroveL10n.t("moodboard.s2.insert.frame", fallback: "添加分组框"), systemImage: "rectangle.dashed")
                            }
                            Button {
                                addDominantSwatchNode(to: board)
                            } label: {
                                Label(TroveL10n.t("moodboard.s2.insert.swatch", fallback: "提取画板主色卡"), systemImage: "paintpalette")
                            }
                            Divider()
                            Button {
                                pasteOntoBoard(board)
                            } label: {
                                Label(TroveL10n.t("moodboard.s2.insert.paste", fallback: "粘贴剪贴板到画板 (⌘V)"), systemImage: "doc.on.clipboard")
                            }
                        } label: {
                            Label(TroveL10n.t("moodboard.s2.toolbar.insert", fallback: "插入"), systemImage: "plus.circle")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .disabled(!appState.isWritable)
                        .opacity(appState.isWritable ? 1.0 : 0.45)
                        .help(appState.isWritable ? TroveL10n.t("moodboard.s2.toolbar.insert_help", fallback: "插入便签、分组框、自动主色卡或粘贴素材") : appState.readOnlyReasonMessage)
                        .accessibilityLabel(TroveL10n.t("moodboard.s2.toolbar.insert_a11y", fallback: "插入情绪板元素"))

                        Divider().frame(height: 14)

                        Button {
                            performLocalUndo()
                        } label: {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle((undoStack.isEmpty || !appState.isWritable) ? Color.secondary.opacity(0.45) : Color.primary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        .disabled(undoStack.isEmpty || !appState.isWritable)
                        .accessibilityLabel(TroveL10n.t("moodboard.undo.a11y", fallback: "撤销画板编辑"))
                        .help(undoStack.last.map { TroveL10n.f("moodboard.undo.help_label", fallback: "撤销：%@ (⌘Z)", $0.label) } ?? TroveL10n.t("moodboard.undo.help", fallback: "撤销画板编辑 (⌘Z)"))

                        Button {
                            performLocalRedo()
                        } label: {
                            Image(systemName: "arrow.uturn.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle((redoStack.isEmpty || !appState.isWritable) ? Color.secondary.opacity(0.45) : Color.primary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        .disabled(redoStack.isEmpty || !appState.isWritable)
                        .accessibilityLabel(TroveL10n.t("moodboard.redo.a11y", fallback: "重做画板编辑"))
                        .help(redoStack.last.map { TroveL10n.f("moodboard.redo.help_label", fallback: "重做：%@ (⇧⌘Z)", $0.label) } ?? TroveL10n.t("moodboard.redo.help", fallback: "重做画板编辑 (⇧⌘Z)"))

                        Divider().frame(height: 14)

                        Button {
                            isMarqueeMode.toggle()
                        } label: {
                            Image(systemName: isMarqueeMode ? "rectangle.dashed.and.paperclip" : "cursorarrow.and.square.on.square.dashed")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(isMarqueeMode ? Color.accentColor : Color.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(
                                    isMarqueeMode ? Color.accentColor.opacity(0.16) : Color.clear,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                        .help(
                            isMarqueeMode
                                ? TroveL10n.t("moodboard.s2.marquee.help_on", fallback: "框选模式已开启（也可随时按住 Shift 框选）")
                                : TroveL10n.t("moodboard.s2.marquee.help_off", fallback: "切换框选多选模式（也可按住 Shift 框选）")
                        )
                        .accessibilityLabel(TroveL10n.t("moodboard.s2.marquee.a11y", fallback: "切换框选多选模式"))

                        Divider().frame(height: 14)

                        Button {
                            arrangeByColorTone(board: board)
                        } label: {
                            Label(TroveL10n.t("moodboard.s2.toolbar.arrange_color", fallback: "按色调"), systemImage: "paintpalette")
                                .font(.caption.weight(.medium))
                                .foregroundStyle((board.items.isEmpty || !appState.isWritable) ? Color.secondary.opacity(0.5) : Color.accentColor)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        .disabled(board.items.isEmpty || !appState.isWritable)
                        .help(appState.isWritable ? TroveL10n.t("moodboard.s2.toolbar.arrange_color_help", fallback: "按色相与明度无重叠自动排布画板图片") : appState.readOnlyReasonMessage)
                        .accessibilityLabel(TroveL10n.t("moodboard.s2.toolbar.arrange_color_a11y", fallback: "按色调自动排布"))

                        Button {
                            clusterBoardBySemantics(board: board)
                        } label: {
                            HStack(spacing: 4) {
                                if isSemanticWorkbenchBusy {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Image(systemName: "sparkles.rectangle.stack")
                                }
                                Text(TroveL10n.t("moodboard.v095.toolbar.semantic_cluster", fallback: "语义聚簇"))
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle((board.items.count < 2 || !appState.isWritable || isSemanticWorkbenchBusy) ? Color.secondary.opacity(0.5) : Color.purple)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        .disabled(board.items.count < 2 || !appState.isWritable || isSemanticWorkbenchBusy)
                        .help(
                            appState.isWritable
                                ? TroveL10n.t("moodboard.v095.toolbar.semantic_cluster_help", fallback: "按 SigLIP 2 视觉语义自动聚簇并生成 Frame 画框（支持 ⌘Z 撤销）")
                                : appState.readOnlyReasonMessage
                        )
                        .accessibilityLabel(TroveL10n.t("moodboard.v095.toolbar.semantic_cluster_a11y", fallback: "SigLIP 2 语义自动聚簇成 Frame"))

                        Button {
                            findSimilarFromBoardCentroid(board: board, selectedOnly: false)
                        } label: {
                            Label(TroveL10n.t("moodboard.v095.toolbar.centroid_search", fallback: "质心反查"), systemImage: "sparkle.magnifyingglass")
                                .font(.caption.weight(.medium))
                                .foregroundStyle((board.items.isEmpty || isSemanticWorkbenchBusy) ? Color.secondary.opacity(0.5) : Color.accentColor)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        .disabled(board.items.isEmpty || isSemanticWorkbenchBusy)
                        .help(TroveL10n.t("moodboard.v095.toolbar.centroid_search_help", fallback: "以当前画板视觉质心反查全库相似素材"))
                        .accessibilityLabel(TroveL10n.t("moodboard.v095.toolbar.centroid_search_a11y", fallback: "以画板质心反查全库同类"))

                        Divider().frame(height: 14)

                        Menu {
                            Button {
                                exportBoardAsPNG(board: board)
                            } label: {
                                Label(TroveL10n.t("moodboard.export.png", fallback: "导出高清 PNG (2×)…"), systemImage: "photo")
                            }
                            Button {
                                exportBoardAsPDF(board: board)
                            } label: {
                                Label(TroveL10n.t("moodboard.export.pdf", fallback: "导出 PDF 画板…"), systemImage: "doc.richtext")
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if isExportingBoard {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Image(systemName: "square.and.arrow.up")
                                }
                                Text(isExportingBoard
                                    ? TroveL10n.t("moodboard.export.working", fallback: "导出中…")
                                    : TroveL10n.t("moodboard.export.menu", fallback: "导出"))
                            }
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .disabled(board.items.isEmpty || isExportingBoard)
                        .help(TroveL10n.t("moodboard.export.help", fallback: "后台导出当前情绪板为高清 Display P3 PNG 或 PDF"))
                        .accessibilityLabel(TroveL10n.t("moodboard.export.a11y", fallback: "导出情绪板"))

                        Divider().frame(height: 14)

                        Button {
                            appState.toggleFloatingMoodboard(boardId: board.id)
                        } label: {
                            Label(TroveL10n.t("moodboard.s2.toolbar.floating_pin", fallback: "悬浮置顶"), systemImage: "pin")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("moodboard.s2.toolbar.floating_pin_help", fallback: "在无边框置顶参考板中打开当前画板 (⌥⌘P)"))
                        .accessibilityLabel(TroveL10n.t("moodboard.s2.toolbar.floating_pin_a11y", fallback: "打开悬浮置顶参考板"))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .troveGlassCapsule(interactive: true)

                    // Zoom Pill
                    HStack(spacing: 2) {
                        Button {
                            zoomCanvasAroundViewportCenter(to: canvasScale / 1.2, animated: true)
                        } label: {
                            Image(systemName: "minus.magnifyingglass")
                                .font(.caption)
                                .frame(width: 24, height: 22)
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("moodboard.s2.zoom.out", fallback: "缩小画布"))
                        .accessibilityLabel(TroveL10n.t("moodboard.s2.zoom.out", fallback: "缩小画布"))

                        Button {
                            troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.22)) {
                                canvasScale = 1.0
                                scaleBase = 1.0
                                settledCanvasScale = 1.0
                                canvasOffset = .zero
                                dragStartOffset = .zero
                            }
                        } label: {
                            Text("\(Int((canvasScale * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .frame(minWidth: 38, minHeight: 22)
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("moodboard.s2.zoom.reset_help", fallback: "重置视图 (100%)"))
                        .accessibilityLabel(TroveL10n.f("moodboard.s2.zoom.reset_a11y", fallback: "重置画布缩放，当前 %lld%%", Int((canvasScale * 100).rounded())))

                        Button {
                            zoomCanvasAroundViewportCenter(to: canvasScale * 1.2, animated: true)
                        } label: {
                            Image(systemName: "plus.magnifyingglass")
                                .font(.caption)
                                .frame(width: 24, height: 22)
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("moodboard.s2.zoom.in", fallback: "放大画布"))
                        .accessibilityLabel(TroveL10n.t("moodboard.s2.zoom.in", fallback: "放大画布"))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .troveGlassCapsule(interactive: true)
                }
            }
        }
    }

    // MARK: - Selection HUD Bar

    private func selectionHudBar(board: MoodboardDoc) -> some View {
        let sel = selectedNodes
        let selIds = Array(selectedNodeIds)
        let allLocked = sel.allSatisfy(\.locked)
        let allAspectLocked = sel.allSatisfy(\.aspectLocked)

        return HStack(spacing: 6) {
            Text(TroveL10n.f("moodboard.s2.hud.selected_count", fallback: "已选 %lld 项", sel.count))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)

            Divider().frame(height: 14)

            Button {
                applyNodeAction(.rotate(-15), to: selIds, in: board)
            } label: {
                Image(systemName: "rotate.left")
                    .font(.caption)
                    .frame(width: 24, height: 22)
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("moodboard.s2.action.rotate_left", fallback: "左旋 15°"))
            .accessibilityLabel(TroveL10n.t("moodboard.s2.action.rotate_left_a11y", fallback: "左旋 15 度"))

            Button {
                applyNodeAction(.rotate(15), to: selIds, in: board)
            } label: {
                Image(systemName: "rotate.right")
                    .font(.caption)
                    .frame(width: 24, height: 22)
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("moodboard.s2.action.rotate_right", fallback: "右旋 15°"))
            .accessibilityLabel(TroveL10n.t("moodboard.s2.action.rotate_right_a11y", fallback: "右旋 15 度"))

            if sel.contains(where: { abs($0.rotation) > 0.1 }) {
                Button {
                    applyNodeAction(.resetRotation, to: selIds, in: board)
                } label: {
                    Text("0°")
                        .font(.caption2.monospacedDigit())
                        .padding(.horizontal, 5)
                        .frame(height: 22)
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("moodboard.s2.action.reset_rotation_help", fallback: "归零旋转角度"))
            }

            Divider().frame(height: 14)

            Button {
                applyNodeAction(.toggleAspectLock, to: selIds, in: board)
            } label: {
                Image(systemName: allAspectLocked ? "aspectratio.fill" : "aspectratio")
                    .font(.caption)
                    .foregroundStyle(allAspectLocked ? Color.accentColor : Color.secondary)
                    .frame(width: 24, height: 22)
            }
            .buttonStyle(.plain)
            .help(
                allAspectLocked
                    ? TroveL10n.t("moodboard.s2.hud.aspect_lock_on", fallback: "缩放等比锁定：开")
                    : TroveL10n.t("moodboard.s2.hud.aspect_lock_off", fallback: "缩放等比锁定：关（自由拉伸）")
            )
            .accessibilityLabel(TroveL10n.t("moodboard.s2.hud.aspect_lock_a11y", fallback: "切换等比缩放锁定"))

            Button {
                applyNodeAction(.toggleLock, to: selIds, in: board)
            } label: {
                Image(systemName: allLocked ? "lock.fill" : "lock.open")
                    .font(.caption)
                    .foregroundStyle(allLocked ? Color.orange : Color.secondary)
                    .frame(width: 24, height: 22)
            }
            .buttonStyle(.plain)
            .help(
                allLocked
                    ? TroveL10n.t("moodboard.s2.hud.unlock_pos", fallback: "解锁位置")
                    : TroveL10n.t("moodboard.s2.hud.lock_pos", fallback: "锁定位置")
            )
            .accessibilityLabel(
                allLocked
                    ? TroveL10n.t("moodboard.s2.hud.unlock_node", fallback: "解锁节点")
                    : TroveL10n.t("moodboard.s2.hud.lock_node", fallback: "锁定节点")
            )

            Button {
                applyNodeAction(.bringToFront, to: selIds, in: board)
            } label: {
                Image(systemName: "square.3.layers.3d.top.filled")
                    .font(.caption)
                    .frame(width: 24, height: 22)
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("moodboard.s2.action.bring_front", fallback: "置于顶层"))
            .accessibilityLabel(TroveL10n.t("moodboard.s2.action.bring_front", fallback: "置于顶层"))

            Button {
                applyNodeAction(.sendToBack, to: selIds, in: board)
            } label: {
                Image(systemName: "square.3.layers.3d.bottom.filled")
                    .font(.caption)
                    .frame(width: 24, height: 22)
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("moodboard.s2.action.send_back", fallback: "置于底层"))
            .accessibilityLabel(TroveL10n.t("moodboard.s2.action.send_back", fallback: "置于底层"))

            if sel.count == 2 {
                let firstId = sel[0].id
                let secondId = sel[1].id
                let isConnected = connectorStore.hasConnector(between: firstId, and: secondId, boardId: board.id, libKey: currentLibKey)
                Divider().frame(height: 14)

                Button {
                    toggleConnectorBetweenSelected(board: board, fromId: firstId, toId: secondId)
                } label: {
                    Label(
                        isConnected
                            ? TroveL10n.t("moodboard.connector.disconnect", fallback: "断开连线")
                            : TroveL10n.t("moodboard.connector.connect", fallback: "连线"),
                        systemImage: isConnected ? "link.badge.minus" : "arrow.triangle.branch"
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isConnected ? Color.orange : Color.cyan)
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                }
                .buttonStyle(.plain)
                .help(isConnected
                    ? TroveL10n.t("moodboard.connector.disconnect_help", fallback: "断开这两个节点之间的连线")
                    : TroveL10n.t("moodboard.connector.connect_help", fallback: "在所选两个节点间建立带箭头连线"))
            }

            if sel.count >= 2 {
                Divider().frame(height: 14)

                Button {
                    alignSelectedNodes(in: board, mode: .left)
                } label: {
                    Image(systemName: "align.horizontal.left")
                        .font(.caption)
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("moodboard.s2.align.left", fallback: "左对齐"))
                .accessibilityLabel(TroveL10n.t("moodboard.s2.align.left_a11y", fallback: "所选节点左对齐"))

                Button {
                    alignSelectedNodes(in: board, mode: .top)
                } label: {
                    Image(systemName: "align.vertical.top")
                        .font(.caption)
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("moodboard.s2.align.top", fallback: "顶对齐"))
                .accessibilityLabel(TroveL10n.t("moodboard.s2.align.top_a11y", fallback: "所选节点顶对齐"))

                if sel.count >= 3 {
                    Button {
                        alignSelectedNodes(in: board, mode: .distributeX)
                    } label: {
                        Image(systemName: "distribute.horizontal.center")
                            .font(.caption)
                            .frame(width: 24, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("moodboard.s2.align.distribute_h", fallback: "水平均匀分布"))
                    .accessibilityLabel(TroveL10n.t("moodboard.s2.align.distribute_h", fallback: "水平均匀分布"))
                }
            }

            if sel.contains(where: { !$0.itemId.isEmpty && ($0.kind == .image || $0.kind == .pageExcerpt) }) {
                Divider().frame(height: 14)

                Button {
                    findSimilarFromBoardCentroid(board: board, selectedOnly: true)
                } label: {
                    Label(TroveL10n.t("moodboard.v095.hud.centroid_similar", fallback: "选区反查同类"), systemImage: "sparkle.magnifyingglass")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .frame(height: 22)
                }
                .buttonStyle(.plain)
                .disabled(isSemanticWorkbenchBusy)
                .help(TroveL10n.t("moodboard.v095.hud.centroid_similar_help", fallback: "以当前框选素材的视觉质心反查全库同类素材"))
                .accessibilityLabel(TroveL10n.t("moodboard.v095.hud.centroid_similar_a11y", fallback: "以框选区质心反查全库同类"))
            }

            Divider().frame(height: 14)

            Button(role: .destructive) {
                applyNodeAction(.remove, to: selIds, in: board)
            } label: {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(width: 24, height: 22)
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("moodboard.s2.hud.remove_help", fallback: "从画板移除选中项 (⌫)"))
            .accessibilityLabel(TroveL10n.t("moodboard.s2.hud.remove_a11y", fallback: "从画板移除选中元素"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .troveGlassCapsule(interactive: true)
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
    }

    // MARK: - Empty State

    private func emptyBoardView(board: MoodboardDoc, size: CGSize) -> some View {
        let candidateCount = appState.moodboardCandidateSelectionCount
        return TroveEmptyStateView {
            Label(TroveL10n.t("moodboard.s2.empty.title", fallback: "情绪板暂无素材"), systemImage: "rectangle.3.group")
        } description: {
            Text(TroveL10n.t("moodboard.s2.empty.desc", fallback: "拖入 Finder 文件、按 ⌘V 粘贴已复制素材、插入便签与分组框，或在图库选中后点按「添加已选」。"))
        } actions: {
            HStack(spacing: 10) {
                Button {
                    guard guardWritableForMoodboard() else { return }
                    pushUndoSnapshot(label: TroveL10n.t("moodboard.s2.undo.add_assets", fallback: "添加素材到画板"))
                    _ = appState.addSelectedToMoodboard(boardId: board.id)
                } label: {
                    Label(
                        candidateCount > 0
                            ? TroveL10n.f("moodboard.s2.empty.add_selected_n", fallback: "添加已选素材 (%lld)", candidateCount)
                            : TroveL10n.t("moodboard.s2.empty.add_selected", fallback: "添加已选素材"),
                        systemImage: "plus.rectangle.on.rectangle"
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(!appState.canAddSelectionToMoodboard || !appState.isWritable)
                .help(appState.isWritable ? TroveL10n.t("moodboard.s2.empty.add_selected_help", fallback: "将图库中已选素材添加到情绪板") : appState.readOnlyReasonMessage)

                Button {
                    addNoteNode(to: board)
                } label: {
                    Label(TroveL10n.t("moodboard.s2.btn.new_note", fallback: "新建便签"), systemImage: "note.text")
                }
                .buttonStyle(.bordered)
                .disabled(!appState.isWritable)
                .help(appState.isWritable ? TroveL10n.t("moodboard.s2.btn.new_note", fallback: "新建便签") : appState.readOnlyReasonMessage)

                Button {
                    appState.toggleFloatingMoodboard(boardId: board.id)
                } label: {
                    Label(TroveL10n.t("moodboard.s2.btn.floating_board", fallback: "悬浮参考板"), systemImage: "pin")
                }
                .buttonStyle(.bordered)
                .help(TroveL10n.t("moodboard.s2.btn.floating_board_help", fallback: "在置顶透明参考板中打开 (⌥⌘P)"))
            }
        }
        .frame(width: size.width, height: size.height)
    }

    // MARK: - Note / Frame Editor Sheet

    private func nodeTextEditorSheet(board: MoodboardDoc) -> some View {
        let palette: [(String, String)] = [
            ("#FEF08A", TroveL10n.t("moodboard.s2.color.warm_yellow", fallback: "暖黄")),
            ("#BBF7D0", TroveL10n.t("moodboard.s2.color.mint", fallback: "薄荷")),
            ("#BAE6FD", TroveL10n.t("moodboard.s2.color.sky_blue", fallback: "天蓝")),
            ("#E9D5FF", TroveL10n.t("moodboard.s2.color.lavender", fallback: "淡紫")),
            ("#FECDD3", TroveL10n.t("moodboard.s2.color.sakura_pink", fallback: "樱粉")),
            ("#E5E7EB", TroveL10n.t("moodboard.s2.color.light_gray", fallback: "浅灰")),
        ]
        return VStack(alignment: .leading, spacing: 14) {
            Text(TroveL10n.t("moodboard.s2.editor.title", fallback: "编辑节点内容"))
                .font(.headline)

            TextField(TroveL10n.t("moodboard.s2.editor.title_ph", fallback: "标题（可选）"), text: $editTitleDraft)
                .textFieldStyle(.roundedBorder)

            TextEditor(text: $editNoteDraft)
                .font(.body)
                .frame(height: 110)
                .padding(4)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.7))

            HStack(spacing: 8) {
                Text(TroveL10n.t("moodboard.s2.editor.swatch_label", fallback: "色卡"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(palette, id: \.0) { hex, label in
                    Button {
                        editColorHexDraft = hex
                    } label: {
                        Circle()
                            .fill(Self.colorFromHex(hex))
                            .frame(width: 20, height: 20)
                            .overlay(
                                Circle()
                                    .strokeBorder(
                                        editColorHexDraft.uppercased() == hex ? Color.accentColor : Color.primary.opacity(0.25),
                                        lineWidth: editColorHexDraft.uppercased() == hex ? 2.2 : 0.8
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .help(label)
                }
            }

            HStack {
                Spacer()
                Button(TroveL10n.t("moodboard.s2.btn.cancel", fallback: "取消")) { editingNodeId = nil }
                Button(TroveL10n.t("moodboard.s2.btn.save", fallback: "保存")) {
                    guard guardWritableForMoodboard() else {
                        editingNodeId = nil
                        return
                    }
                    guard let nid = editingNodeId else { return }
                    var updated = board
                    if let idx = updated.items.firstIndex(where: { $0.id == nid }) {
                        pushUndoSnapshot(label: TroveL10n.t("moodboard.s2.editor.title", fallback: "编辑节点内容"))
                        updated.items[idx].title = editTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        updated.items[idx].note = editNoteDraft
                        updated.items[idx].colorHex = editColorHexDraft
                        _ = appState.extendedMeta.upsertMoodboard(updated)
                    }
                    editingNodeId = nil
                }
                .buttonStyle(.borderedProminent)
                .disabled(!appState.isWritable)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    // MARK: - Write Guard, Local Undo & Viewport Zoom Helpers

    private func guardWritableForMoodboard() -> Bool {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return false
        }
        return true
    }

    private func pushUndoSnapshot(label: String) {
        let entry = MoodboardUndoEntry(
            boards: appState.extendedMeta.doc.moodboards,
            activeBoardId: appState.activeMoodboardId,
            connectorsByBoard: connectorStore.snapshot(forLibKey: currentLibKey),
            label: label
        )
        undoStack.append(entry)
        redoStack.removeAll()
        if undoStack.count > 40 {
            undoStack.removeFirst(undoStack.count - 40)
        }
    }

    private func applySnapshot(_ snap: MoodboardUndoEntry) {
        let currentIds = Set(appState.extendedMeta.doc.moodboards.map(\.id))
        let targetIds = Set(snap.boards.map(\.id))
        for b in snap.boards {
            _ = appState.extendedMeta.upsertMoodboard(b)
        }
        for obsoleteId in currentIds.subtracting(targetIds) {
            _ = appState.extendedMeta.deleteMoodboard(id: obsoleteId)
        }
        connectorStore.restoreSnapshot(snap.connectorsByBoard, forLibKey: currentLibKey)
        let nextActiveId = snap.activeBoardId ?? snap.boards.first?.id
        appState.activeMoodboardId = nextActiveId
        if let fId = FloatingMoodboardController.shared.selectedBoardId, !targetIds.contains(fId) {
            FloatingMoodboardController.shared.selectedBoardId = nextActiveId
        }
        let survivingNodeIds = Set(activeBoard.items.map(\.id))
        selectedNodeIds = selectedNodeIds.intersection(survivingNodeIds)
    }

    private func performLocalUndo() {
        guard guardWritableForMoodboard() else { return }
        guard let snap = undoStack.popLast() else { return }
        let redoEntry = MoodboardUndoEntry(
            boards: appState.extendedMeta.doc.moodboards,
            activeBoardId: appState.activeMoodboardId,
            connectorsByBoard: connectorStore.snapshot(forLibKey: currentLibKey),
            label: snap.label
        )
        redoStack.append(redoEntry)
        if redoStack.count > 40 {
            redoStack.removeFirst(redoStack.count - 40)
        }
        applySnapshot(snap)
        appState.showToast(TroveL10n.f("moodboard.toast.undone", fallback: "已撤销：%@", snap.label))
    }

    private func performLocalRedo() {
        guard guardWritableForMoodboard() else { return }
        guard let snap = redoStack.popLast() else { return }
        let undoEntry = MoodboardUndoEntry(
            boards: appState.extendedMeta.doc.moodboards,
            activeBoardId: appState.activeMoodboardId,
            connectorsByBoard: connectorStore.snapshot(forLibKey: currentLibKey),
            label: snap.label
        )
        undoStack.append(undoEntry)
        if undoStack.count > 40 {
            undoStack.removeFirst(undoStack.count - 40)
        }
        applySnapshot(snap)
        appState.showToast(TroveL10n.f("moodboard.toast.redone", fallback: "已重做：%@", snap.label))
    }

    private func toggleConnectorBetweenSelected(board: MoodboardDoc, fromId: String, toId: String) {
        guard guardWritableForMoodboard() else { return }
        let already = connectorStore.hasConnector(between: fromId, and: toId, boardId: board.id, libKey: currentLibKey)
        pushUndoSnapshot(label: already
            ? TroveL10n.t("moodboard.connector.disconnect", fallback: "断开连线")
            : TroveL10n.t("moodboard.connector.connect", fallback: "连线"))
        let created = connectorStore.toggleConnector(from: fromId, to: toId, boardId: board.id, libKey: currentLibKey)
        appState.showToast(created
            ? TroveL10n.t("moodboard.toast.connected", fallback: "已建立节点连线")
            : TroveL10n.t("moodboard.toast.disconnected", fallback: "已断开节点连线"))
    }

    private func refreshBoardCache(for key: BoardCacheKey, board: MoodboardDoc) {
        let sorted = MoodboardNodeCacheBuilder.sortedVisibleNodes(for: board, appState: appState)
        let libKey = "\(key.libraryPath ?? "")|\(key.layoutRevision)|\(key.libRev)|\(key.vaultStateRevision)"
        let existing = (libKey == cachedPathsLibKey) ? cachedImagePaths : [:]
        cachedSortedNodes = sorted
        cachedImagePaths = MoodboardNodeCacheBuilder.resolveImagePaths(
            for: sorted,
            appState: appState,
            reusing: existing
        )
        cachedPathsLibKey = libKey
        cachedBoardKey = key
    }

    private func zoomCanvasAroundViewportCenter(to targetScale: CGFloat, animated: Bool) {
        let clamped = min(3.0, max(0.25, targetScale))
        let oldScale = max(0.25, canvasScale)
        let ratio = clamped / oldScale
        let vx = viewportSize.width * 0.5
        let vy = viewportSize.height * 0.5
        let nextOffset = CGSize(
            width: vx - (vx - canvasOffset.width) * ratio,
            height: vy - (vy - canvasOffset.height) * ratio
        )
        let apply = {
            canvasScale = clamped
            scaleBase = clamped
            settledCanvasScale = clamped
            canvasOffset = nextOffset
            dragStartOffset = nextOffset
        }
        if animated {
            troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .easeOut(duration: 0.15)) {
                apply()
            }
        } else {
            apply()
        }
    }

    // MARK: - Board CRUD & Extra Node Creation

    private func duplicateBoard(_ board: MoodboardDoc) {
        guard guardWritableForMoodboard() else { return }
        pushUndoSnapshot(label: TroveL10n.t("moodboard.undo.duplicate_board", fallback: "复制画板"))
        var idMap: [String: String] = [:]
        let copiedNodes = board.items.map { n -> MoodboardNode in
            var copy = n
            let newId = "n_\(UUID().uuidString.prefix(8))"
            idMap[n.id] = newId
            copy.id = newId
            return copy
        }
        let nb = MoodboardDoc(
            id: "mb_\(UUID().uuidString.prefix(8))",
            name: TroveL10n.f("moodboard.s2.board_copy_name", fallback: "%@ 副本", board.name),
            items: copiedNodes
        )
        _ = appState.extendedMeta.upsertMoodboard(nb)
        connectorStore.copyConnectors(from: board.id, to: nb.id, idMap: idMap, libKey: currentLibKey)
        appState.activeMoodboardId = nb.id
        selectedNodeIds.removeAll()
        appState.showToast(TroveL10n.f("moodboard.toast.duplicated_board", fallback: "已复制情绪板「%@」", nb.name))
    }

    private func deleteCurrentBoard() {
        guard guardWritableForMoodboard() else { return }
        let deleting = activeBoard
        pushUndoSnapshot(label: TroveL10n.f("moodboard.s2.undo.delete_board", fallback: "删除画板「%@」", deleting.name))
        _ = appState.extendedMeta.deleteMoodboard(id: deleting.id)
        selectedNodeIds.removeAll()
        let nextBoardId: String
        if let first = appState.extendedMeta.doc.moodboards.first {
            nextBoardId = first.id
        } else {
            let fresh = appState.extendedMeta.ensureDefaultMoodboard()
            nextBoardId = fresh.id
        }
        appState.activeMoodboardId = nextBoardId
        if FloatingMoodboardController.shared.selectedBoardId == deleting.id {
            FloatingMoodboardController.shared.selectedBoardId = nextBoardId
        }
        appState.showToast(TroveL10n.f("moodboard.s2.toast.deleted_board", fallback: "已删除情绪板「%@」", deleting.name))
    }

    private func viewportCanvasCenter() -> CGPoint {
        let s = max(0.25, Double(canvasScale))
        return CGPoint(
            x: (Double(viewportSize.width) * 0.5 - Double(canvasOffset.width)) / s - 110.0,
            y: (Double(viewportSize.height) * 0.5 - Double(canvasOffset.height)) / s - 80.0
        )
    }

    private func addNoteNode(to board: MoodboardDoc) {
        guard guardWritableForMoodboard() else { return }
        pushUndoSnapshot(label: TroveL10n.t("moodboard.s2.btn.new_note", fallback: "新建便签"))
        var updated = board
        let center = viewportCanvasCenter()
        let maxZ = (updated.items.map(\.zIndex).max() ?? 0) + 1
        let node = MoodboardNode(
            id: "n_\(UUID().uuidString.prefix(8))",
            itemId: "",
            x: Double(center.x) + Double((updated.items.count % 4) * 18),
            y: Double(center.y) + Double((updated.items.count % 4) * 18),
            w: 220,
            h: 160,
            zIndex: maxZ,
            note: TroveL10n.t("moodboard.s2.note.initial_body", fallback: "双击编辑灵感笔记…"),
            kind: .note,
            aspectLocked: false,
            colorHex: "#FEF08A",
            title: TroveL10n.t("moodboard.s2.note.initial_title", fallback: "灵感便签")
        )
        updated.items.append(node)
        _ = appState.extendedMeta.upsertMoodboard(updated)
        selectedNodeIds = [node.id]
        beginEditingNode(node)
    }

    private func addFrameNode(to board: MoodboardDoc) {
        guard guardWritableForMoodboard() else { return }
        pushUndoSnapshot(label: TroveL10n.t("moodboard.s2.undo.add_frame", fallback: "添加分组框"))
        var updated = board
        let center = viewportCanvasCenter()
        let minZ = (updated.items.map(\.zIndex).min() ?? 0) - 1
        let node = MoodboardNode(
            id: "n_\(UUID().uuidString.prefix(8))",
            itemId: "",
            x: Double(center.x) - 40,
            y: Double(center.y) - 30,
            w: 440,
            h: 320,
            zIndex: minZ,
            note: "",
            kind: .frame,
            aspectLocked: false,
            colorHex: "#BAE6FD",
            title: TroveL10n.t("moodboard.s2.frame.default_title", fallback: "分组区域")
        )
        updated.items.append(node)
        _ = appState.extendedMeta.upsertMoodboard(updated)
        selectedNodeIds = [node.id]
        appState.showToast(TroveL10n.t("moodboard.s2.toast.added_frame", fallback: "已添加分组框（双击标题可编辑）"))
    }

    private func addDominantSwatchNode(to board: MoodboardDoc) {
        guard guardWritableForMoodboard() else { return }
        guard let lib = appState.libHandle else { return }
        var hexCounts: [String: Int] = [:]
        var orderedHexes: [String] = []
        for node in board.items where node.kind == .image && !node.itemId.isEmpty {
            guard let itemIdx = appState.itemIndex(forItemId: node.itemId),
                  let detail = lib.itemDetailDict(itemIdx: itemIdx),
                  let pals = detail["palettes"] as? [[String: Any]] else { continue }
            for pal in pals.prefix(3) {
                if let arr = pal["color"] as? [Any], arr.count >= 3,
                   let r = (arr[0] as? NSNumber)?.intValue,
                   let g = (arr[1] as? NSNumber)?.intValue,
                   let b = (arr[2] as? NSNumber)?.intValue
                {
                    let hex = String(format: "#%02X%02X%02X", max(0, min(255, r)), max(0, min(255, g)), max(0, min(255, b)))
                    if hexCounts[hex] == nil {
                        orderedHexes.append(hex)
                    }
                    hexCounts[hex, default: 0] += 1
                }
            }
        }
        let topHexes = orderedHexes
            .sorted { (hexCounts[$0] ?? 0) > (hexCounts[$1] ?? 0) }
            .prefix(6)
        guard !topHexes.isEmpty else {
            appState.showToast(TroveL10n.t("moodboard.s2.toast.no_palette", fallback: "当前画板暂无含主色数据的图片素材，无法提取主色卡"), severity: .info)
            return
        }
        let paletteList = Array(topHexes)

        pushUndoSnapshot(label: TroveL10n.t("moodboard.s2.undo.extract_swatch", fallback: "提取主色卡"))
        var updated = board
        let center = viewportCanvasCenter()
        let maxZ = (updated.items.map(\.zIndex).max() ?? 0) + 1
        let node = MoodboardNode(
            id: "n_\(UUID().uuidString.prefix(8))",
            itemId: "",
            x: Double(center.x),
            y: Double(center.y),
            w: 320,
            h: 108,
            zIndex: maxZ,
            note: paletteList.joined(separator: "  "),
            kind: .swatch,
            aspectLocked: false,
            colorHex: paletteList.joined(separator: ","),
            title: TroveL10n.t("moodboard.s2.swatch.board_title", fallback: "画板主色卡")
        )
        updated.items.append(node)
        _ = appState.extendedMeta.upsertMoodboard(updated)
        selectedNodeIds = [node.id]
        appState.showToast(TroveL10n.f("moodboard.s2.toast.extracted_swatch", fallback: "已提取 %lld 个主色生成色卡（点击色块可复制 HEX）", paletteList.count))
    }

    private func beginEditingNode(_ node: MoodboardNode) {
        guard guardWritableForMoodboard() else { return }
        editingNodeId = node.id
        editTitleDraft = node.title
        editNoteDraft = node.note
        editColorHexDraft = node.colorHex.isEmpty ? "#FEF08A" : node.colorHex
    }

    // MARK: - Marquee, Snap Drag & Alignment

    private var currentMarqueeRect: CGRect? {
        guard let a = marqueeOrigin, let b = marqueeCurrent else { return nil }
        return CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        )
    }

    private func updateMarqueeSelection(board: MoodboardDoc) {
        guard let viewRect = currentMarqueeRect else { return }
        let s = max(0.25, Double(canvasScale))
        let canvasRect = CGRect(
            x: (Double(viewRect.minX) - Double(canvasOffset.width)) / s,
            y: (Double(viewRect.minY) - Double(canvasOffset.height)) / s,
            width: Double(viewRect.width) / s,
            height: Double(viewRect.height) / s
        )
        var hits: Set<String> = []
        for n in board.items where !n.locked {
            let nr = CGRect(x: n.x, y: n.y, width: n.w, height: n.h)
            if canvasRect.intersects(nr) {
                hits.insert(n.id)
            }
        }
        selectedNodeIds = hits
    }

    private func snappedDragResult(
        board: MoodboardDoc,
        leadNode: MoodboardNode,
        movingSet: Set<String>,
        rawDx: Double,
        rawDy: Double
    ) -> (dx: Double, dy: Double, guideX: Double?, guideY: Double?) {
        let others = board.items.filter { !movingSet.contains($0.id) }
        let snapTol = 6.0 / max(0.4, Double(canvasScale))

        var dx = rawDx
        var dy = rawDy
        var hitX: Double? = nil
        var hitY: Double? = nil

        let candX = leadNode.x + dx
        let candMidX = candX + leadNode.w * 0.5
        let candMaxX = candX + leadNode.w

        let candY = leadNode.y + dy
        let candMidY = candY + leadNode.h * 0.5
        let candMaxY = candY + leadNode.h

        var bestDxDist = snapTol
        var bestDyDist = snapTol

        for other in others {
            let oxs = [other.x, other.x + other.w * 0.5, other.x + other.w]
            let cxs = [candX, candMidX, candMaxX]
            for ox in oxs {
                for cx in cxs {
                    let d = abs(ox - cx)
                    if d < bestDxDist {
                        bestDxDist = d
                        dx = rawDx + (ox - cx)
                        hitX = ox
                    }
                }
            }

            let oys = [other.y, other.y + other.h * 0.5, other.y + other.h]
            let cys = [candY, candMidY, candMaxY]
            for oy in oys {
                for cy in cys {
                    let d = abs(oy - cy)
                    if d < bestDyDist {
                        bestDyDist = d
                        dy = rawDy + (oy - cy)
                        hitY = oy
                    }
                }
            }
        }

        return (dx, dy, hitX, hitY)
    }

    /// Expands any `.frame` ("分组框") in `baseSelection` to include all unlocked non-frame nodes
    /// whose centers lie inside that frame's bounding rectangle, giving true grouping behavior.
    private func effectiveMovingNodeIds(board: MoodboardDoc, baseSelection: Set<String>) -> Set<String> {
        var result = baseSelection
        let selectedFrames = board.items.filter { baseSelection.contains($0.id) && $0.kind == .frame && !$0.locked }
        if !selectedFrames.isEmpty {
            for candidate in board.items where candidate.kind != .frame && !candidate.locked {
                let cx = candidate.x + candidate.w * 0.5
                let cy = candidate.y + candidate.h * 0.5
                for frame in selectedFrames {
                    if cx >= frame.x && cx <= frame.x + frame.w && cy >= frame.y && cy <= frame.y + frame.h {
                        result.insert(candidate.id)
                        break
                    }
                }
            }
        }
        return result
    }

    private func handleNodeDragChanged(board: MoodboardDoc, leadNode: MoodboardNode, rawDx: Double, rawDy: Double) {
        guard appState.isWritable, !leadNode.locked else { return }
        let movingSet: Set<String>
        if activeDraggingNodeId == nil {
            activeDraggingNodeId = leadNode.id
            let base: Set<String>
            if !selectedNodeIds.contains(leadNode.id) {
                selectedNodeIds = [leadNode.id]
                base = [leadNode.id]
            } else {
                base = selectedNodeIds
            }
            movingSet = effectiveMovingNodeIds(board: board, baseSelection: base)
            activeDraggingMovingIds = movingSet
        } else {
            movingSet = activeDraggingMovingIds.isEmpty
                ? effectiveMovingNodeIds(board: board, baseSelection: selectedNodeIds.union([leadNode.id]))
                : activeDraggingMovingIds
        }

        let snapped = snappedDragResult(
            board: board,
            leadNode: leadNode,
            movingSet: movingSet,
            rawDx: rawDx,
            rawDy: rawDy
        )
        guideX = snapped.guideX
        guideY = snapped.guideY
        groupDragDelta = CGSize(width: snapped.dx, height: snapped.dy)
    }

    private func commitActiveDrag(board: MoodboardDoc, leadNode: MoodboardNode, rawDx: Double, rawDy: Double) {
        let wasDragging = (activeDraggingNodeId != nil)
        let leadId = activeDraggingNodeId ?? leadNode.id
        let cachedMoving = activeDraggingMovingIds
        activeDraggingNodeId = nil
        activeDraggingMovingIds = []
        groupDragDelta = .zero
        guideX = nil
        guideY = nil

        guard appState.isWritable, !leadNode.locked else { return }
        guard wasDragging || abs(rawDx) > 0.1 || abs(rawDy) > 0.1 else { return }

        let base: Set<String>
        if selectedNodeIds.contains(leadId) {
            base = selectedNodeIds
        } else {
            selectedNodeIds = [leadId]
            base = [leadId]
        }
        let moving = cachedMoving.isEmpty ? effectiveMovingNodeIds(board: board, baseSelection: base) : cachedMoving

        let snapped = snappedDragResult(
            board: board,
            leadNode: leadNode,
            movingSet: moving,
            rawDx: rawDx,
            rawDy: rawDy
        )
        let dx = snapped.dx
        let dy = snapped.dy

        guard abs(dx) > 0.1 || abs(dy) > 0.1 else { return }
        guard guardWritableForMoodboard() else { return }
        pushUndoSnapshot(label: TroveL10n.t("moodboard.undo.move", fallback: "移动节点"))
        var updated = board
        var maxZ = updated.items.map(\.zIndex).max() ?? 0
        for i in updated.items.indices {
            if moving.contains(updated.items[i].id) && !updated.items[i].locked {
                updated.items[i].x += dx
                updated.items[i].y += dy
                if updated.items[i].kind != .frame {
                    maxZ += 1
                    updated.items[i].zIndex = maxZ
                }
            }
        }
        _ = appState.extendedMeta.upsertMoodboard(updated)
    }

    private func commitResize(board: MoodboardDoc, nodeId: String, newW: Double, newH: Double) {
        guard guardWritableForMoodboard() else { return }
        var updated = board
        guard let idx = updated.items.firstIndex(where: { $0.id == nodeId }) else { return }
        pushUndoSnapshot(label: TroveL10n.t("moodboard.s2.undo.resize", fallback: "调整大小"))
        updated.items[idx].w = max(80, newW)
        updated.items[idx].h = max(60, newH)
        _ = appState.extendedMeta.upsertMoodboard(updated)
    }

    enum NodeAction {
        case rotate(Double)
        case resetRotation
        case toggleLock
        case toggleAspectLock
        case bringToFront
        case sendToBack
        case remove
    }

    private func applyNodeAction(_ action: NodeAction, to nodeIds: [String], in board: MoodboardDoc) {
        guard guardWritableForMoodboard() else { return }
        let idSet = Set(nodeIds)
        guard !idSet.isEmpty else { return }
        let actionLabel: String = {
            switch action {
            case .rotate: return TroveL10n.t("moodboard.s2.undo.rotate", fallback: "旋转节点")
            case .resetRotation: return TroveL10n.t("moodboard.s2.undo.reset_rotation", fallback: "归零角度")
            case .toggleLock: return TroveL10n.t("moodboard.s2.undo.toggle_lock", fallback: "切换锁定")
            case .toggleAspectLock: return TroveL10n.t("moodboard.s2.undo.toggle_aspect_lock", fallback: "切换等比锁定")
            case .bringToFront: return TroveL10n.t("moodboard.s2.action.bring_front", fallback: "置于顶层")
            case .sendToBack: return TroveL10n.t("moodboard.s2.action.send_back", fallback: "置于底层")
            case .remove: return TroveL10n.t("moodboard.s2.undo.remove", fallback: "移除节点")
            }
        }()
        pushUndoSnapshot(label: actionLabel)
        var updated = board
        switch action {
        case .rotate(let deg):
            for i in updated.items.indices where idSet.contains(updated.items[i].id) && !updated.items[i].locked {
                updated.items[i].rotation = (updated.items[i].rotation + deg).truncatingRemainder(dividingBy: 360)
            }
        case .resetRotation:
            for i in updated.items.indices where idSet.contains(updated.items[i].id) {
                updated.items[i].rotation = 0
            }
        case .toggleLock:
            let anyUnlocked = updated.items.contains { idSet.contains($0.id) && !$0.locked }
            for i in updated.items.indices where idSet.contains(updated.items[i].id) {
                updated.items[i].locked = anyUnlocked
            }
        case .toggleAspectLock:
            let anyUnlocked = updated.items.contains { idSet.contains($0.id) && !$0.aspectLocked }
            for i in updated.items.indices where idSet.contains(updated.items[i].id) {
                updated.items[i].aspectLocked = anyUnlocked
            }
        case .bringToFront:
            var maxZ = (updated.items.map(\.zIndex).max() ?? 0) + 1
            for i in updated.items.indices where idSet.contains(updated.items[i].id) {
                updated.items[i].zIndex = maxZ
                maxZ += 1
            }
        case .sendToBack:
            var minZ = (updated.items.map(\.zIndex).min() ?? 0) - 1
            for i in updated.items.indices where idSet.contains(updated.items[i].id) {
                updated.items[i].zIndex = minZ
                minZ -= 1
            }
        case .remove:
            updated.items.removeAll { idSet.contains($0.id) }
            selectedNodeIds.subtract(idSet)
            connectorStore.pruneOrphans(
                validNodeIds: Set(updated.items.map(\.id)),
                boardId: board.id,
                libKey: currentLibKey
            )
        }
        _ = appState.extendedMeta.upsertMoodboard(updated)
    }

    private enum AlignMode { case left, top, distributeX }

    private func alignSelectedNodes(in board: MoodboardDoc, mode: AlignMode) {
        guard guardWritableForMoodboard() else { return }
        var updated = board
        let indices = updated.items.indices.filter { selectedNodeIds.contains(updated.items[$0].id) && !updated.items[$0].locked }
        guard indices.count >= 2 else { return }
        pushUndoSnapshot(label: TroveL10n.t("moodboard.s2.undo.align", fallback: "对齐节点"))
        switch mode {
        case .left:
            let minX = indices.map { updated.items[$0].x }.min() ?? 0
            for i in indices { updated.items[i].x = minX }
        case .top:
            let minY = indices.map { updated.items[$0].y }.min() ?? 0
            for i in indices { updated.items[i].y = minY }
        case .distributeX:
            let sorted = indices.sorted { updated.items[$0].x < updated.items[$1].x }
            guard let first = sorted.first, let last = sorted.last, sorted.count >= 3 else { return }
            let startX = updated.items[first].x
            let endRight = updated.items[last].x + updated.items[last].w
            let totalW = sorted.reduce(0.0) { $0 + updated.items[$1].w }
            let gap = max(12.0, (endRight - startX - totalW) / Double(sorted.count - 1))
            var curX = startX
            for i in sorted {
                updated.items[i].x = curX
                curX += updated.items[i].w + gap
            }
        }
        _ = appState.extendedMeta.upsertMoodboard(updated)
    }

    // MARK: - Drag-in Drop & ⌘V Paste (Zero MainActor Scans, Zero Sleep Polling)

    private func handleDrop(providers: [NSItemProvider], board: MoodboardDoc, viewportSize: CGSize) -> Bool {
        guard !providers.isEmpty else { return false }
        guard guardWritableForMoodboard() else { return false }
        guard let lib = appState.libHandle else { return false }
        let boardId = board.id
        let libPath = appState.libraryPath
        let isApplePhotos = appState.isApplePhotosLibrary
        let isInPlace = appState.isInPlaceLibrary

        Task { @MainActor in
            var directItemIds: [String] = []
            var seenDirect = Set<String>()
            var fileURLs: [URL] = []

            for p in providers {
                if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    if let url = await loadFileURL(from: p) {
                        if let apLocalId = ApplePhotosURI.localIdentifier(fromURL: url) {
                            let apId = ApplePhotosURI.deterministicAssetId(forLocalIdentifier: apLocalId)
                            if appState.itemIndex(forItemId: apId) != nil, seenDirect.insert(apId).inserted {
                                directItemIds.append(apId)
                                continue
                            }
                        }
                        if url.isFileURL {
                            fileURLs.append(url)
                        }
                    }
                } else if p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    if let text = await loadPlainText(from: p) {
                        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if appState.itemIndex(forItemId: clean) != nil, seenDirect.insert(clean).inserted {
                            directItemIds.append(clean)
                        }
                    }
                }
            }

            guard appState.libHandle === lib else { return }

            // Resolve existing library files off-MainActor via indexed stem lookup (zero MainActor O(500k) scans!)
            let resolution: (matchedIds: [String], externalURLs: [URL])
            if !fileURLs.isEmpty {
                resolution = await FloatingMoodboardController.resolveExistingLibraryItemIds(
                    for: fileURLs,
                    libraryPath: libPath,
                    lib: lib
                )
            } else {
                resolution = ([], [])
            }

            let matched = directItemIds + resolution.matchedIds.filter { !seenDirect.contains($0) }
            if !matched.isEmpty {
                guard guardWritableForMoodboard() else { return }
                pushUndoSnapshot(label: TroveL10n.t("moodboard.undo.drop", fallback: "拖入素材"))
                _ = appState.extendedMeta.addItemsToMoodboard(matched, boardId: boardId)
                appState.showToast(TroveL10n.f("moodboard.toast.dropped_items", fallback: "已拖入 %d 项素材到情绪板", matched.count))
            }

            let externalURLs = resolution.externalURLs
            guard !externalURLs.isEmpty else { return }

            guard appState.isWritable else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return
            }
            if isApplePhotos {
                appState.showToast(TroveL10n.t("moodboard.apple_photos_no_external", fallback: "Apple 照片实时挂载库不支持导入外部磁盘文件，请直接拖入当前库内素材"), severity: .warning)
                return
            }

            // Await import completion directly and place summary.importedIds onto the board (zero 650ms sleep!)
            let summary: ImportJobSummary
            if isInPlace {
                summary = await appState.importExternalURLsIntoInPlace(
                    externalURLs,
                    targetFolderId: nil,
                    preserveFolderStructure: false,
                    reason: TroveL10n.t("moodboard.drop.import_reason", fallback: "拖入情绪板"),
                    showToastOnComplete: false
                )
            } else {
                summary = await appState.importController.importURLs(
                    externalURLs,
                    appState: appState,
                    preserveFolderStructure: false,
                    skipDuplicates: true,
                    showToastOnComplete: false
                )
            }

            if !summary.importedIds.isEmpty && appState.isWritable {
                pushUndoSnapshot(label: TroveL10n.t("moodboard.undo.drop_external", fallback: "拖入外部素材"))
                _ = appState.extendedMeta.addItemsToMoodboard(summary.importedIds, boardId: boardId)
                appState.showToast(TroveL10n.f("moodboard.toast.imported_to_board", fallback: "已导入并添加到情绪板 (%d 项)", summary.importedIds.count))
            }
        }
        return true
    }

    private func pasteOntoBoard(_ board: MoodboardDoc) {
        guard guardWritableForMoodboard() else { return }
        let pb = NSPasteboard.general
        // 1. Check Trove internal copied item IDs first
        var copiedIds: [String] = []
        if let items = pb.pasteboardItems {
            for item in items {
                if let iid = item.string(forType: ClipboardService.itemIdType),
                   !iid.isEmpty,
                   appState.itemIndex(forItemId: iid) != nil
                {
                    copiedIds.append(iid)
                }
            }
        }
        if !copiedIds.isEmpty {
            pushUndoSnapshot(label: TroveL10n.t("moodboard.undo.paste", fallback: "粘贴素材"))
            _ = appState.extendedMeta.addItemsToMoodboard(copiedIds, boardId: board.id)
            appState.showToast(TroveL10n.f("moodboard.toast.pasted_items", fallback: "已粘贴 %d 项素材到情绪板", copiedIds.count))
            return
        }

        // 2. Check plain text without image/file -> create sticky note
        let hasFileOrImage = pb.canReadObject(forClasses: [NSURL.self, NSImage.self], options: nil)
        if !hasFileOrImage, let text = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            pushUndoSnapshot(label: TroveL10n.t("moodboard.undo.paste_note", fallback: "粘贴便签"))
            var updated = board
            let center = viewportCanvasCenter()
            let maxZ = (updated.items.map(\.zIndex).max() ?? 0) + 1
            let note = MoodboardNode(
                id: "n_\(UUID().uuidString.prefix(8))",
                itemId: "",
                x: Double(center.x),
                y: Double(center.y),
                w: 240,
                h: 160,
                zIndex: maxZ,
                note: text,
                kind: .note,
                aspectLocked: false,
                colorHex: "#FEF08A",
                title: TroveL10n.t("moodboard.paste_note_title", fallback: "粘贴便签")
            )
            updated.items.append(note)
            _ = appState.extendedMeta.upsertMoodboard(updated)
            selectedNodeIds = [note.id]
            appState.showToast(TroveL10n.t("moodboard.toast.pasted_note", fallback: "已粘贴文本为画板便签"))
            return
        }

        // 3. Fallback: import image/file via ClipboardService and resolve newly added item IDs strictly off-MainActor
        let boardId = board.id
        guard let lib = appState.libHandle else { return }
        Task { @MainActor in
            let beforeIds = await Self.collectLibraryItemIdSetOffMain(lib: lib)
            let res = await ClipboardService.paste(into: appState, pasteboard: pb, showToast: true)
            if res.importedCount > 0 && appState.isWritable, let liveLib = appState.libHandle {
                let afterIds = await Self.collectLibraryItemIdSetOffMain(lib: liveLib)
                let added = Array(afterIds.subtracting(beforeIds))
                if !added.isEmpty {
                    pushUndoSnapshot(label: TroveL10n.t("moodboard.undo.paste_import", fallback: "粘贴并导入素材"))
                    _ = appState.extendedMeta.addItemsToMoodboard(added, boardId: boardId)
                    appState.showToast(TroveL10n.f("moodboard.toast.imported_to_board", fallback: "已导入并添加到情绪板 (%d 项)", added.count))
                }
            }
        }
    }

    private nonisolated static func collectLibraryItemIdSetOffMain(lib: TroveLibraryHandle) async -> Set<String> {
        await Task.detached(priority: .userInitiated) {
            let count = lib.itemCount
            var set = Set<String>()
            set.reserveCapacity(Int(count))
            for i in 0..<count {
                if let iid = lib.itemId(itemIdx: UInt32(i)) {
                    set.insert(iid)
                }
            }
            return set
        }.value
    }

    private func selectAllNodes(in board: MoodboardDoc) {
        let allIds = Set(board.items.filter { !$0.locked }.map(\.id))
        guard !allIds.isEmpty else { return }
        selectedNodeIds = allIds
    }

    private func duplicateSelectedNodes(in board: MoodboardDoc) {
        guard guardWritableForMoodboard() else { return }
        let sources = board.items.filter { selectedNodeIds.contains($0.id) }
        guard !sources.isEmpty else { return }
        pushUndoSnapshot(label: TroveL10n.t("moodboard.undo.duplicate_nodes", fallback: "复制节点"))
        var updated = board
        var maxZ = (updated.items.map(\.zIndex).max() ?? 0) + 1
        var newIds: Set<String> = []
        for src in sources {
            var copy = src
            copy.id = "n_\(UUID().uuidString.prefix(8))"
            copy.x += 24.0
            copy.y += 24.0
            copy.locked = false
            if copy.kind != .frame {
                copy.zIndex = maxZ
                maxZ += 1
            }
            updated.items.append(copy)
            newIds.insert(copy.id)
        }
        _ = appState.extendedMeta.upsertMoodboard(updated)
        selectedNodeIds = newIds
    }

    private func nudgeSelectedNodes(in board: MoodboardDoc, dx: Double, dy: Double) {
        guard guardWritableForMoodboard() else { return }
        let moving = effectiveMovingNodeIds(board: board, baseSelection: selectedNodeIds)
        guard !moving.isEmpty else { return }
        var updated = board
        var movedAny = false
        for i in updated.items.indices {
            if moving.contains(updated.items[i].id) && !updated.items[i].locked {
                updated.items[i].x += dx
                updated.items[i].y += dy
                movedAny = true
            }
        }
        guard movedAny else { return }
        pushUndoSnapshot(label: TroveL10n.t("moodboard.undo.nudge", fallback: "微调节点位置"))
        _ = appState.extendedMeta.upsertMoodboard(updated)
    }

    private func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    cont.resume(returning: url)
                } else if let url = item as? URL {
                    cont.resume(returning: url)
                } else if let str = item as? String, let url = URL(string: str) {
                    cont.resume(returning: url)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    private func loadPlainText(from provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                if let str = item as? String {
                    cont.resume(returning: str)
                } else if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
                    cont.resume(returning: str)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    // MARK: - Key & Scroll-Wheel Monitors (⌘V Paste, ⌘Z/⇧⌘Z Undo/Redo, ⌘A Select All, ⌘D Duplicate, Arrows Nudge, ⌥/⌘ Scroll Zoom)

    private func installKeyMonitor() {
        keyMonitor.detach()
        keyMonitor.attach { event in
            if PrivacyVaultController.shared.isPrivacyShieldActive {
                return event
            }
            guard let eventWin = event.window,
                  eventWin.isKeyWindow,
                  !(eventWin is NSPanel),
                  eventWin.attachedSheet == nil
            else {
                return event
            }
            if let ownWin = hostWindowRef.window, eventWin !== ownWin {
                return event
            }
            let winId = eventWin.identifier?.rawValue.lowercased() ?? ""
            if winId.contains("settings") {
                return event
            }
            let isDetachedWindow = winId.contains("detached")
            let overlaysClear = appState.lightboxItemIdx == nil
                && appState.compareItemIndices == nil
                && appState.surveyItemIndices == nil
                && !appState.showQuickJump
                && appState.activeBatchSheet == nil
                && appState.pendingInPlaceDeleteItems.isEmpty
            guard (isDetachedWindow || (appState.scope == .moodboards && overlaysClear)),
                  editingNodeId == nil,
                  !showNewBoardPrompt,
                  !showRenameBoardPrompt,
                  !showDeleteBoardConfirm,
                  !ClipboardService.isTextInputFirstResponder()
            else {
                return event
            }
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            // Unconditionally consume ⌘Z / ⇧⌘Z when Moodboard is active so an empty local stack
            // never leaks through to the main menu and silently triggers SQLite catalog Undo/Redo.
            if flags == [.command, .shift] && chars == "z" {
                if !redoStack.isEmpty {
                    performLocalRedo()
                }
                return nil
            }
            if flags == .command && chars == "z" {
                if !undoStack.isEmpty {
                    performLocalUndo()
                }
                return nil
            }
            if flags == .command && chars == "a" {
                selectAllNodes(in: activeBoard)
                return nil
            }
            if flags == .command && chars == "d", !selectedNodeIds.isEmpty {
                duplicateSelectedNodes(in: activeBoard)
                return nil
            }
            if flags == .command && chars == "v" {
                pasteOntoBoard(activeBoard)
                return nil
            }
            if (flags.isEmpty || flags == .shift), !selectedNodeIds.isEmpty {
                let step: Double = flags.contains(.shift) ? 10.0 : 1.0
                switch event.keyCode {
                case 123: // Left Arrow
                    nudgeSelectedNodes(in: activeBoard, dx: -step, dy: 0)
                    return nil
                case 124: // Right Arrow
                    nudgeSelectedNodes(in: activeBoard, dx: step, dy: 0)
                    return nil
                case 125: // Down Arrow
                    nudgeSelectedNodes(in: activeBoard, dx: 0, dy: step)
                    return nil
                case 126: // Up Arrow
                    nudgeSelectedNodes(in: activeBoard, dx: 0, dy: -step)
                    return nil
                default:
                    break
                }
            }
            if flags.isEmpty && (event.keyCode == 51 || event.keyCode == 117), !selectedNodeIds.isEmpty {
                applyNodeAction(.remove, to: Array(selectedNodeIds), in: activeBoard)
                return nil
            }
            if flags.isEmpty && event.keyCode == 53, !selectedNodeIds.isEmpty {
                selectedNodeIds.removeAll()
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        keyMonitor.detach()
    }

    private func installScrollWheelMonitor() {
        scrollMonitorBox.detach()
        scrollMonitorBox.token = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            if PrivacyVaultController.shared.isPrivacyShieldActive {
                return event
            }
            let mods = event.modifierFlags.intersection([.command, .option, .control])
            guard mods == .option || mods == .command else { return event }
            guard let eventWin = event.window,
                  eventWin.isKeyWindow,
                  !(eventWin is NSPanel),
                  eventWin.attachedSheet == nil
            else {
                return event
            }
            if let ownWin = hostWindowRef.window, eventWin !== ownWin {
                return event
            }
            let winId = eventWin.identifier?.rawValue.lowercased() ?? ""
            if winId.contains("settings") { return event }
            let isDetachedWindow = winId.contains("detached")
            let overlaysClear = appState.lightboxItemIdx == nil
                && appState.compareItemIndices == nil
                && appState.surveyItemIndices == nil
                && !appState.showQuickJump
                && appState.activeBatchSheet == nil
                && appState.pendingInPlaceDeleteItems.isEmpty
            guard isDetachedWindow || (appState.scope == .moodboards && overlaysClear),
                  editingNodeId == nil,
                  !showNewBoardPrompt,
                  !showRenameBoardPrompt,
                  !showDeleteBoardConfirm
            else {
                return event
            }
            let dy = event.scrollingDeltaY
            guard abs(dy) > 0.01 else { return event }
            let normDelta = event.hasPreciseScrollingDeltas ? (dy * 0.008) : (dy * 0.06)
            let clampedDelta = max(-0.35, min(0.35, normDelta))
            let factor = CGFloat(exp(Double(clampedDelta)))
            let target = max(0.2, min(4.0, canvasScale * factor))
            zoomCanvasAroundViewportCenter(to: target, animated: false)
            return nil
        }
    }

    private func removeScrollWheelMonitor() {
        scrollMonitorBox.detach()
    }

    // MARK: - High-Resolution PNG & PDF Export (Off-MainActor)

    private func exportBoardAsPNG(board: MoodboardDoc) {
        guard !board.items.isEmpty, !isExportingBoard else { return }
        guard let destURL = TroveFilePanel.saveFile(
            title: TroveL10n.t("moodboard.export.png_title", fallback: "导出高清情绪板 PNG (2× · Display P3)"),
            defaultName: "\(board.name).png",
            allowedContentTypes: [.png]
        ) else { return }

        let conns = connectorStore.connectors(forBoardId: board.id, libKey: currentLibKey)
        let collected = MoodboardCanvasExporter.collectRenderInputs(
            board: board,
            appState: appState,
            connectors: conns
        )
        isExportingBoard = true
        Task.detached(priority: .userInitiated) {
            let pngData = MoodboardCanvasExporter.renderPNGDataSync(
                nodes: collected.nodes,
                connectors: collected.connectors,
                scale: 2.0,
                padding: 48.0,
                isDark: collected.isDark
            )
            var writeError: Error? = nil
            var dimLabel = "Display P3"
            if let pngData {
                do {
                    try pngData.write(to: destURL, options: .atomic)
                    if let src = CGImageSourceCreateWithData(pngData as CFData, nil),
                       let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                       let pw = props[kCGImagePropertyPixelWidth] as? Int,
                       let ph = props[kCGImagePropertyPixelHeight] as? Int
                    {
                        dimLabel = "\(pw)×\(ph) · Display P3"
                    }
                } catch {
                    writeError = error
                }
            }
            let finalError = writeError
            let finalDimLabel = dimLabel
            let hasData = pngData != nil
            await MainActor.run {
                isExportingBoard = false
                if !hasData {
                    appState.showToast(TroveL10n.t("moodboard.export.png_failed", fallback: "创建导出画布失败"), severity: .error)
                } else if let finalError {
                    appState.showToast(
                        TroveL10n.f("moodboard.export.png_save_failed", fallback: "保存 PNG 失败：%@", finalError.localizedDescription),
                        severity: .error
                    )
                } else {
                    appState.showToast(
                        TroveL10n.f("moodboard.export.png_done", fallback: "已导出高清 PNG (%@)", finalDimLabel),
                        severity: .success,
                        viewActionTitle: TroveL10n.t("common.show_in_finder", fallback: "在访达中显示")
                    ) {
                        NSWorkspace.shared.activateFileViewerSelecting([destURL])
                    }
                }
            }
        }
    }

    private func exportBoardAsPDF(board: MoodboardDoc) {
        guard !board.items.isEmpty, !isExportingBoard else { return }
        guard let destURL = TroveFilePanel.saveFile(
            title: TroveL10n.t("moodboard.export.pdf_title", fallback: "导出情绪板 PDF"),
            defaultName: "\(board.name).pdf",
            allowedContentTypes: [.pdf]
        ) else { return }

        let conns = connectorStore.connectors(forBoardId: board.id, libKey: currentLibKey)
        let collected = MoodboardCanvasExporter.collectRenderInputs(
            board: board,
            appState: appState,
            connectors: conns
        )
        isExportingBoard = true
        Task.detached(priority: .userInitiated) {
            let pdfData = MoodboardCanvasExporter.renderPDFDataSync(
                nodes: collected.nodes,
                connectors: collected.connectors,
                padding: 48.0,
                isDark: collected.isDark
            )
            var writeError: Error? = nil
            if let pdfData {
                do {
                    try pdfData.write(to: destURL, options: .atomic)
                } catch {
                    writeError = error
                }
            }
            let finalError = writeError
            let hasData = pdfData != nil
            await MainActor.run {
                isExportingBoard = false
                if !hasData {
                    appState.showToast(TroveL10n.t("moodboard.export.pdf_failed", fallback: "创建 PDF 上下文失败"), severity: .error)
                } else if let finalError {
                    appState.showToast(
                        TroveL10n.f("moodboard.export.pdf_save_failed", fallback: "保存 PDF 失败：%@", finalError.localizedDescription),
                        severity: .error
                    )
                } else {
                    appState.showToast(
                        TroveL10n.t("moodboard.export.pdf_done", fallback: "已导出 PDF 情绪板"),
                        severity: .success,
                        viewActionTitle: TroveL10n.t("common.show_in_finder", fallback: "在访达中显示")
                    ) {
                        NSWorkspace.shared.activateFileViewerSelecting([destURL])
                    }
                }
            }
        }
    }

    // MARK: - Moodboard 2.0 SigLIP 2 Visual Engine (Semantic Auto-Cluster into Frames & Centroid Reverse Search)

    private nonisolated static func openExistingSemanticVecIndex(libraryPath: String) -> TroveVecIndexHandle? {
        guard !libraryPath.isEmpty else { return nil }
        let dir = SemanticSearchEngine.cacheDirectory(for: URL(fileURLWithPath: libraryPath))
        let indexJSONURL = dir.appendingPathComponent("index.json")
        let headerURL = dir.appendingPathComponent("header.bin")
        let fm = FileManager.default
        guard fm.fileExists(atPath: indexJSONURL.path),
              fm.fileExists(atPath: headerURL.path),
              let data = try? Data(contentsOf: indexJSONURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dimNum = obj["dim"] as? NSNumber
        else { return nil }
        let dim = dimNum.intValue
        guard dim > 0, let vec = TroveVecIndexHandle(indexDir: dir.path, dim: UInt32(dim)) else {
            return nil
        }
        guard (vec.stats()?.aliveCount ?? 0) > 0 else { return nil }
        return vec
    }

    private func clusterBoardBySemantics(board: MoodboardDoc) {
        guard guardWritableForMoodboard() else { return }
        guard let lib = appState.libHandle, !appState.libraryPath.isEmpty else { return }

        let visibleNodes = MoodboardNodeCacheBuilder.sortedVisibleNodes(for: board, appState: appState)
        let visualNodes = visibleNodes.filter {
            ($0.kind == .image || $0.kind == .pageExcerpt) && !$0.itemId.isEmpty && !$0.locked
        }
        guard visualNodes.count >= 2 else {
            appState.showToast(
                TroveL10n.t("moodboard.v095.cluster.need_two", fallback: "画板中至少需要 2 张未锁定的图片素材才能进行语义聚簇"),
                severity: .info
            )
            return
        }

        var itemIdxByUid: [UInt64: UInt32] = [:]
        var uniqueUids: [UInt64] = []
        var seenUids = Set<UInt64>()
        for n in visualNodes {
            let uid = TroveLibraryHandle.itemUid(forId: n.itemId)
            if let idx = appState.itemIndex(forItemId: n.itemId) {
                itemIdxByUid[uid] = idx
            }
            if seenUids.insert(uid).inserted {
                uniqueUids.append(uid)
            }
        }

        let libPath = appState.libraryPath
        let boardId = board.id
        let capturedIdxByUid = itemIdxByUid

        isSemanticWorkbenchBusy = true
        semanticWorkbenchTask?.cancel()
        semanticWorkbenchTask = Task.detached(priority: .userInitiated) {
            guard let vec = Self.openExistingSemanticVecIndex(libraryPath: libPath) else {
                await MainActor.run {
                    self.isSemanticWorkbenchBusy = false
                    self.appState.showToast(
                        TroveL10n.t("moodboard.v095.semantic.index_missing", fallback: "尚未构建 SigLIP 2 语义索引，请先在「智能中心」更新语义索引"),
                        severity: .warning,
                        viewActionTitle: TroveL10n.t("quickjump.cmd.aistudio", fallback: "智能中心")
                    ) {
                        self.appState.openAIStudio(tab: .overview)
                    }
                }
                return
            }

            if Task.isCancelled { return }
            let clusterRes = vec.clusterUids(uniqueUids, threshold: 0.68, maxClusters: 10)
            if Task.isCancelled { return }

            // Resolve centroid item names / primary tags off-main for meaningful Frame titles
            var centroidLabelByUid: [UInt64: String] = [:]
            for c in clusterRes.clusters {
                if let idx = capturedIdxByUid[c.centroidUid],
                   let brief = lib.itemBrief(itemIdx: idx)
                {
                    if let firstTag = brief.tags.first, !firstTag.isEmpty {
                        centroidLabelByUid[c.centroidUid] = "#\(firstTag)"
                    } else if !brief.name.isEmpty {
                        centroidLabelByUid[c.centroidUid] = String(brief.name.prefix(16))
                    }
                }
            }
            let resolvedLabels = centroidLabelByUid

            await MainActor.run {
                self.isSemanticWorkbenchBusy = false
                guard !Task.isCancelled, self.appState.libHandle === lib, self.appState.isWritable else { return }
                guard var updated = self.appState.extendedMeta.doc.moodboards.first(where: { $0.id == boardId }) else {
                    return
                }
                guard !clusterRes.clusters.isEmpty else {
                    self.appState.showToast(
                        TroveL10n.t("moodboard.v095.cluster.no_groups", fallback: "当前画板素材语义差异较大或尚未全部完成语义编码，未形成 2 项以上的语义分组"),
                        severity: .info
                    )
                    return
                }

                self.pushUndoSnapshot(label: TroveL10n.t("moodboard.v095.undo.semantic_cluster", fallback: "SigLIP 2 语义自动聚簇"))

                // Remove prior auto-generated semantic frames before creating fresh ones
                updated.items.removeAll { $0.kind == .frame && $0.id.hasPrefix("sem_frame_") }

                let framePalette = ["#BAE6FD", "#DDD6FE", "#A7F3D0", "#FDE68A", "#FECDD3", "#FED7AA", "#C7D2FE", "#99F6E4"]
                let cardW: Double = 208.0
                let gap: Double = 16.0
                let padX: Double = 20.0
                let headerH: Double = 46.0
                let padBottom: Double = 20.0
                let maxColsPerFrame = 3
                let frameGapX: Double = 36.0
                let frameGapY: Double = 36.0
                let framesPerRow = 2

                // Index movable visual nodes by itemId -> [indices in updated.items]
                var indicesByUid: [UInt64: [Int]] = [:]
                var placedIndices = Set<Int>()
                for i in updated.items.indices {
                    let n = updated.items[i]
                    guard (n.kind == .image || n.kind == .pageExcerpt),
                          !n.itemId.isEmpty,
                          !n.locked,
                          !self.appState.isItemHiddenInLockedVault(itemId: n.itemId)
                    else { continue }
                    let uid = TroveLibraryHandle.itemUid(forId: n.itemId)
                    indicesByUid[uid, default: []].append(i)
                }

                var newFrameNodes: [MoodboardNode] = []
                var frameCursorX: Double = 48.0
                var frameCursorY: Double = 48.0
                var rowMaxFrameH: Double = 0.0
                var colInFrameRow = 0
                var nextNodeZ = 100

                for (cIdx, cluster) in clusterRes.clusters.enumerated() {
                    var memberItemIndices: [Int] = []
                    for uid in cluster.uids {
                        if let list = indicesByUid[uid] {
                            for idx in list where placedIndices.insert(idx).inserted {
                                memberItemIndices.append(idx)
                            }
                        }
                    }
                    guard !memberItemIndices.isEmpty else { continue }

                    let cols = min(maxColsPerFrame, memberItemIndices.count)
                    var colHeights = Array(repeating: headerH, count: cols)
                    var localPlacements: [(idx: Int, lx: Double, ly: Double, w: Double, h: Double)] = []
                    localPlacements.reserveCapacity(memberItemIndices.count)

                    for mIdx in memberItemIndices {
                        let node = updated.items[mIdx]
                        let aspect = max(0.55, min(2.0, node.w / max(1.0, node.h)))
                        let targetH = max(116.0, min(260.0, cardW / aspect))
                        let col = colHeights.enumerated().min(by: { $0.element < $1.element })?.offset ?? 0
                        let lx = padX + Double(col) * (cardW + gap)
                        let ly = colHeights[col]
                        localPlacements.append((mIdx, lx, ly, cardW, targetH))
                        colHeights[col] = ly + targetH + gap
                    }

                    let frameW = padX * 2.0 + Double(cols) * cardW + Double(max(0, cols - 1)) * gap
                    let frameH = (colHeights.max() ?? (headerH + 160.0)) - gap + padBottom

                    let hint = resolvedLabels[cluster.centroidUid] ?? ""
                    let pct = Int((min(1.0, max(0.0, Double(cluster.avgScore))) * 100.0).rounded())
                    let frameTitle: String = {
                        if !hint.isEmpty {
                            return TroveL10n.f("moodboard.v095.cluster.frame_title_hint", fallback: "语义聚簇 %d · %@ (%d · %d%%)", cIdx + 1, hint, memberItemIndices.count, pct)
                        }
                        return TroveL10n.f("moodboard.v095.cluster.frame_title", fallback: "语义聚簇 %d (%d 项 · %d%%)", cIdx + 1, memberItemIndices.count, pct)
                    }()

                    let frameNode = MoodboardNode(
                        id: "sem_frame_\(UUID().uuidString.prefix(8))",
                        itemId: "",
                        x: frameCursorX,
                        y: frameCursorY,
                        w: frameW,
                        h: frameH,
                        zIndex: 1 + cIdx,
                        note: "",
                        kind: .frame,
                        colorHex: framePalette[cIdx % framePalette.count],
                        title: frameTitle
                    )
                    newFrameNodes.append(frameNode)

                    for p in localPlacements {
                        updated.items[p.idx].x = frameCursorX + p.lx
                        updated.items[p.idx].y = frameCursorY + p.ly
                        updated.items[p.idx].w = p.w
                        updated.items[p.idx].h = p.h
                        updated.items[p.idx].rotation = 0
                        updated.items[p.idx].zIndex = nextNodeZ
                        nextNodeZ += 1
                    }

                    rowMaxFrameH = max(rowMaxFrameH, frameH)
                    colInFrameRow += 1
                    if colInFrameRow >= framesPerRow {
                        colInFrameRow = 0
                        frameCursorX = 48.0
                        frameCursorY += rowMaxFrameH + frameGapY
                        rowMaxFrameH = 0.0
                    } else {
                        frameCursorX += frameW + frameGapX
                    }
                }

                // Place unclustered movable image nodes neatly in a trailing row below the frames
                let trailingY = frameCursorY + (rowMaxFrameH > 0 ? (rowMaxFrameH + frameGapY) : 0)
                var unclusteredX: Double = 48.0
                var unclusteredY: Double = trailingY
                var unclusteredRowMaxH: Double = 0.0
                var unclusteredCol = 0
                for i in updated.items.indices {
                    guard !placedIndices.contains(i) else { continue }
                    let n = updated.items[i]
                    guard (n.kind == .image || n.kind == .pageExcerpt),
                          !n.itemId.isEmpty,
                          !n.locked,
                          !self.appState.isItemHiddenInLockedVault(itemId: n.itemId)
                    else { continue }
                    let aspect = max(0.55, min(2.0, n.w / max(1.0, n.h)))
                    let targetH = max(116.0, min(260.0, cardW / aspect))
                    updated.items[i].x = unclusteredX
                    updated.items[i].y = unclusteredY
                    updated.items[i].w = cardW
                    updated.items[i].h = targetH
                    updated.items[i].rotation = 0
                    updated.items[i].zIndex = nextNodeZ
                    nextNodeZ += 1
                    unclusteredRowMaxH = max(unclusteredRowMaxH, targetH)
                    unclusteredCol += 1
                    if unclusteredCol >= 5 {
                        unclusteredCol = 0
                        unclusteredX = 48.0
                        unclusteredY += unclusteredRowMaxH + gap
                        unclusteredRowMaxH = 0.0
                    } else {
                        unclusteredX += cardW + gap
                    }
                }

                updated.items.insert(contentsOf: newFrameNodes, at: 0)
                _ = self.appState.extendedMeta.upsertMoodboard(updated)
                self.selectedNodeIds.removeAll()
                self.canvasOffset = .zero
                self.dragStartOffset = .zero

                self.appState.showToast(
                    TroveL10n.f("moodboard.v095.cluster.done_toast", fallback: "已按 SigLIP 2 语义聚簇生成 %d 个 Frame 分组", newFrameNodes.count),
                    severity: .success
                )
            }
        }
    }

    private func findSimilarFromBoardCentroid(board: MoodboardDoc, selectedOnly: Bool) {
        guard let lib = appState.libHandle, !appState.libraryPath.isEmpty else { return }

        let sourceNodes: [MoodboardNode] = selectedOnly
            ? selectedNodes
            : MoodboardNodeCacheBuilder.sortedVisibleNodes(for: board, appState: appState)
        let visualIds: [String] = sourceNodes.compactMap { node in
            guard (node.kind == .image || node.kind == .pageExcerpt),
                  !node.itemId.isEmpty,
                  !appState.isItemHiddenInLockedVault(itemId: node.itemId)
            else { return nil }
            return node.itemId
        }
        var uniqueIds: [String] = []
        var seen = Set<String>()
        for id in visualIds where seen.insert(id).inserted {
            uniqueIds.append(id)
        }
        guard !uniqueIds.isEmpty else {
            appState.showToast(
                TroveL10n.t("moodboard.v095.centroid.no_items", fallback: "未找到可用于质心反查的图片素材"),
                severity: .info
            )
            return
        }

        let terms: [TroveVecRecipeTerm] = uniqueIds.map {
            TroveVecRecipeTerm(itemUid: TroveLibraryHandle.itemUid(forId: $0), weight: 1.0)
        }
        let libPath = appState.libraryPath
        let boardName = board.name
        let refCount = uniqueIds.count

        isSemanticWorkbenchBusy = true
        semanticWorkbenchTask?.cancel()
        semanticWorkbenchTask = Task.detached(priority: .userInitiated) {
            guard let vec = Self.openExistingSemanticVecIndex(libraryPath: libPath) else {
                await MainActor.run {
                    self.isSemanticWorkbenchBusy = false
                    self.appState.showToast(
                        TroveL10n.t("moodboard.v095.semantic.index_missing", fallback: "尚未构建 SigLIP 2 语义索引，请先在「智能中心」更新语义索引"),
                        severity: .warning,
                        viewActionTitle: TroveL10n.t("quickjump.cmd.aistudio", fallback: "智能中心")
                    ) {
                        self.appState.openAIStudio(tab: .overview)
                    }
                }
                return
            }

            if Task.isCancelled { return }
            let searchRes = vec.recipeSearch(
                terms: terms,
                textVec: nil,
                textWeight: 0.0,
                excludeTermUids: true,
                topK: 80
            )
            if Task.isCancelled { return }

            guard !searchRes.hits.isEmpty else {
                await MainActor.run {
                    self.isSemanticWorkbenchBusy = false
                    self.appState.showToast(
                        TroveL10n.t("moodboard.v095.centroid.no_hits", fallback: "未检索到与当前画板语义相近的其他素材（请确认这些素材已完成语义索引）"),
                        severity: .info
                    )
                }
                return
            }

            // Map hit UIDs -> itemId off-main
            let allIds = lib.allItemIds()
            let targetUids = Set(searchRes.hits.map(\.itemUid))
            var uidToId: [UInt64: String] = [:]
            uidToId.reserveCapacity(targetUids.count)
            for iid in allIds {
                let u = TroveLibraryHandle.itemUid(forId: iid)
                if targetUids.contains(u) {
                    uidToId[u] = iid
                    if uidToId.count == targetUids.count { break }
                }
            }
            let resolvedHits: [(id: String, score: Float)] = searchRes.hits.compactMap { hit in
                guard let iid = uidToId[hit.itemUid] else { return nil }
                return (iid, hit.score)
            }

            await MainActor.run {
                self.isSemanticWorkbenchBusy = false
                guard !Task.isCancelled, self.appState.libHandle === lib else { return }

                // Strictly filter locked Private Vault items while preserving SigLIP 2 similarity rank order
                var scoreMap: [String: Float] = [:]
                var whitelist: [String] = []
                var seenIds = Set<String>()
                for entry in resolvedHits {
                    if self.appState.isItemHiddenInLockedVault(itemId: entry.id) { continue }
                    scoreMap[entry.id] = entry.score
                    if seenIds.insert(entry.id).inserted {
                        whitelist.append(entry.id)
                    }
                }

                guard !whitelist.isEmpty else {
                    self.appState.showToast(
                        TroveL10n.t("moodboard.v095.centroid.no_hits", fallback: "未检索到与当前画板语义相近的其他素材"),
                        severity: .info
                    )
                    return
                }

                self.appState.semanticScoreById = scoreMap
                self.appState.activeWhitelistIds = whitelist
                self.appState.activeSimilarityBanner = selectedOnly
                    ? TroveL10n.f("moodboard.v095.centroid.banner_selection", fallback: "画板选区质心反查（%d 项参考 → %d 项全库同类）", refCount, whitelist.count)
                    : TroveL10n.f("moodboard.v095.centroid.banner_board", fallback: "情绪板「%@」质心反查（%d 项全库同类）", boardName, whitelist.count)
                self.appState.activateRelevanceSort()
                self.appState.setScope(.all, pushHistory: true)
                self.appState.runQueryAndLayout()
                self.appState.recordNavigationStateSnapshot(captureScrollAnchor: true)
            }
        }
    }

    // MARK: - Hue × Lightness Auto Layout

    private func arrangeByColorTone(board: MoodboardDoc) {
        guard guardWritableForMoodboard() else { return }
        guard let lib = appState.libHandle, !board.items.isEmpty else { return }

        // Resolve itemId -> itemIdx on MainActor (O(1) hash map) then run FFI detail reads off-main.
        var candidates: [(nodeId: String, itemIdx: UInt32)] = []
        candidates.reserveCapacity(board.items.count)
        for item in board.items {
            guard item.kind == .image, !item.locked else { continue }
            if let itemIdx = appState.itemIndex(forItemId: item.itemId) {
                candidates.append((item.id, itemIdx))
            }
        }
        let boardId = board.id

        colorArrangeTask?.cancel()
        colorArrangeTask = Task.detached(priority: .userInitiated) {
            var colorByNodeId: [String: (Double, Double, Double)] = [:]
            colorByNodeId.reserveCapacity(candidates.count)
            for candidate in candidates {
                if Task.isCancelled { return }
                if let detail = lib.itemDetailDict(itemIdx: candidate.itemIdx),
                   let pals = detail["palettes"] as? [[String: Any]],
                   let first = pals.first,
                   let arr = first["color"] as? [Any], arr.count >= 3,
                   let r = (arr[0] as? NSNumber)?.intValue,
                   let g = (arr[1] as? NSNumber)?.intValue,
                   let b = (arr[2] as? NSNumber)?.intValue
                {
                    colorByNodeId[candidate.nodeId] = Self.rgbToColorSpace(r: r, g: g, b: b)
                }
            }
            if Task.isCancelled { return }
            let resolvedColors = colorByNodeId

            await MainActor.run {
                guard !Task.isCancelled, appState.libHandle === lib, appState.isWritable else { return }
                guard var updated = appState.extendedMeta.doc.moodboards.first(where: { $0.id == boardId }),
                      !updated.items.isEmpty
                else { return }

                pushUndoSnapshot(label: TroveL10n.t("moodboard.s2.undo.arrange_color", fallback: "按色调排布"))

                struct ColorEntry {
                    let idx: Int
                    let okL: Double
                    let okC: Double
                    let okH: Double
                }

                var chromatic: [ColorEntry] = []
                var achromatic: [ColorEntry] = []
                var uncolored: [Int] = []

                for i in updated.items.indices {
                    guard updated.items[i].kind == .image, !updated.items[i].locked else { continue }
                    if let (l, c, h) = resolvedColors[updated.items[i].id] {
                        let entry = ColorEntry(idx: i, okL: l, okC: c, okH: h)
                        if c >= 0.028 { chromatic.append(entry) } else { achromatic.append(entry) }
                    } else {
                        uncolored.append(i)
                    }
                }

                let originX: Double = 60.0
                let originY: Double = 84.0
                let gap: Double = 18.0
                var cursorX: Double = originX
                var maxColoredBottom: Double = originY

                if !chromatic.isEmpty {
                    chromatic.sort {
                        if abs($0.okH - $1.okH) > 0.001 { return $0.okH < $1.okH }
                        return $0.okL > $1.okL
                    }
                    let total = chromatic.count
                    let colCount = min(total, max(1, min(8, Int(ceil(sqrt(Double(total) * 1.35))))))
                    let basePerCol = total / colCount
                    let extraCols = total % colCount
                    var start = 0
                    for col in 0..<colCount {
                        let count = basePerCol + (col < extraCols ? 1 : 0)
                        guard count > 0 else { continue }
                        var slice = Array(chromatic[start..<(start + count)])
                        start += count
                        slice.sort { $0.okL > $1.okL }
                        var curY = originY
                        var colMaxW: Double = 0.0
                        for entry in slice {
                            let w = max(60.0, updated.items[entry.idx].w)
                            let h = max(60.0, updated.items[entry.idx].h)
                            updated.items[entry.idx].x = cursorX
                            updated.items[entry.idx].y = curY
                            updated.items[entry.idx].rotation = 0
                            colMaxW = max(colMaxW, w)
                            curY += h + gap
                        }
                        maxColoredBottom = max(maxColoredBottom, curY)
                        cursorX += colMaxW + gap
                    }
                }

                if !achromatic.isEmpty {
                    achromatic.sort { $0.okL > $1.okL }
                    let grayTargetPerCol = chromatic.isEmpty
                        ? max(1, Int(ceil(sqrt(Double(achromatic.count) / 1.35))))
                        : max(3, Int(ceil(Double(chromatic.count) / Double(max(1, min(8, Int(ceil(sqrt(Double(chromatic.count) * 1.35)))))))))
                    var offset = 0
                    while offset < achromatic.count {
                        let end = min(achromatic.count, offset + grayTargetPerCol)
                        var curY = originY
                        var colMaxW: Double = 0.0
                        for k in offset..<end {
                            let i = achromatic[k].idx
                            let w = max(60.0, updated.items[i].w)
                            let h = max(60.0, updated.items[i].h)
                            updated.items[i].x = cursorX
                            updated.items[i].y = curY
                            updated.items[i].rotation = 0
                            colMaxW = max(colMaxW, w)
                            curY += h + gap
                        }
                        maxColoredBottom = max(maxColoredBottom, curY)
                        cursorX += colMaxW + gap
                        offset = end
                    }
                }

                if !uncolored.isEmpty {
                    let rowWrapWidth = max(1200.0, cursorX - originX)
                    var curX = originX
                    var curY = maxColoredBottom > originY ? (maxColoredBottom + gap) : originY
                    var rowMaxH: Double = 0.0
                    for i in uncolored {
                        let w = max(60.0, updated.items[i].w)
                        let h = max(60.0, updated.items[i].h)
                        if curX > originX && (curX - originX + w) > rowWrapWidth {
                            curX = originX
                            curY += rowMaxH + gap
                            rowMaxH = 0.0
                        }
                        updated.items[i].x = curX
                        updated.items[i].y = curY
                        updated.items[i].rotation = 0
                        curX += w + gap
                        rowMaxH = max(rowMaxH, h)
                    }
                }

                let maxRight = updated.items.map { $0.x + max(60.0, $0.w) }.max() ?? 900.0
                let fitScale = min(1.0, max(0.45, 1180.0 / max(1.0, maxRight)))

                _ = appState.extendedMeta.upsertMoodboard(updated)
                troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.35)) {
                    canvasOffset = .zero
                    dragStartOffset = .zero
                    canvasScale = CGFloat(fitScale)
                    scaleBase = CGFloat(fitScale)
                    settledCanvasScale = CGFloat(fitScale)
                }
                appState.showToast(TroveL10n.t("moodboard.s2.toast.arranged_color", fallback: "已按色相与明度无重叠排布画板图片"))
            }
        }
    }

    private nonisolated static func rgbToColorSpace(r: Int, g: Int, b: Int) -> (Double, Double, Double) {
        func lin(_ c: Int) -> Double {
            let x = Double(max(0, min(255, c))) / 255.0
            return x <= 0.04045 ? (x / 12.92) : pow((x + 0.055) / 1.055, 2.4)
        }
        let lr = lin(r), lg = lin(g), lb = lin(b)
        let l = cbrt(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb)
        let m = cbrt(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb)
        let s = cbrt(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb)
        let okL = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        let okA = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        let okB = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        let c = sqrt(okA * okA + okB * okB)
        var h = atan2(okB, okA) * 180.0 / .pi
        if h < 0 { h += 360.0 }
        return (okL, c, h)
    }

    static func colorFromHex(_ hex: String) -> Color {
        Color(nsColor: nsColorFromHex(hex))
    }

    static func nsColorFromHex(_ hex: String) -> NSColor {
        var clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("#") { clean.removeFirst() }
        guard clean.count == 6, let val = UInt64(clean, radix: 16) else {
            return NSColor.systemYellow.withAlphaComponent(0.85)
        }
        let r = CGFloat((val >> 16) & 0xFF) / 255.0
        let g = CGFloat((val >> 8) & 0xFF) / 255.0
        let b = CGFloat(val & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }
}

// MARK: - Moodboard Pre-Sorted & Pre-Resolved Path Cache Helpers

struct MoodboardResolvedImagePaths: Equatable {
    let safeOriginalPath: String?
    let safeThumbPath: String?

    func preferredPath(forMaxPixel maxPixel: Int) -> String? {
        if maxPixel >= 1024 {
            return safeOriginalPath ?? safeThumbPath
        }
        return safeThumbPath ?? safeOriginalPath
    }
}

enum MoodboardNodeCacheBuilder {
    static func sortedNodes(for board: MoodboardDoc) -> [MoodboardNode] {
        board.items.sorted { $0.zIndex < $1.zIndex }
    }

    @MainActor
    static func sortedVisibleNodes(for board: MoodboardDoc, appState: AppState) -> [MoodboardNode] {
        board.items
            .filter { node in
                if (node.kind == .image || node.kind == .pageExcerpt),
                   !node.itemId.isEmpty,
                   appState.isItemHiddenInLockedVault(itemId: node.itemId)
                {
                    return false
                }
                return true
            }
            .sorted { $0.zIndex < $1.zIndex }
    }

    @MainActor
    static func resolveImagePaths(
        for nodes: [MoodboardNode],
        appState: AppState,
        reusing existing: [String: MoodboardResolvedImagePaths] = [:]
    ) -> [String: MoodboardResolvedImagePaths] {
        guard let lib = appState.libHandle else { return [:] }
        var out: [String: MoodboardResolvedImagePaths] = [:]
        out.reserveCapacity(nodes.count)
        for node in nodes {
            guard node.kind == .image || node.kind == .pageExcerpt else { continue }
            guard !node.itemId.isEmpty, out[node.itemId] == nil else { continue }
            if appState.isItemHiddenInLockedVault(itemId: node.itemId) {
                continue
            }
            if let cached = existing[node.itemId] {
                out[node.itemId] = cached
                continue
            }
            guard let idx = appState.itemIndex(forItemId: node.itemId) else { continue }
            let op = lib.originalPath(itemIdx: idx)
            let tp = lib.thumbPath(itemIdx: idx)
            let safeOp = (op != nil && !op!.isEmpty && !ICloudPlatformService.isDataless(path: op)) ? op : nil
            let safeTp = (tp != nil && !tp!.isEmpty && !ICloudPlatformService.isDataless(path: tp)) ? tp : nil
            out[node.itemId] = MoodboardResolvedImagePaths(safeOriginalPath: safeOp, safeThumbPath: safeTp)
        }
        return out
    }
}

// MARK: - Subtle Infinite Canvas Dot Grid

private struct MoodboardDotGrid: View {
    let scale: CGFloat
    let offset: CGSize

    var body: some View {
        Canvas { ctx, size in
            let step = max(18.0, 28.0 * scale)
            let startX = offset.width.truncatingRemainder(dividingBy: step)
            let startY = offset.height.truncatingRemainder(dividingBy: step)
            let firstX = startX < 0 ? startX + step : startX
            let firstY = startY < 0 ? startY + step : startY
            var dots = Path()
            var x = firstX
            while x < size.width {
                var y = firstY
                while y < size.height {
                    dots.addEllipse(in: CGRect(x: x - 1, y: y - 1, width: 2, height: 2))
                    y += step
                }
                x += step
            }
            ctx.fill(dots, with: .color(.secondary.opacity(0.45)))
        }
    }
}

// MARK: - Moodboard Node View (Image / Note / Frame / Swatch + HD Zoom + Resize + Rotate)

private struct MoodboardNodeView: View, Equatable {
    let boardId: String
    let node: MoodboardNode
    let resolutionScale: CGFloat
    let resolvedPaths: MoodboardResolvedImagePaths?
    let isSelected: Bool
    let isWritable: Bool
    let readOnlyReason: String
    let externalDragDelta: CGSize
    let dragCoordinateSpaceName: String
    let liveScaleProvider: () -> CGFloat
    let onSelect: (_ toggleMulti: Bool) -> Void
    let onEditText: () -> Void
    let onOpenLightbox: () -> Void
    let onDoubleClickImage: () -> Void
    let onJumpBackToBook: () -> Void
    let onCopySwatchHex: (_ hex: String) -> Void
    let onDragChanged: (_ rawDx: Double, _ rawDy: Double) -> Void
    let onDragEnded: (_ rawDx: Double, _ rawDy: Double) -> Void
    let onResizeCommit: (_ newW: Double, _ newH: Double) -> Void
    let onNodeAction: (MoodboardCanvasView.NodeAction) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.appearsActive) private var appearsActive

    @ViewState private var hovered: Bool = false
    @ViewState private var resizeDelta: CGSize = .zero

    static func == (lhs: MoodboardNodeView, rhs: MoodboardNodeView) -> Bool {
        lhs.boardId == rhs.boardId
            && lhs.node == rhs.node
            && lhs.resolutionScale == rhs.resolutionScale
            && lhs.resolvedPaths == rhs.resolvedPaths
            && lhs.isSelected == rhs.isSelected
            && lhs.isWritable == rhs.isWritable
            && lhs.readOnlyReason == rhs.readOnlyReason
            && lhs.externalDragDelta == rhs.externalDragDelta
            && lhs.dragCoordinateSpaceName == rhs.dragCoordinateSpaceName
    }

    /// Dynamically upgrades requested resolution as canvas settles at higher zoom or card enlarges.
    private var adaptiveMaxPixel: Int {
        let displayPx = max(node.w, node.h) * Double(resolutionScale) * 2.0
        if displayPx >= 1100 { return 1600 }
        if displayPx >= 640 { return 1024 }
        return 512
    }

    private var imagePath: String? {
        guard node.kind == .image || node.kind == .pageExcerpt else { return nil }
        return resolvedPaths?.preferredPath(forMaxPixel: adaptiveMaxPixel)
    }

    private var selectionKeylineColor: Color {
        let isHighContrast = colorSchemeContrast == .increased
        if !appearsActive {
            return colorScheme == .dark ? Color.white.opacity(0.38) : Color.black.opacity(0.38)
        }
        if isHighContrast {
            return colorScheme == .dark ? Color.white : Color.black
        }
        return colorScheme == .dark ? Color.white.opacity(0.92) : Color.black.opacity(0.84)
    }

    private var selectionKeylineWidth: CGFloat {
        colorSchemeContrast == .increased ? 2.0 : 1.5
    }

    private func resolvedSize(for delta: CGSize) -> CGSize {
        let w = max(80, CGFloat(node.w) + delta.width)
        let h: CGFloat
        if node.aspectLocked && delta != .zero {
            let ratio = max(0.2, node.h / max(1.0, node.w))
            h = max(60, w * CGFloat(ratio))
        } else {
            h = max(60, CGFloat(node.h) + delta.height)
        }
        return CGSize(width: w, height: h)
    }

    private var liveWidth: CGFloat {
        resolvedSize(for: resizeDelta).width
    }

    private var liveHeight: CGFloat {
        resolvedSize(for: resizeDelta).height
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            nodeContent
                .frame(width: liveWidth, height: liveHeight)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            hovered && !isSelected
                                ? (colorScheme == .dark ? Color.white.opacity(0.36) : Color.black.opacity(0.28))
                                : Color.primary.opacity(0.14),
                            lineWidth: hovered && !isSelected ? 1.0 : 0.75
                        )
                )
                .overlay {
                    if isSelected {
                        let lw = selectionKeylineWidth
                        let gap: CGFloat = 2.0
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(selectionKeylineColor, lineWidth: lw)
                            .padding(-(gap + lw))
                            .allowsHitTesting(false)
                    }
                }
                .shadow(color: .black.opacity(node.kind == .frame ? 0.04 : 0.18), radius: node.kind == .frame ? 2 : 10, y: 4)

            // Top-right hover controls
            if hovered || isSelected {
                HStack(spacing: 4) {
                    if node.locked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .frame(width: 22, height: 22)
                            .background(.orange.opacity(0.85), in: Circle())
                            .foregroundStyle(.white)
                    }

                    if node.kind == .image {
                        Button {
                            onOpenLightbox()
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 22, height: 22)
                                .background(.black.opacity(0.68), in: Circle())
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("moodboard.s2.node.view_large", fallback: "查看大图"))
                        .accessibilityLabel(TroveL10n.t("moodboard.s2.node.view_large", fallback: "查看大图"))
                    } else if node.kind == .note || node.kind == .frame {
                        Button {
                            onEditText()
                        } label: {
                            Image(systemName: "pencil")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 22, height: 22)
                                .background(.black.opacity(0.68), in: Circle())
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("moodboard.s2.node.edit_content", fallback: "编辑内容"))
                        .accessibilityLabel(TroveL10n.t("moodboard.s2.node.edit_content", fallback: "编辑内容"))
                    }

                    Button {
                        onNodeAction(.remove)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 22, height: 22)
                            .background(.black.opacity(0.68), in: Circle())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("moodboard.s2.node.remove", fallback: "从画板移除"))
                    .accessibilityLabel(TroveL10n.t("moodboard.s2.node.remove", fallback: "从画板移除"))
                }
                .padding(6)
            }

            // Bottom-right resize handle (when unlocked & writable & hovered/selected)
            if (hovered || isSelected) && !node.locked && isWritable {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 20, height: 20)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .padding(5)
                            .gesture(
                                DragGesture(minimumDistance: 1, coordinateSpace: .named(dragCoordinateSpaceName))
                                    .onChanged { val in
                                        resizeDelta = MoodboardDragGeometry.localResizeDelta(
                                            fromViewportTranslation: val.translation,
                                            canvasScale: liveScaleProvider(),
                                            nodeRotationDegrees: node.rotation
                                        )
                                    }
                                    .onEnded { val in
                                        let finalDelta = MoodboardDragGeometry.localResizeDelta(
                                            fromViewportTranslation: val.translation,
                                            canvasScale: liveScaleProvider(),
                                            nodeRotationDegrees: node.rotation
                                        )
                                        let finalSize = resolvedSize(for: finalDelta)
                                        resizeDelta = .zero
                                        onResizeCommit(Double(finalSize.width), Double(finalSize.height))
                                    }
                            )
                            .help(
                                node.aspectLocked
                                    ? TroveL10n.t("moodboard.s2.node.resize_aspect_help", fallback: "拖拽等比缩放")
                                    : TroveL10n.t("moodboard.s2.node.resize_free_help", fallback: "拖拽自由缩放")
                            )
                    }
                }
                .frame(width: liveWidth, height: liveHeight)
            }
        }
        .rotationEffect(.degrees(node.rotation))
        .offset(x: node.x + externalDragDelta.width, y: node.y + externalDragDelta.height)
        .onHover { hovered = $0 }
        .onTapGesture(count: 2) {
            if node.kind == .image {
                onDoubleClickImage()
            } else if node.kind == .note || node.kind == .frame {
                onEditText()
            }
        }
        .simultaneousGesture(
            TapGesture().onEnded {
                let multi = NSEvent.modifierFlags.contains(.command) || NSEvent.modifierFlags.contains(.shift)
                onSelect(multi)
            }
        )
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .named(dragCoordinateSpaceName))
                .onChanged { val in
                    let delta = MoodboardDragGeometry.canvasDelta(
                        fromViewportTranslation: val.translation,
                        canvasScale: liveScaleProvider()
                    )
                    onDragChanged(Double(delta.width), Double(delta.height))
                }
                .onEnded { val in
                    let delta = MoodboardDragGeometry.canvasDelta(
                        fromViewportTranslation: val.translation,
                        canvasScale: liveScaleProvider()
                    )
                    onDragEnded(Double(delta.width), Double(delta.height))
                }
        )
        .contextMenu {
            if node.kind == .pageExcerpt, !node.itemId.isEmpty {
                Button(TroveL10n.t("moodboard.s2.node.jump_book", fallback: "回跳原书页码")) {
                    onJumpBackToBook()
                }
                Divider()
            } else if node.kind == .image, !node.itemId.isEmpty {
                Button(TroveL10n.t("moodboard.s2.ctx.open_lightbox", fallback: "在灯箱中查看")) { onOpenLightbox() }
                Divider()
            } else if node.kind == .note || node.kind == .frame {
                Button(TroveL10n.t("moodboard.s2.ctx.edit_text", fallback: "编辑标题与正文…")) { onEditText() }
                Divider()
            }
            Button(
                node.aspectLocked
                    ? TroveL10n.t("moodboard.s2.ctx.disable_aspect_lock", fallback: "关闭等比锁定")
                    : TroveL10n.t("moodboard.s2.ctx.enable_aspect_lock", fallback: "开启等比锁定")
            ) { onNodeAction(.toggleAspectLock) }
            Button(
                node.locked
                    ? TroveL10n.t("moodboard.s2.hud.unlock_node", fallback: "解锁节点")
                    : TroveL10n.t("moodboard.s2.ctx.lock_node_pos", fallback: "锁定节点位置")
            ) { onNodeAction(.toggleLock) }
            Divider()
            Button(TroveL10n.t("moodboard.s2.action.rotate_left", fallback: "左旋 15°")) { onNodeAction(.rotate(-15)) }
            Button(TroveL10n.t("moodboard.s2.action.rotate_right", fallback: "右旋 15°")) { onNodeAction(.rotate(15)) }
            if abs(node.rotation) > 0.1 {
                Button(TroveL10n.t("moodboard.s2.ctx.reset_angle", fallback: "重置角度 (0°)")) { onNodeAction(.resetRotation) }
            }
            Divider()
            Button(TroveL10n.t("moodboard.s2.action.bring_front", fallback: "置于顶层")) { onNodeAction(.bringToFront) }
            Button(TroveL10n.t("moodboard.s2.action.send_back", fallback: "置于底层")) { onNodeAction(.sendToBack) }
            Divider()
            Button(TroveL10n.t("moodboard.s2.node.remove", fallback: "从画板移除"), role: .destructive) { onNodeAction(.remove) }
        }
    }

    @ViewBuilder
    private var nodeContent: some View {
        switch node.kind {
        case .image:
            AsyncItemThumbnailView(
                itemId: node.itemId,
                path: imagePath,
                maxPixel: adaptiveMaxPixel,
                placeholderIcon: "photo"
            )

        case .pageExcerpt:
            ZStack(alignment: .bottomLeading) {
                AsyncItemThumbnailView(
                    itemId: node.id,
                    path: node.excerptImagePath ?? imagePath,
                    maxPixel: adaptiveMaxPixel,
                    placeholderIcon: "book.pages"
                )
                HStack(spacing: 5) {
                    Image(systemName: "book.pages.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(node.title.isEmpty ? TroveL10n.t("moodboard.s2.excerpt.default_title", fallback: "画册摘页") : node.title)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.72), in: Capsule())
                .padding(7)
            }

        case .note:
            let bg = MoodboardCanvasView.colorFromHex(node.colorHex.isEmpty ? "#FEF08A" : node.colorHex)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "note.text")
                        .font(.caption2)
                        .foregroundStyle(.black.opacity(0.6))
                    Text(node.title.isEmpty ? TroveL10n.t("moodboard.s2.note.default_title", fallback: "便签") : node.title)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.black.opacity(0.85))
                        .lineLimit(1)
                }
                Text(node.note.isEmpty ? TroveL10n.t("moodboard.s2.note.empty_prompt", fallback: "双击编辑内容…") : node.note)
                    .font(.callout)
                    .foregroundStyle(.black.opacity(0.82))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .multilineTextAlignment(.leading)
            }
            .padding(12)
            .background(bg)

        case .frame:
            let tint = MoodboardCanvasView.colorFromHex(node.colorHex.isEmpty ? "#BAE6FD" : node.colorHex)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.dashed")
                        .font(.caption2)
                        .foregroundStyle(tint)
                    Text(node.title.isEmpty ? TroveL10n.t("moodboard.s2.frame.default_title", fallback: "分组区域") : node.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(tint.opacity(0.18))
                Spacer()
            }
            .background(tint.opacity(0.08))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(tint.opacity(0.6), style: StrokeStyle(lineWidth: 1.4, dash: [6, 4]))
            )

        case .swatch:
            let hexes = node.colorHex
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: "paintpalette.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(node.title.isEmpty ? TroveL10n.t("moodboard.s2.swatch.board_title", fallback: "画板主色卡") : node.title)
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Text(TroveL10n.f("moodboard.s2.swatch.color_count", fallback: "%lld 色", hexes.count))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                HStack(spacing: 4) {
                    ForEach(hexes, id: \.self) { hex in
                        Button {
                            onCopySwatchHex(hex)
                        } label: {
                            VStack(spacing: 3) {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(MoodboardCanvasView.colorFromHex(hex))
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(.primary.opacity(0.12), lineWidth: 0.5)
                                    )
                                Text(hex)
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.f("moodboard.s2.swatch.copy_help", fallback: "点按复制 %@", hex))
                    }
                }
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor))
        }
    }
}

// MARK: - Reusable Moodboard Node Card (Shared with Floating PureRef Reference Panel)

struct MoodboardNodeCardView: View, Equatable {
    let boardId: String
    let node: MoodboardNode
    let resolutionScale: CGFloat
    let resolvedPaths: MoodboardResolvedImagePaths?
    let isWritable: Bool
    let readOnlyReason: String
    var allowLightboxButton: Bool = true
    var dragCoordinateSpaceName: String = MoodboardCoordinateSpace.floatingViewport
    let liveScaleProvider: () -> CGFloat
    let onBringToFront: () -> Void
    let onCommitPosition: (_ x: Double, _ y: Double) -> Void
    let onResizeCommit: (_ width: Double, _ height: Double) -> Void
    let onSaveNote: (_ note: String) -> Void
    let onRemove: () -> Void
    let onOpenLightbox: () -> Void
    let onJumpBackToBook: () -> Void
    let onShowReadOnlyToast: () -> Void

    @ViewState private var dragDelta: CGSize = .zero
    @ViewState private var resizeDelta: CGSize = .zero
    @ViewState private var hovered: Bool = false
    @ViewState private var showNoteEditor: Bool = false
    @ViewState private var noteDraft: String = ""

    static func == (lhs: MoodboardNodeCardView, rhs: MoodboardNodeCardView) -> Bool {
        lhs.boardId == rhs.boardId
            && lhs.node == rhs.node
            && lhs.resolutionScale == rhs.resolutionScale
            && lhs.resolvedPaths == rhs.resolvedPaths
            && lhs.isWritable == rhs.isWritable
            && lhs.readOnlyReason == rhs.readOnlyReason
            && lhs.allowLightboxButton == rhs.allowLightboxButton
            && lhs.dragCoordinateSpaceName == rhs.dragCoordinateSpaceName
    }

    private var adaptiveMaxPixel: Int {
        let displayPx = max(node.w, node.h) * Double(resolutionScale) * 2.0
        if displayPx >= 1100 { return 1600 }
        if displayPx >= 640 { return 1024 }
        return 512
    }

    private var thumbPath: String? {
        guard node.kind == .image || node.kind == .pageExcerpt else { return nil }
        return resolvedPaths?.preferredPath(forMaxPixel: adaptiveMaxPixel)
    }

    private func resolvedSize(for delta: CGSize) -> CGSize {
        let w = CGFloat(min(1600.0, max(80.0, node.w + Double(delta.width))))
        let h: CGFloat
        if node.aspectLocked && delta != .zero {
            let ratio = max(0.2, node.h / max(1.0, node.w))
            h = CGFloat(min(1600.0, max(60.0, Double(w) * ratio)))
        } else {
            h = CGFloat(min(1600.0, max(60.0, node.h + Double(delta.height))))
        }
        return CGSize(width: w, height: h)
    }

    private var liveWidth: CGFloat {
        resolvedSize(for: resizeDelta).width
    }

    private var liveHeight: CGFloat {
        resolvedSize(for: resizeDelta).height
    }

    var body: some View {
        let trimmedNote = node.note.trimmingCharacters(in: .whitespacesAndNewlines)

        ZStack(alignment: .topTrailing) {
            cardContent(trimmedNote: trimmedNote)
                .frame(width: liveWidth, height: liveHeight)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            hovered ? Color.white.opacity(0.68) : Color.white.opacity(0.18),
                            lineWidth: hovered ? 1.2 : 0.7
                        )
                )
                .shadow(color: .black.opacity(node.kind == .frame ? 0.06 : 0.24), radius: node.kind == .frame ? 2 : 10, y: 4)

            if hovered {
                HStack(spacing: 4) {
                    if allowLightboxButton && (node.kind == .image || node.kind == .pageExcerpt) {
                        Button {
                            if node.kind == .pageExcerpt {
                                onJumpBackToBook()
                            } else {
                                onOpenLightbox()
                            }
                        } label: {
                            Image(systemName: node.kind == .pageExcerpt ? "book.pages" : "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 22, height: 22)
                                .background(.black.opacity(0.68), in: Circle())
                                .foregroundStyle(node.kind == .pageExcerpt ? .orange : .white)
                        }
                        .buttonStyle(.plain)
                        .help(
                            node.kind == .pageExcerpt
                                ? TroveL10n.t("moodboard.s2.node.jump_book", fallback: "回跳原书页码")
                                : TroveL10n.t("moodboard.s2.node.view_large", fallback: "查看大图")
                        )
                        .accessibilityLabel(
                            node.kind == .pageExcerpt
                                ? TroveL10n.t("moodboard.s2.node.jump_book", fallback: "回跳原书页码")
                                : TroveL10n.t("moodboard.s2.node.view_large", fallback: "查看大图")
                        )
                    }

                    Button {
                        guard isWritable else {
                            onShowReadOnlyToast()
                            return
                        }
                        noteDraft = node.note
                        showNoteEditor = true
                    } label: {
                        Image(systemName: trimmedNote.isEmpty ? "text.bubble" : "text.bubble.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 22, height: 22)
                            .background(.black.opacity(0.68), in: Circle())
                            .foregroundStyle(trimmedNote.isEmpty ? .white : Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .disabled(!isWritable)
                    .help(isWritable ? TroveL10n.t("moodboard.s2.card.edit_note", fallback: "编辑备注") : readOnlyReason)
                    .accessibilityLabel(TroveL10n.t("moodboard.s2.card.edit_note", fallback: "编辑备注"))

                    Button {
                        guard isWritable else {
                            onShowReadOnlyToast()
                            return
                        }
                        onRemove()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 22, height: 22)
                            .background(.black.opacity(0.68), in: Circle())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(!isWritable)
                    .help(isWritable ? TroveL10n.t("moodboard.s2.node.remove", fallback: "从画板移除") : readOnlyReason)
                    .accessibilityLabel(TroveL10n.t("moodboard.s2.node.remove", fallback: "从画板移除"))
                }
                .padding(6)
            }

            if hovered && !node.locked && isWritable {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 20, height: 20)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .padding(5)
                            .gesture(
                                DragGesture(minimumDistance: 1, coordinateSpace: .named(dragCoordinateSpaceName))
                                    .onChanged { val in
                                        resizeDelta = MoodboardDragGeometry.localResizeDelta(
                                            fromViewportTranslation: val.translation,
                                            canvasScale: liveScaleProvider(),
                                            nodeRotationDegrees: node.rotation
                                        )
                                    }
                                    .onEnded { val in
                                        let finalDelta = MoodboardDragGeometry.localResizeDelta(
                                            fromViewportTranslation: val.translation,
                                            canvasScale: liveScaleProvider(),
                                            nodeRotationDegrees: node.rotation
                                        )
                                        let finalSize = resolvedSize(for: finalDelta)
                                        resizeDelta = .zero
                                        onResizeCommit(Double(finalSize.width), Double(finalSize.height))
                                    }
                            )
                            .help(TroveL10n.t("moodboard.s2.card.resize_help", fallback: "拖拽缩放卡片"))
                    }
                }
                .frame(width: liveWidth, height: liveHeight)
            }
        }
        .rotationEffect(.degrees(node.rotation))
        .offset(x: node.x + dragDelta.width, y: node.y + dragDelta.height)
        .onHover { hovered = $0 }
        .simultaneousGesture(
            TapGesture().onEnded {
                guard isWritable else { return }
                onBringToFront()
            }
        )
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .named(dragCoordinateSpaceName))
                .onChanged { val in
                    guard isWritable, !node.locked else { return }
                    dragDelta = MoodboardDragGeometry.canvasDelta(
                        fromViewportTranslation: val.translation,
                        canvasScale: liveScaleProvider()
                    )
                }
                .onEnded { val in
                    guard isWritable, !node.locked else { return }
                    let delta = MoodboardDragGeometry.canvasDelta(
                        fromViewportTranslation: val.translation,
                        canvasScale: liveScaleProvider()
                    )
                    let newX = node.x + Double(delta.width)
                    let newY = node.y + Double(delta.height)
                    dragDelta = .zero
                    onCommitPosition(newX, newY)
                }
        )
        .popover(isPresented: $showNoteEditor) {
            VStack(alignment: .leading, spacing: 10) {
                Text(TroveL10n.t("moodboard.s2.card.note_title", fallback: "卡片备注"))
                    .font(.headline)
                TextField(TroveL10n.t("moodboard.s2.card.note_ph", fallback: "输入灯光、构图或色彩说明…"), text: $noteDraft)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                HStack {
                    Spacer()
                    Button(TroveL10n.t("moodboard.s2.btn.cancel", fallback: "取消")) { showNoteEditor = false }
                    Button(TroveL10n.t("moodboard.s2.btn.save", fallback: "保存")) {
                        guard isWritable else {
                            onShowReadOnlyToast()
                            showNoteEditor = false
                            return
                        }
                        onSaveNote(noteDraft)
                        showNoteEditor = false
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!isWritable)
                }
            }
            .padding(14)
        }
    }

    @ViewBuilder
    private func cardContent(trimmedNote: String) -> some View {
        switch node.kind {
        case .image:
            ZStack(alignment: .bottomLeading) {
                AsyncItemThumbnailView(
                    itemId: node.itemId,
                    path: thumbPath,
                    maxPixel: adaptiveMaxPixel,
                    placeholderIcon: "photo"
                )
                .frame(width: liveWidth, height: liveHeight)

                if !trimmedNote.isEmpty {
                    Text(trimmedNote)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .padding(8)
                }
            }

        case .note:
            let bg = MoodboardCanvasView.colorFromHex(node.colorHex.isEmpty ? "#FEF08A" : node.colorHex)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "note.text")
                        .font(.caption2)
                        .foregroundStyle(.black.opacity(0.6))
                    Text(node.title.isEmpty ? TroveL10n.t("moodboard.s2.note.default_title", fallback: "便签") : node.title)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.black.opacity(0.85))
                        .lineLimit(1)
                }
                Text(trimmedNote.isEmpty ? TroveL10n.t("moodboard.s2.note.empty_placeholder", fallback: "空便签") : trimmedNote)
                    .font(.callout)
                    .foregroundStyle(.black.opacity(0.82))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(12)
            .background(bg)

        case .frame:
            let tint = MoodboardCanvasView.colorFromHex(node.colorHex.isEmpty ? "#BAE6FD" : node.colorHex)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.dashed")
                        .font(.caption2)
                        .foregroundStyle(tint)
                    Text(node.title.isEmpty ? TroveL10n.t("moodboard.s2.frame.default_title", fallback: "分组区域") : node.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(tint.opacity(0.22))
                Spacer()
            }
            .background(tint.opacity(0.10))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(tint.opacity(0.6), style: StrokeStyle(lineWidth: 1.4, dash: [6, 4]))
            )

        case .swatch:
            let hexes = node.colorHex
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: "paintpalette.fill")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.7))
                    Text(node.title.isEmpty ? TroveL10n.t("moodboard.s2.swatch.board_title", fallback: "画板主色卡") : node.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Spacer()
                }
                HStack(spacing: 4) {
                    ForEach(hexes, id: \.self) { hex in
                        VStack(spacing: 3) {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(MoodboardCanvasView.colorFromHex(hex))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            Text(hex)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.75))
                                .lineLimit(1)
                        }
                    }
                }
            }
            .padding(10)
            .background(Color.black.opacity(0.55))

        case .pageExcerpt:
            ZStack(alignment: .bottomLeading) {
                AsyncItemThumbnailView(
                    itemId: node.id,
                    path: node.excerptImagePath ?? thumbPath,
                    maxPixel: adaptiveMaxPixel,
                    placeholderIcon: "book.pages"
                )
                HStack(spacing: 4) {
                    Image(systemName: "book.pages.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.orange)
                    Text(node.title.isEmpty ? TroveL10n.t("moodboard.s2.excerpt.default_title", fallback: "画册摘页") : node.title)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(Color.black.opacity(0.72), in: Capsule())
                .padding(6)
            }
        }
    }
}
