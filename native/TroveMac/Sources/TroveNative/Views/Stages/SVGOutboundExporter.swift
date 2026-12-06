import AppKit
import CoreGraphics
import Foundation
import ImageIO

/// Non-destructive in-memory recolor modes for SVG outbound export (never modifies files on disk).
enum SVGRecolorMode: Equatable, Hashable, Sendable {
    case original
    case monochromeWhite
    case monochromeBlack
    case tintHex(String)

    /// Returns a validated canonical `#RRGGBB` or `#RRGGBBAA` hex color string, or `nil` for `.original` / invalid hex.
    var resolvedHexColor: String? {
        switch self {
        case .original:
            return nil
        case .monochromeWhite:
            return "#FFFFFF"
        case .monochromeBlack:
            return "#000000"
        case .tintHex(let raw):
            return Self.normalizeHex(raw)
        }
    }

    static func normalizeHex(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") {
            s.removeFirst()
        }
        guard s.count == 3 || s.count == 6 || s.count == 8 else { return nil }
        for scalar in s.unicodeScalars {
            let v = scalar.value
            let isHex = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x46)
                || (v >= 0x61 && v <= 0x66)
            if !isHex { return nil }
        }
        let upper = s.uppercased()
        if upper.count == 3 {
            let chars = Array(upper)
            return "#\(chars[0])\(chars[0])\(chars[1])\(chars[1])\(chars[2])\(chars[2])"
        }
        return "#\(upper)"
    }
}

/// Outbound export targets supported by `SVGOutboundExporter`.
enum SVGOutboundFormat: Equatable, Hashable, Sendable {
    case svg
    case reactJSX(componentName: String = "TroveIcon")
    case swiftUI(structName: String = "TroveVectorShape")
    case crispPNG(targetPixelSize: Int = 1024)
}

/// Memory-only non-destructive SVG recolor, code exporter (Clean SVG / React JSX / SwiftUI Shape),
/// crisp Display P3 PNG rasterizer, and `NSPasteboard` outbound bridge.
///
/// Every code/image path passes raw input through `SVGSanitizer.sanitize(_:)` first (fail-closed)
/// and NEVER writes back to the source asset file on disk.
enum SVGOutboundExporter {
    private static let svgPasteboardType = NSPasteboard.PasteboardType("public.svg-image")

    // MARK: - Public File-Path APIs

    static func exportCleanSVG(fromPath path: String, recolor: SVGRecolorMode = .original) -> String? {
        guard let raw = readSafeSVGData(atPath: path) else { return nil }
        return exportCleanSVG(fromData: raw, recolor: recolor)
    }

    /// Returns sanitized (and optionally recolored) UTF-8 SVG bytes for live canvas rasterization
    /// without touching the source file on disk.
    static func recoloredSVGData(fromPath path: String, recolor: SVGRecolorMode) -> Data? {
        guard let raw = readSafeSVGData(atPath: path) else { return nil }
        return recoloredSVGData(fromData: raw, recolor: recolor)
    }

    static func recoloredSVGData(fromData rawData: Data, recolor: SVGRecolorMode) -> Data? {
        guard let sanitized = SVGSanitizer.sanitize(rawData) else { return nil }
        guard let hex = recolor.resolvedHexColor else {
            return sanitized
        }
        guard let root = parseSVGTree(from: sanitized) else { return nil }
        applyRecolor(to: root, hex: hex)
        return serializeCleanSVG(root).data(using: .utf8)
    }

    /// Extracts dominant unique `#RRGGBB` colors from `fill`, `stroke`, `stop-color`, and CSS blocks
    /// inside an SVG file (capped at `maxColors`, ordered by frequency descending).
    static func extractColorPalette(fromPath path: String, maxColors: Int = 12) -> [String] {
        guard let raw = readSafeSVGData(atPath: path) else { return [] }
        return extractColorPalette(fromData: raw, maxColors: maxColors)
    }

    static func extractColorPalette(fromData rawData: Data, maxColors: Int = 12) -> [String] {
        guard maxColors > 0,
              let sanitized = SVGSanitizer.sanitize(rawData),
              let root = parseSVGTree(from: sanitized)
        else { return [] }

        var counts: [String: Int] = [:]
        var firstSeenOrder: [String] = []
        func record(_ rawVal: String) {
            let trimmed = rawVal.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !isPreserveNoneColor(trimmed) else { return }
            let normalized: String?
            if let hex = SVGRecolorMode.normalizeHex(trimmed) {
                normalized = String(hex.prefix(7))
            } else {
                normalized = parseCSSRGBToHex(trimmed)
            }
            guard let hex = normalized else { return }
            if counts[hex] == nil {
                firstSeenOrder.append(hex)
            }
            counts[hex, default: 0] += 1
        }

        func scanCSS(_ css: String) {
            guard let re = cssColorDeclPattern else { return }
            let ns = css as NSString
            for m in re.matches(in: css, options: [], range: NSRange(location: 0, length: ns.length)) {
                guard m.numberOfRanges >= 3, let valRange = Range(m.range(at: 2), in: css) else { continue }
                let rawVal = String(css[valRange])
                    .replacingOccurrences(of: "!important", with: "", options: .caseInsensitive)
                record(rawVal)
            }
        }

        func walk(_ node: SVGNode) {
            if node.localName == "style" && !node.text.isEmpty {
                scanCSS(node.text)
            }
            for (k, v) in node.attrs {
                switch k.lowercased() {
                case "fill", "stroke", "stop-color", "color":
                    record(v)
                case "style":
                    scanCSS(v)
                default:
                    break
                }
            }
            for child in node.children {
                walk(child)
            }
        }

        walk(root)
        let orderIdx = Dictionary(uniqueKeysWithValues: firstSeenOrder.enumerated().map { ($1, $0) })
        let sorted = counts.keys.sorted { a, b in
            let ca = counts[a, default: 0]
            let cb = counts[b, default: 0]
            if ca != cb { return ca > cb }
            return orderIdx[a, default: 0] < orderIdx[b, default: 0]
        }
        return Array(sorted.prefix(maxColors))
    }

    private static let cssRGBPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^rgba?\(\s*(\d{1,3})\s*[,\s]\s*(\d{1,3})\s*[,\s]\s*(\d{1,3})(?:\s*[,/]\s*[0-9.]+%?)?\s*\)$"#,
        options: [.caseInsensitive]
    )

    private static func parseCSSRGBToHex(_ raw: String) -> String? {
        guard let re = cssRGBPattern else { return nil }
        let ns = raw as NSString
        guard let m = re.firstMatch(in: raw, options: [], range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 4,
              let rR = Range(m.range(at: 1), in: raw),
              let gR = Range(m.range(at: 2), in: raw),
              let bR = Range(m.range(at: 3), in: raw),
              let r = Int(raw[rR]), let g = Int(raw[gR]), let b = Int(raw[bR])
        else { return nil }
        return String(format: "#%02X%02X%02X", max(0, min(255, r)), max(0, min(255, g)), max(0, min(255, b)))
    }

    static func exportReactJSX(
        fromPath path: String,
        componentName: String = "TroveIcon",
        recolor: SVGRecolorMode = .original
    ) -> String? {
        guard let raw = readSafeSVGData(atPath: path) else { return nil }
        return exportReactJSX(fromData: raw, componentName: componentName, recolor: recolor)
    }

    static func exportSwiftUIView(
        fromPath path: String,
        structName: String = "TroveVectorShape",
        recolor: SVGRecolorMode = .original
    ) -> String? {
        guard let raw = readSafeSVGData(atPath: path) else { return nil }
        return exportSwiftUIView(fromData: raw, structName: structName, recolor: recolor)
    }

    static func exportCrispPNG(
        fromPath path: String,
        targetPixelSize: Int = 1024,
        recolor: SVGRecolorMode = .original
    ) -> Data? {
        guard let raw = readSafeSVGData(atPath: path) else { return nil }
        return exportCrispPNG(fromData: raw, targetPixelSize: targetPixelSize, recolor: recolor)
    }

    // MARK: - Public In-Memory Data APIs

    static func exportCleanSVG(fromData rawData: Data, recolor: SVGRecolorMode = .original) -> String? {
        guard let sanitized = SVGSanitizer.sanitize(rawData) else { return nil }
        guard let root = parseSVGTree(from: sanitized) else { return nil }
        if let hex = recolor.resolvedHexColor {
            applyRecolor(to: root, hex: hex)
        }
        return serializeCleanSVG(root)
    }

    static func exportReactJSX(
        fromData rawData: Data,
        componentName: String = "TroveIcon",
        recolor: SVGRecolorMode = .original
    ) -> String? {
        guard let sanitized = SVGSanitizer.sanitize(rawData) else { return nil }
        guard let root = parseSVGTree(from: sanitized) else { return nil }
        if let hex = recolor.resolvedHexColor {
            applyRecolor(to: root, hex: hex)
        }
        let safeName = sanitizeIdentifier(componentName, fallback: "TroveIcon")
        let jsxBody = serializeReactJSXNode(root, indentLevel: 2, isRoot: true)
        return """
        import React from "react";

        export function \(safeName)(props) {
          return (
        \(jsxBody)
          );
        }

        export default \(safeName);
        """
    }

    static func exportSwiftUIView(
        fromData rawData: Data,
        structName: String = "TroveVectorShape",
        recolor: SVGRecolorMode = .original
    ) -> String? {
        guard let sanitized = SVGSanitizer.sanitize(rawData) else { return nil }
        guard let root = parseSVGTree(from: sanitized) else { return nil }
        if let hex = recolor.resolvedHexColor {
            applyRecolor(to: root, hex: hex)
        }

        let safeName = sanitizeIdentifier(structName, fallback: "TroveVectorShape")
        let vb = extractViewBox(from: root)
        var idMap: [String: SVGNode] = [:]
        indexNodesById(root, into: &idMap)
        var ops: [SwiftUIPathOp] = []
        var styleSummary = SwiftUIShapeStyleSummary()
        collectSwiftUIPathOps(
            from: root,
            transform: .identity,
            idMap: idMap,
            useDepth: 0,
            into: &ops,
            styleSummary: &styleSummary
        )

        if ops.isEmpty {
            // Safe fallback View template when the SVG contains no vector primitives (e.g. embedded bitmap).
            let aspectStr = formatCGFloat(vb.width / max(1.0, vb.height))
            let tintLine: String = {
                if let hex = recolor.resolvedHexColor, let rgb = hexToUnitRGB(hex) {
                    return "\n            .foregroundStyle(Color(red: \(formatCGFloat(rgb.r)), green: \(formatCGFloat(rgb.g)), blue: \(formatCGFloat(rgb.b))))"
                }
                return ""
            }()
            return """
            import SwiftUI

            struct \(safeName): View {
                var assetName: String = "\(safeName)"

                var body: some View {
                    Image(assetName)
                        .resizable()
                        .renderingMode(.template)
                        .aspectRatio(\(aspectStr), contentMode: .fit)\(tintLine)
                }
            }
            """
        }

        var bodyLines: [String] = []
        bodyLines.reserveCapacity(ops.count + 16)
        bodyLines.append("        let vbMinX: CGFloat = \(formatCGFloat(vb.minX))")
        bodyLines.append("        let vbMinY: CGFloat = \(formatCGFloat(vb.minY))")
        bodyLines.append("        let vbWidth: CGFloat = max(0.0001, \(formatCGFloat(vb.width)))")
        bodyLines.append("        let vbHeight: CGFloat = max(0.0001, \(formatCGFloat(vb.height)))")
        bodyLines.append("        let scale = min(rect.width / vbWidth, rect.height / vbHeight)")
        bodyLines.append("        let ox = rect.minX + (rect.width - vbWidth * scale) * 0.5 - vbMinX * scale")
        bodyLines.append("        let oy = rect.minY + (rect.height - vbHeight * scale) * 0.5 - vbMinY * scale")
        bodyLines.append("        @inline(__always) func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {")
        bodyLines.append("            CGPoint(x: ox + x * scale, y: oy + y * scale)")
        bodyLines.append("        }")
        bodyLines.append("        var path = Path()")

        for op in ops {
            switch op {
            case let .move(x, y):
                bodyLines.append("        path.move(to: pt(\(formatCGFloat(x)), \(formatCGFloat(y))))")
            case let .line(x, y):
                bodyLines.append("        path.addLine(to: pt(\(formatCGFloat(x)), \(formatCGFloat(y))))")
            case let .cubic(x1, y1, x2, y2, x, y):
                bodyLines.append(
                    "        path.addCurve(to: pt(\(formatCGFloat(x)), \(formatCGFloat(y))), control1: pt(\(formatCGFloat(x1)), \(formatCGFloat(y1))), control2: pt(\(formatCGFloat(x2)), \(formatCGFloat(y2))))"
                )
            case let .quad(cx, cy, x, y):
                bodyLines.append(
                    "        path.addQuadCurve(to: pt(\(formatCGFloat(x)), \(formatCGFloat(y))), control: pt(\(formatCGFloat(cx)), \(formatCGFloat(cy))))"
                )
            case let .rect(x, y, w, h, rx, ry):
                if rx > 0 || ry > 0 {
                    bodyLines.append(
                        "        path.addRoundedRect(in: CGRect(x: ox + \(formatCGFloat(x)) * scale, y: oy + \(formatCGFloat(y)) * scale, width: \(formatCGFloat(w)) * scale, height: \(formatCGFloat(h)) * scale), cornerSize: CGSize(width: \(formatCGFloat(rx)) * scale, height: \(formatCGFloat(ry)) * scale))"
                    )
                } else {
                    bodyLines.append(
                        "        path.addRect(CGRect(x: ox + \(formatCGFloat(x)) * scale, y: oy + \(formatCGFloat(y)) * scale, width: \(formatCGFloat(w)) * scale, height: \(formatCGFloat(h)) * scale))"
                    )
                }
            case let .ellipse(x, y, w, h):
                bodyLines.append(
                    "        path.addEllipse(in: CGRect(x: ox + \(formatCGFloat(x)) * scale, y: oy + \(formatCGFloat(y)) * scale, width: \(formatCGFloat(w)) * scale, height: \(formatCGFloat(h)) * scale))"
                )
            case .close:
                bodyLines.append("        path.closeSubpath()")
            }
        }
        bodyLines.append("        return path")

        let shapeCode = """
        import SwiftUI

        struct \(safeName): Shape {
            func path(in rect: CGRect) -> Path {
        \(bodyLines.joined(separator: "\n"))
            }
        }
        """

        let colorExpr: String = {
            if let hex = recolor.resolvedHexColor, let rgb = hexToUnitRGB(hex) {
                return "Color(red: \(formatCGFloat(rgb.r)), green: \(formatCGFloat(rgb.g)), blue: \(formatCGFloat(rgb.b)))"
            }
            return "Color.primary"
        }()

        let shouldEmitWrapper = (recolor.resolvedHexColor != nil) || styleSummary.isStrokeOnly || styleSummary.usesEvenOdd
        if shouldEmitWrapper {
            let paintModifier: String
            if styleSummary.isStrokeOnly {
                let lw = formatCGFloat(max(0.5, styleSummary.strokeWidth))
                let cap = styleSummary.lineCapSwiftUI
                let join = styleSummary.lineJoinSwiftUI
                paintModifier = ".stroke(\(colorExpr), style: StrokeStyle(lineWidth: \(lw), lineCap: .\(cap), lineJoin: .\(join)))"
            } else if styleSummary.usesEvenOdd {
                paintModifier = ".fill(\(colorExpr), style: FillStyle(eoFill: true))"
            } else {
                paintModifier = ".fill(\(colorExpr))"
            }
            return """
            \(shapeCode)

            struct \(safeName)View: View {
                var body: some View {
                    \(safeName)()
                        \(paintModifier)
                        .aspectRatio(\(formatCGFloat(vb.width / max(1.0, vb.height))), contentMode: .fit)
                }
            }
            """
        }
        return shapeCode
    }

    static func exportCrispPNG(
        fromData rawData: Data,
        targetPixelSize: Int = 1024,
        recolor: SVGRecolorMode = .original
    ) -> Data? {
        guard let cleanSVG = exportCleanSVG(fromData: rawData, recolor: recolor),
              let svgData = cleanSVG.data(using: .utf8),
              let cgImage = MediaImageDecoder.rasterizeSVG(data: svgData, targetPixelSize: max(64, min(4096, targetPixelSize)))
        else { return nil }

        guard let mutableData = CFDataCreateMutable(nil, 0),
              let dest = CGImageDestinationCreateWithData(mutableData, "public.png" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }

    // MARK: - Unified NSPasteboard Outbound Copy

    @discardableResult
    static func copyToPasteboard(
        fromPath path: String,
        format: SVGOutboundFormat,
        recolor: SVGRecolorMode = .original,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard let raw = readSafeSVGData(atPath: path) else { return false }
        return copyToPasteboard(fromData: raw, format: format, recolor: recolor, pasteboard: pasteboard)
    }

    @discardableResult
    static func copyToPasteboard(
        fromData rawData: Data,
        format: SVGOutboundFormat,
        recolor: SVGRecolorMode = .original,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        switch format {
        case .svg:
            guard let svg = exportCleanSVG(fromData: rawData, recolor: recolor),
                  let svgBytes = svg.data(using: .utf8)
            else { return false }
            pasteboard.clearContents()
            pasteboard.declareTypes([svgPasteboardType, .string], owner: nil)
            let okData = pasteboard.setData(svgBytes, forType: svgPasteboardType)
            let okStr = pasteboard.setString(svg, forType: .string)
            return okData || okStr

        case .reactJSX(let componentName):
            guard let jsx = exportReactJSX(fromData: rawData, componentName: componentName, recolor: recolor) else {
                return false
            }
            pasteboard.clearContents()
            return pasteboard.setString(jsx, forType: .string)

        case .swiftUI(let structName):
            guard let code = exportSwiftUIView(fromData: rawData, structName: structName, recolor: recolor) else {
                return false
            }
            pasteboard.clearContents()
            return pasteboard.setString(code, forType: .string)

        case .crispPNG(let targetPixelSize):
            guard let pngData = exportCrispPNG(fromData: rawData, targetPixelSize: targetPixelSize, recolor: recolor) else {
                return false
            }
            pasteboard.clearContents()
            pasteboard.declareTypes([.png], owner: nil)
            return pasteboard.setData(pngData, forType: .png)
        }
    }

    // MARK: - Safe File Reading & Lightweight SVG DOM Tree

    private static func readSafeSVGData(atPath path: String) -> Data? {
        guard !ICloudPlatformService.isDataless(path: path) else { return nil }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let sz = attrs[.size] as? NSNumber,
           sz.int64Value <= 0 || sz.int64Value > Int64(SVGSanitizer.defaultMaxBytes)
        {
            return nil
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.isEmpty else {
            return nil
        }
        return data
    }

    private final class SVGNode {
        let name: String
        var attrs: [(key: String, value: String)]
        var children: [SVGNode] = []
        var text: String = ""

        init(name: String, attrs: [(String, String)]) {
            self.name = name
            self.attrs = attrs
        }

        var localName: String {
            let lower = name.lowercased()
            if let idx = lower.lastIndex(of: ":") {
                return String(lower[lower.index(after: idx)...])
            }
            return lower
        }

        func attrValue(_ localKey: String) -> String? {
            let want = localKey.lowercased()
            for (k, v) in attrs {
                let kl = k.lowercased()
                let lk = kl.lastIndex(of: ":").map { String(kl[kl.index(after: $0)...]) } ?? kl
                if lk == want { return v }
            }
            return nil
        }

        func setAttr(_ key: String, value: String) {
            if let idx = attrs.firstIndex(where: { $0.key.lowercased() == key.lowercased() }) {
                attrs[idx].value = value
            } else {
                attrs.append((key, value))
            }
        }
    }

    private final class SVGTreeParserDelegate: NSObject, XMLParserDelegate {
        var root: SVGNode?
        private var stack: [SVGNode] = []

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let ordered = attributeDict.keys.sorted().compactMap { k -> (String, String)? in
                guard let v = attributeDict[k] else { return nil }
                return (k, v)
            }
            let node = SVGNode(name: elementName, attrs: ordered)
            if let parent = stack.last {
                parent.children.append(node)
            } else if root == nil {
                root = node
            }
            stack.append(node)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            stack.last?.text.append(string)
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            if !stack.isEmpty {
                stack.removeLast()
            }
        }
    }

    private static func parseSVGTree(from sanitizedData: Data) -> SVGNode? {
        let parser = XMLParser(data: sanitizedData)
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        let delegate = SVGTreeParserDelegate()
        parser.delegate = delegate
        guard parser.parse(), parser.parserError == nil, let root = delegate.root, root.localName == "svg" else {
            return nil
        }
        return root
    }

    // MARK: - In-Memory Structural Recoloring

    private static func isPreserveNoneColor(_ val: String) -> Bool {
        let lower = val.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.isEmpty || lower == "none" || lower == "transparent" || lower == "inherit"
    }

    private static func applyRecolor(to root: SVGNode, hex: String) {
        // Rewrite root `<svg>` attributes first: if fill is absent and not explicitly `fill="none"`, inject `fill`.
        var rootHasFill = false
        var rootHasStroke = false
        for i in 0..<root.attrs.count {
            let keyLower = root.attrs[i].key.lowercased()
            if keyLower == "fill" {
                rootHasFill = true
                if !isPreserveNoneColor(root.attrs[i].value) {
                    root.attrs[i].value = hex
                }
            } else if keyLower == "stroke" {
                rootHasStroke = true
                if !isPreserveNoneColor(root.attrs[i].value) {
                    root.attrs[i].value = hex
                }
            } else if keyLower == "color" {
                if !isPreserveNoneColor(root.attrs[i].value) {
                    root.attrs[i].value = hex
                }
            } else if keyLower == "style" {
                root.attrs[i].value = recolorCSSBlock(root.attrs[i].value, hex: hex)
            }
        }
        // In SVG, default `fill` is `black` even when `stroke` is present unless `fill="none"` is set.
        // Inject `fill` on `<svg>` whenever `fill` is absent so implicit-black children recolor cleanly.
        if !rootHasFill {
            root.setAttr("fill", value: hex)
        }
        if !rootHasStroke && root.attrValue("color") == nil {
            root.setAttr("color", value: hex)
        }

        func walk(_ node: SVGNode) {
            if node.localName == "style" && !node.text.isEmpty {
                node.text = recolorCSSBlock(node.text, hex: hex)
            }
            for i in 0..<node.attrs.count {
                let keyLower = node.attrs[i].key.lowercased()
                switch keyLower {
                case "fill", "stroke", "stop-color", "color":
                    if !isPreserveNoneColor(node.attrs[i].value) {
                        node.attrs[i].value = hex
                    }
                case "style":
                    node.attrs[i].value = recolorCSSBlock(node.attrs[i].value, hex: hex)
                default:
                    break
                }
            }
            for child in node.children {
                walk(child)
            }
        }

        for child in root.children {
            walk(child)
        }
    }

    private static let cssColorDeclPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_-])(fill|stroke|stop-color|color)\s*:\s*([^;}\r\n]+)"#,
        options: [.caseInsensitive]
    )

    private static func recolorCSSBlock(_ css: String, hex: String) -> String {
        guard let re = cssColorDeclPattern else { return css }
        let ns = css as NSString
        let matches = re.matches(in: css, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return css }

        var result = css
        for m in matches.reversed() {
            guard m.numberOfRanges >= 3,
                  let propRange = Range(m.range(at: 1), in: result),
                  let valRange = Range(m.range(at: 2), in: result),
                  let fullRange = Range(m.range(at: 0), in: result)
            else { continue }
            let prop = String(result[propRange])
            let rawVal = String(result[valRange])
            let cleanedVal = rawVal.replacingOccurrences(of: "!important", with: "", options: .caseInsensitive)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if isPreserveNoneColor(cleanedVal) {
                continue
            }
            let hasImportant = rawVal.lowercased().contains("!important")
            let replacement = hasImportant ? "\(prop): \(hex) !important" : "\(prop): \(hex)"
            result.replaceSubrange(fullRange, with: replacement)
        }
        return result
    }

    // MARK: - Clean SVG Serialization

    private static func serializeCleanSVG(_ root: SVGNode) -> String {
        var out = ""
        serializeSVGNode(root, into: &out)
        return out
    }

    private static func serializeSVGNode(_ node: SVGNode, into out: inout String) {
        out.append("<")
        out.append(node.name)
        for (k, v) in node.attrs {
            out.append(" ")
            out.append(k)
            out.append("=\"")
            out.append(xmlEscapeAttr(v))
            out.append("\"")
        }
        let trimmedText = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if node.children.isEmpty && trimmedText.isEmpty {
            out.append("/>")
            return
        }
        out.append(">")
        if !trimmedText.isEmpty {
            out.append(xmlEscapeText(node.text))
        }
        for child in node.children {
            serializeSVGNode(child, into: &out)
        }
        out.append("</")
        out.append(node.name)
        out.append(">")
    }

    // MARK: - React JSX Serialization

    private static let jsxSpecialAttrMap: [String: String] = [
        "class": "className",
        "for": "htmlFor",
        "tabindex": "tabIndex",
        "readonly": "readOnly",
        "xlink:href": "xlinkHref",
        "xlink:title": "xlinkTitle",
        "xlink:role": "xlinkRole",
        "xlink:type": "xlinkType",
        "xlink:show": "xlinkShow",
        "xml:space": "xmlSpace",
        "xml:lang": "xmlLang",
        "xml:base": "xmlBase",
    ]

    private static func toJSXAttributeName(_ raw: String) -> String? {
        let lower = raw.lowercased()
        if lower == "xmlns:xlink" { return nil }
        if lower == "xmlns" { return "xmlns" }
        if let mapped = jsxSpecialAttrMap[lower] { return mapped }
        if lower.hasPrefix("data-") || lower.hasPrefix("aria-") { return lower }
        if !raw.contains("-") && !raw.contains(":") { return raw }

        // Convert kebab-case or namespace:attr to React camelCase (`stroke-width` -> `strokeWidth`).
        let parts = raw.split(whereSeparator: { $0 == "-" || $0 == ":" })
        guard let first = parts.first else { return raw }
        var out = String(first)
        for part in parts.dropFirst() {
            guard let c = part.first else { continue }
            out.append(c.uppercased())
            out.append(String(part.dropFirst()))
        }
        return out
    }

    private static func styleStringToJSXObject(_ style: String) -> String? {
        var pairs: [String] = []
        for rawDecl in style.split(separator: ";") {
            let trimmed = rawDecl.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let propRaw = String(trimmed[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
            let valRaw = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !propRaw.isEmpty, !valRaw.isEmpty, let jsProp = toJSXAttributeName(propRaw) else { continue }
            let escapedVal = valRaw
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            pairs.append("\(jsProp): \"\(escapedVal)\"")
        }
        guard !pairs.isEmpty else { return nil }
        return "{ \(pairs.joined(separator: ", ")) }"
    }

    private static func serializeReactJSXNode(_ node: SVGNode, indentLevel: Int, isRoot: Bool) -> String {
        let indent = String(repeating: "  ", count: indentLevel)
        var attrParts: [String] = []
        for (k, v) in node.attrs {
            let kl = k.lowercased()
            if kl == "style" {
                if let obj = styleStringToJSXObject(v) {
                    attrParts.append("style={\(obj)}")
                }
                continue
            }
            guard let jsxKey = toJSXAttributeName(k) else { continue }
            let escaped = v
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "\"", with: "&quot;")
            attrParts.append("\(jsxKey)=\"\(escaped)\"")
        }
        if isRoot {
            attrParts.append("{...props}")
        }

        let openTag = attrParts.isEmpty ? "<\(node.name)" : "<\(node.name) \(attrParts.joined(separator: " "))"
        let trimmedText = node.text.trimmingCharacters(in: .whitespacesAndNewlines)

        if node.children.isEmpty && trimmedText.isEmpty {
            return "\(indent)\(openTag) />"
        }

        var lines: [String] = ["\(indent)\(openTag)>"]
        if !trimmedText.isEmpty {
            if node.localName == "style" {
                let safeCSS = trimmedText
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "`", with: "\\`")
                    .replacingOccurrences(of: "${", with: "\\${")
                lines.append("\(indent)  {`\(safeCSS)`}")
            } else {
                lines.append("\(indent)  \(xmlEscapeText(trimmedText))")
            }
        }
        for child in node.children {
            lines.append(serializeReactJSXNode(child, indentLevel: indentLevel + 1, isRoot: false))
        }
        lines.append("\(indent)</\(node.name)>")
        return lines.joined(separator: "\n")
    }

    // MARK: - SwiftUI Shape Geometry Extraction (`viewBox` + `<path d>` + Basic Primitives)

    private struct SVGViewBox {
        let minX: CGFloat
        let minY: CGFloat
        let width: CGFloat
        let height: CGFloat
    }

    private enum SwiftUIPathOp {
        case move(CGFloat, CGFloat)
        case line(CGFloat, CGFloat)
        case cubic(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)
        case quad(CGFloat, CGFloat, CGFloat, CGFloat)
        case rect(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)
        case ellipse(CGFloat, CGFloat, CGFloat, CGFloat)
        case close
    }

    private static func extractViewBox(from root: SVGNode) -> SVGViewBox {
        if let vbStr = root.attrValue("viewbox") {
            let nums = parseNumberList(vbStr)
            if nums.count >= 4, nums[2] > 0, nums[3] > 0 {
                return SVGViewBox(minX: nums[0], minY: nums[1], width: nums[2], height: nums[3])
            }
        }
        let w = root.attrValue("width").flatMap(parseLength) ?? 24.0
        let h = root.attrValue("height").flatMap(parseLength) ?? 24.0
        return SVGViewBox(minX: 0, minY: 0, width: max(1.0, w), height: max(1.0, h))
    }

    private struct SwiftUIShapeStyleSummary {
        var sawFilledShape = false
        var sawStrokedShape = false
        var usesEvenOdd = false
        var strokeWidth: CGFloat = 2.0
        var lineCap: String = "round"
        var lineJoin: String = "round"

        var isStrokeOnly: Bool { sawStrokedShape && !sawFilledShape }

        var lineCapSwiftUI: String {
            switch lineCap.lowercased() {
            case "butt": return "butt"
            case "square": return "square"
            default: return "round"
            }
        }

        var lineJoinSwiftUI: String {
            switch lineJoin.lowercased() {
            case "miter": return "miter"
            case "bevel": return "bevel"
            default: return "round"
            }
        }
    }

    private static let maxSwiftUIPathOps = 20_000

    private static func indexNodesById(_ node: SVGNode, into map: inout [String: SVGNode]) {
        if let id = node.attrValue("id"), !id.isEmpty, map.count < 2048 {
            map[id] = node
        }
        for child in node.children {
            indexNodesById(child, into: &map)
        }
    }

    private static let svgTransformRegex = try? NSRegularExpression(
        pattern: #"(matrix|translate|scale|rotate|skewX|skewY)\s*\(([^)]*)\)"#,
        options: [.caseInsensitive]
    )

    private static func parseSVGTransform(_ raw: String?) -> CGAffineTransform {
        guard let raw, !raw.isEmpty, let re = svgTransformRegex else { return .identity }
        let ns = raw as NSString
        var combined = CGAffineTransform.identity
        for m in re.matches(in: raw, options: [], range: NSRange(location: 0, length: ns.length)) {
            guard m.numberOfRanges >= 3,
                  let fnR = Range(m.range(at: 1), in: raw),
                  let argsR = Range(m.range(at: 2), in: raw)
            else { continue }
            let fn = raw[fnR].lowercased()
            let nums = parseNumberList(String(raw[argsR]))
            var step = CGAffineTransform.identity
            switch fn {
            case "matrix" where nums.count >= 6:
                step = CGAffineTransform(a: nums[0], b: nums[1], c: nums[2], d: nums[3], tx: nums[4], ty: nums[5])
            case "translate" where !nums.isEmpty:
                let tx = nums[0]
                let ty = nums.count >= 2 ? nums[1] : 0
                step = CGAffineTransform(translationX: tx, y: ty)
            case "scale" where !nums.isEmpty:
                let sx = nums[0]
                let sy = nums.count >= 2 ? nums[1] : sx
                step = CGAffineTransform(scaleX: sx, y: sy)
            case "rotate" where !nums.isEmpty:
                let rad = nums[0] * .pi / 180.0
                if nums.count >= 3 {
                    let cx = nums[1], cy = nums[2]
                    step = CGAffineTransform(translationX: cx, y: cy)
                        .rotated(by: rad)
                        .translatedBy(x: -cx, y: -cy)
                } else {
                    step = CGAffineTransform(rotationAngle: rad)
                }
            case "skewx" where !nums.isEmpty:
                let rad = nums[0] * .pi / 180.0
                step = CGAffineTransform(a: 1, b: 0, c: tan(rad), d: 1, tx: 0, ty: 0)
            case "skewy" where !nums.isEmpty:
                let rad = nums[0] * .pi / 180.0
                step = CGAffineTransform(a: 1, b: tan(rad), c: 0, d: 1, tx: 0, ty: 0)
            default:
                continue
            }
            // SVG applies transforms right-to-left: combined = step * combined (in CoreGraphics row-vector convention).
            combined = step.concatenating(combined)
        }
        return combined
    }

    @inline(__always)
    private static func isAxisAlignedNoFlip(_ t: CGAffineTransform) -> Bool {
        abs(t.b) < 1e-6 && abs(t.c) < 1e-6 && t.a > 0 && t.d > 0
    }

    private static func appendTransformedOps(
        _ rawOps: [SwiftUIPathOp],
        transform t: CGAffineTransform,
        into out: inout [SwiftUIPathOp]
    ) {
        guard !rawOps.isEmpty, out.count < maxSwiftUIPathOps else { return }
        if t.isIdentity {
            out.append(contentsOf: rawOps.prefix(maxSwiftUIPathOps - out.count))
            return
        }
        @inline(__always) func tx(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: x, y: y).applying(t)
        }
        for op in rawOps {
            if out.count >= maxSwiftUIPathOps { break }
            switch op {
            case let .move(x, y):
                let p = tx(x, y)
                out.append(.move(p.x, p.y))
            case let .line(x, y):
                let p = tx(x, y)
                out.append(.line(p.x, p.y))
            case let .cubic(x1, y1, x2, y2, x, y):
                let p1 = tx(x1, y1), p2 = tx(x2, y2), p = tx(x, y)
                out.append(.cubic(p1.x, p1.y, p2.x, p2.y, p.x, p.y))
            case let .quad(cx, cy, x, y):
                let c = tx(cx, cy), p = tx(x, y)
                out.append(.quad(c.x, c.y, p.x, p.y))
            case let .rect(x, y, w, h, rx, ry):
                if isAxisAlignedNoFlip(t) {
                    let o = tx(x, y)
                    out.append(.rect(o.x, o.y, w * t.a, h * t.d, rx * t.a, ry * t.d))
                } else {
                    // Emit transformed 4-corner polygon (or rounded-corner cubics) for rotated/skewed rects.
                    let rxC = min(rx, w * 0.5)
                    let ryC = min(ry, h * 0.5)
                    if rxC > 0 || ryC > 0 {
                        let k: CGFloat = 0.5522847498
                        let kx = rxC * k, ky = ryC * k
                        let p0 = tx(x + rxC, y)
                        let p1 = tx(x + w - rxC, y)
                        let p2 = tx(x + w, y + ryC)
                        let p3 = tx(x + w, y + h - ryC)
                        let p4 = tx(x + w - rxC, y + h)
                        let p5 = tx(x + rxC, y + h)
                        let p6 = tx(x, y + h - ryC)
                        let p7 = tx(x, y + ryC)
                        out.append(.move(p0.x, p0.y))
                        out.append(.line(p1.x, p1.y))
                        let c1a = tx(x + w - rxC + kx, y), c1b = tx(x + w, y + ryC - ky)
                        out.append(.cubic(c1a.x, c1a.y, c1b.x, c1b.y, p2.x, p2.y))
                        out.append(.line(p3.x, p3.y))
                        let c2a = tx(x + w, y + h - ryC + ky), c2b = tx(x + w - rxC + kx, y + h)
                        out.append(.cubic(c2a.x, c2a.y, c2b.x, c2b.y, p4.x, p4.y))
                        out.append(.line(p5.x, p5.y))
                        let c3a = tx(x + rxC - kx, y + h), c3b = tx(x, y + h - ryC + ky)
                        out.append(.cubic(c3a.x, c3a.y, c3b.x, c3b.y, p6.x, p6.y))
                        out.append(.line(p7.x, p7.y))
                        let c4a = tx(x, y + ryC - ky), c4b = tx(x + rxC - kx, y)
                        out.append(.cubic(c4a.x, c4a.y, c4b.x, c4b.y, p0.x, p0.y))
                        out.append(.close)
                    } else {
                        let a = tx(x, y), b = tx(x + w, y), c = tx(x + w, y + h), d = tx(x, y + h)
                        out.append(.move(a.x, a.y))
                        out.append(.line(b.x, b.y))
                        out.append(.line(c.x, c.y))
                        out.append(.line(d.x, d.y))
                        out.append(.close)
                    }
                }
            case let .ellipse(x, y, w, h):
                if isAxisAlignedNoFlip(t) {
                    let o = tx(x, y)
                    out.append(.ellipse(o.x, o.y, w * t.a, h * t.d))
                } else {
                    let rx = w * 0.5, ry = h * 0.5
                    let cx = x + rx, cy = y + ry
                    let k: CGFloat = 0.5522847498
                    let kx = rx * k, ky = ry * k
                    let top = tx(cx, cy - ry)
                    let right = tx(cx + rx, cy)
                    let bottom = tx(cx, cy + ry)
                    let left = tx(cx - rx, cy)
                    out.append(.move(top.x, top.y))
                    let c1a = tx(cx + kx, cy - ry), c1b = tx(cx + rx, cy - ky)
                    out.append(.cubic(c1a.x, c1a.y, c1b.x, c1b.y, right.x, right.y))
                    let c2a = tx(cx + rx, cy + ky), c2b = tx(cx + kx, cy + ry)
                    out.append(.cubic(c2a.x, c2a.y, c2b.x, c2b.y, bottom.x, bottom.y))
                    let c3a = tx(cx - kx, cy + ry), c3b = tx(cx - rx, cy + ky)
                    out.append(.cubic(c3a.x, c3a.y, c3b.x, c3b.y, left.x, left.y))
                    let c4a = tx(cx - rx, cy - ky), c4b = tx(cx - kx, cy - ry)
                    out.append(.cubic(c4a.x, c4a.y, c4b.x, c4b.y, top.x, top.y))
                    out.append(.close)
                }
            case .close:
                out.append(.close)
            }
        }
    }

    private static func recordShapePaintHints(
        node: SVGNode,
        inheritedFillNone: Bool,
        inheritedStroke: Bool,
        into summary: inout SwiftUIShapeStyleSummary
    ) {
        let localFill = node.attrValue("fill")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let localStroke = node.attrValue("stroke")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveFillNone = (localFill == "none" || localFill == "transparent")
            || (localFill == nil && inheritedFillNone)
        let effectiveStroke = (localStroke != nil && localStroke != "none" && localStroke != "transparent")
            || (localStroke == nil && inheritedStroke)
        if !effectiveFillNone {
            summary.sawFilledShape = true
        }
        if effectiveStroke {
            summary.sawStrokedShape = true
        }
        if let fr = node.attrValue("fill-rule")?.lowercased(), fr == "evenodd" {
            summary.usesEvenOdd = true
        }
        if let sw = node.attrValue("stroke-width").flatMap(parseLength), sw > 0 {
            summary.strokeWidth = sw
        }
        if let cap = node.attrValue("stroke-linecap"), !cap.isEmpty {
            summary.lineCap = cap
        }
        if let join = node.attrValue("stroke-linejoin"), !join.isEmpty {
            summary.lineJoin = join
        }
    }

    private static func collectSwiftUIPathOps(
        from node: SVGNode,
        transform parentTransform: CGAffineTransform,
        idMap: [String: SVGNode],
        useDepth: Int,
        inheritedFillNone: Bool = false,
        inheritedStroke: Bool = false,
        into ops: inout [SwiftUIPathOp],
        styleSummary: inout SwiftUIShapeStyleSummary
    ) {
        guard ops.count < maxSwiftUIPathOps else { return }
        let local = node.localName
        if local == "defs" || local == "clippath" || local == "mask" || local == "symbol" || local == "style" {
            return
        }

        let localTransform = parseSVGTransform(node.attrValue("transform"))
        let currentTransform = localTransform.concatenating(parentTransform)

        let ownFill = node.attrValue("fill")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ownStroke = node.attrValue("stroke")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let nextFillNone: Bool = {
            if let f = ownFill { return f == "none" || f == "transparent" }
            return inheritedFillNone
        }()
        let nextStroke: Bool = {
            if let s = ownStroke { return s != "none" && s != "transparent" }
            return inheritedStroke
        }()
        if let fr = node.attrValue("fill-rule")?.lowercased(), fr == "evenodd" {
            styleSummary.usesEvenOdd = true
        }
        if let sw = node.attrValue("stroke-width").flatMap(parseLength), sw > 0 {
            styleSummary.strokeWidth = sw
        }
        if let cap = node.attrValue("stroke-linecap"), !cap.isEmpty {
            styleSummary.lineCap = cap
        }
        if let join = node.attrValue("stroke-linejoin"), !join.isEmpty {
            styleSummary.lineJoin = join
        }

        var localOps: [SwiftUIPathOp] = []
        switch local {
        case "use":
            if useDepth < 8,
               let href = (node.attrValue("href") ?? node.attrValue("xlink:href"))?.trimmingCharacters(in: .whitespacesAndNewlines),
               href.hasPrefix("#")
            {
                let targetId = String(href.dropFirst())
                if let targetNode = idMap[targetId] {
                    let ux = node.attrValue("x").flatMap(parseLength) ?? 0
                    let uy = node.attrValue("y").flatMap(parseLength) ?? 0
                    let useT = CGAffineTransform(translationX: ux, y: uy).concatenating(currentTransform)
                    if targetNode.localName == "symbol" {
                        for symChild in targetNode.children {
                            collectSwiftUIPathOps(
                                from: symChild,
                                transform: useT,
                                idMap: idMap,
                                useDepth: useDepth + 1,
                                inheritedFillNone: nextFillNone,
                                inheritedStroke: nextStroke,
                                into: &ops,
                                styleSummary: &styleSummary
                            )
                        }
                    } else {
                        collectSwiftUIPathOps(
                            from: targetNode,
                            transform: useT,
                            idMap: idMap,
                            useDepth: useDepth + 1,
                            inheritedFillNone: nextFillNone,
                            inheritedStroke: nextStroke,
                            into: &ops,
                            styleSummary: &styleSummary
                        )
                    }
                }
            }
        case "path":
            if let d = node.attrValue("d"), !d.isEmpty {
                parseSVGPathData(d, into: &localOps)
                recordShapePaintHints(node: node, inheritedFillNone: inheritedFillNone, inheritedStroke: inheritedStroke, into: &styleSummary)
            }
        case "rect":
            let x = node.attrValue("x").flatMap(parseLength) ?? 0
            let y = node.attrValue("y").flatMap(parseLength) ?? 0
            let w = node.attrValue("width").flatMap(parseLength) ?? 0
            let h = node.attrValue("height").flatMap(parseLength) ?? 0
            let rx = node.attrValue("rx").flatMap(parseLength) ?? 0
            let ry = node.attrValue("ry").flatMap(parseLength) ?? rx
            if w > 0 && h > 0 {
                localOps.append(.rect(x, y, w, h, rx, ry))
                recordShapePaintHints(node: node, inheritedFillNone: inheritedFillNone, inheritedStroke: inheritedStroke, into: &styleSummary)
            }
        case "circle":
            let cx = node.attrValue("cx").flatMap(parseLength) ?? 0
            let cy = node.attrValue("cy").flatMap(parseLength) ?? 0
            let r = node.attrValue("r").flatMap(parseLength) ?? 0
            if r > 0 {
                localOps.append(.ellipse(cx - r, cy - r, r * 2, r * 2))
                recordShapePaintHints(node: node, inheritedFillNone: inheritedFillNone, inheritedStroke: inheritedStroke, into: &styleSummary)
            }
        case "ellipse":
            let cx = node.attrValue("cx").flatMap(parseLength) ?? 0
            let cy = node.attrValue("cy").flatMap(parseLength) ?? 0
            let rx = node.attrValue("rx").flatMap(parseLength) ?? 0
            let ry = node.attrValue("ry").flatMap(parseLength) ?? 0
            if rx > 0 && ry > 0 {
                localOps.append(.ellipse(cx - rx, cy - ry, rx * 2, ry * 2))
                recordShapePaintHints(node: node, inheritedFillNone: inheritedFillNone, inheritedStroke: inheritedStroke, into: &styleSummary)
            }
        case "line":
            let x1 = node.attrValue("x1").flatMap(parseLength) ?? 0
            let y1 = node.attrValue("y1").flatMap(parseLength) ?? 0
            let x2 = node.attrValue("x2").flatMap(parseLength) ?? 0
            let y2 = node.attrValue("y2").flatMap(parseLength) ?? 0
            localOps.append(.move(x1, y1))
            localOps.append(.line(x2, y2))
            styleSummary.sawStrokedShape = true
        case "polygon", "polyline":
            if let ptsStr = node.attrValue("points") {
                let nums = parseNumberList(ptsStr)
                if nums.count >= 4 {
                    localOps.append(.move(nums[0], nums[1]))
                    var i = 2
                    while i + 1 < nums.count {
                        localOps.append(.line(nums[i], nums[i + 1]))
                        i += 2
                    }
                    if local == "polygon" {
                        localOps.append(.close)
                    }
                    recordShapePaintHints(node: node, inheritedFillNone: inheritedFillNone, inheritedStroke: inheritedStroke, into: &styleSummary)
                }
            }
        default:
            break
        }

        if !localOps.isEmpty {
            appendTransformedOps(localOps, transform: currentTransform, into: &ops)
        }

        for child in node.children {
            collectSwiftUIPathOps(
                from: child,
                transform: currentTransform,
                idMap: idMap,
                useDepth: useDepth,
                inheritedFillNone: nextFillNone,
                inheritedStroke: nextStroke,
                into: &ops,
                styleSummary: &styleSummary
            )
        }
    }

    /// Parses SVG `<path d="...">` commands (`M/m`, `L/l`, `H/h`, `V/v`, `C/c`, `S/s`, `Q/q`, `T/t`, `A/a`, `Z/z`)
    /// into absolute SwiftUI `Path` operations.
    private static func parseSVGPathData(_ d: String, into ops: inout [SwiftUIPathOp]) {
        let chars = Array(d.unicodeScalars)
        let n = chars.count
        var i = 0

        func skipSep() {
            while i < n {
                let v = chars[i].value
                if v == 0x20 || v == 0x09 || v == 0x0A || v == 0x0D || v == 0x2C {
                    i += 1
                } else {
                    break
                }
            }
        }

        func isCommand(_ s: UnicodeScalar) -> Bool {
            switch s {
            case "M", "m", "L", "l", "H", "h", "V", "v", "C", "c", "S", "s", "Q", "q", "T", "t", "A", "a", "Z", "z":
                return true
            default:
                return false
            }
        }

        func nextNumber() -> CGFloat? {
            skipSep()
            guard i < n, !isCommand(chars[i]) else { return nil }
            let start = i
            if chars[i] == "+" || chars[i] == "-" {
                i += 1
            }
            var sawDigit = false
            while i < n && chars[i].value >= 0x30 && chars[i].value <= 0x39 {
                sawDigit = true
                i += 1
            }
            if i < n && chars[i] == "." {
                i += 1
                while i < n && chars[i].value >= 0x30 && chars[i].value <= 0x39 {
                    sawDigit = true
                    i += 1
                }
            }
            guard sawDigit else {
                i = start
                return nil
            }
            if i < n && (chars[i] == "e" || chars[i] == "E") {
                let expStart = i
                i += 1
                if i < n && (chars[i] == "+" || chars[i] == "-") {
                    i += 1
                }
                var sawExpDigit = false
                while i < n && chars[i].value >= 0x30 && chars[i].value <= 0x39 {
                    sawExpDigit = true
                    i += 1
                }
                if !sawExpDigit {
                    i = expStart
                }
            }
            let str = String(String.UnicodeScalarView(chars[start..<i]))
            guard let dbl = Double(str), dbl.isFinite else { return nil }
            return CGFloat(dbl)
        }

        func nextFlag() -> Bool? {
            skipSep()
            guard i < n else { return nil }
            if chars[i] == "0" {
                i += 1
                return false
            }
            if chars[i] == "1" {
                i += 1
                return true
            }
            return nil
        }

        var curX: CGFloat = 0
        var curY: CGFloat = 0
        var startX: CGFloat = 0
        var startY: CGFloat = 0
        var lastCtrlX: CGFloat = 0
        var lastCtrlY: CGFloat = 0
        var lastCmd: UnicodeScalar = " "
        var cmd: UnicodeScalar = " "

        while i < n {
            skipSep()
            guard i < n else { break }
            if isCommand(chars[i]) {
                cmd = chars[i]
                i += 1
            } else if cmd == " " {
                break
            }

            switch cmd {
            case "M", "m":
                let isRel = (cmd == "m")
                guard let x0 = nextNumber(), let y0 = nextNumber() else { cmd = " "; continue }
                curX = isRel ? curX + x0 : x0
                curY = isRel ? curY + y0 : y0
                startX = curX
                startY = curY
                ops.append(.move(curX, curY))
                lastCmd = cmd
                // Subsequent coordinate pairs after M/m are implicit L/l per SVG spec.
                cmd = isRel ? "l" : "L"

            case "L", "l":
                let isRel = (cmd == "l")
                guard let x = nextNumber(), let y = nextNumber() else { cmd = " "; continue }
                curX = isRel ? curX + x : x
                curY = isRel ? curY + y : y
                ops.append(.line(curX, curY))
                lastCmd = cmd

            case "H", "h":
                let isRel = (cmd == "h")
                guard let x = nextNumber() else { cmd = " "; continue }
                curX = isRel ? curX + x : x
                ops.append(.line(curX, curY))
                lastCmd = cmd

            case "V", "v":
                let isRel = (cmd == "v")
                guard let y = nextNumber() else { cmd = " "; continue }
                curY = isRel ? curY + y : y
                ops.append(.line(curX, curY))
                lastCmd = cmd

            case "C", "c":
                let isRel = (cmd == "c")
                guard let x1 = nextNumber(), let y1 = nextNumber(),
                      let x2 = nextNumber(), let y2 = nextNumber(),
                      let x = nextNumber(), let y = nextNumber()
                else { cmd = " "; continue }
                let ax1 = isRel ? curX + x1 : x1
                let ay1 = isRel ? curY + y1 : y1
                let ax2 = isRel ? curX + x2 : x2
                let ay2 = isRel ? curY + y2 : y2
                let ax = isRel ? curX + x : x
                let ay = isRel ? curY + y : y
                ops.append(.cubic(ax1, ay1, ax2, ay2, ax, ay))
                lastCtrlX = ax2
                lastCtrlY = ay2
                curX = ax
                curY = ay
                lastCmd = cmd

            case "S", "s":
                let isRel = (cmd == "s")
                guard let x2 = nextNumber(), let y2 = nextNumber(),
                      let x = nextNumber(), let y = nextNumber()
                else { cmd = " "; continue }
                let hasPrevCubic = (lastCmd == "C" || lastCmd == "c" || lastCmd == "S" || lastCmd == "s")
                let ax1 = hasPrevCubic ? (2 * curX - lastCtrlX) : curX
                let ay1 = hasPrevCubic ? (2 * curY - lastCtrlY) : curY
                let ax2 = isRel ? curX + x2 : x2
                let ay2 = isRel ? curY + y2 : y2
                let ax = isRel ? curX + x : x
                let ay = isRel ? curY + y : y
                ops.append(.cubic(ax1, ay1, ax2, ay2, ax, ay))
                lastCtrlX = ax2
                lastCtrlY = ay2
                curX = ax
                curY = ay
                lastCmd = cmd

            case "Q", "q":
                let isRel = (cmd == "q")
                guard let cx = nextNumber(), let cy = nextNumber(),
                      let x = nextNumber(), let y = nextNumber()
                else { cmd = " "; continue }
                let acx = isRel ? curX + cx : cx
                let acy = isRel ? curY + cy : cy
                let ax = isRel ? curX + x : x
                let ay = isRel ? curY + y : y
                ops.append(.quad(acx, acy, ax, ay))
                lastCtrlX = acx
                lastCtrlY = acy
                curX = ax
                curY = ay
                lastCmd = cmd

            case "T", "t":
                let isRel = (cmd == "t")
                guard let x = nextNumber(), let y = nextNumber() else { cmd = " "; continue }
                let hasPrevQuad = (lastCmd == "Q" || lastCmd == "q" || lastCmd == "T" || lastCmd == "t")
                let acx = hasPrevQuad ? (2 * curX - lastCtrlX) : curX
                let acy = hasPrevQuad ? (2 * curY - lastCtrlY) : curY
                let ax = isRel ? curX + x : x
                let ay = isRel ? curY + y : y
                ops.append(.quad(acx, acy, ax, ay))
                lastCtrlX = acx
                lastCtrlY = acy
                curX = ax
                curY = ay
                lastCmd = cmd

            case "A", "a":
                let isRel = (cmd == "a")
                guard let rx = nextNumber(), let ry = nextNumber(),
                      let xRotDeg = nextNumber(),
                      let largeArc = nextFlag(), let sweep = nextFlag(),
                      let x = nextNumber(), let y = nextNumber()
                else { cmd = " "; continue }
                let ax = isRel ? curX + x : x
                let ay = isRel ? curY + y : y
                appendSVGArcAsCubics(
                    fromX: curX, fromY: curY,
                    rxIn: rx, ryIn: ry,
                    xAxisRotationDeg: xRotDeg,
                    largeArc: largeArc, sweep: sweep,
                    toX: ax, toY: ay,
                    into: &ops
                )
                curX = ax
                curY = ay
                lastCmd = cmd

            case "Z", "z":
                ops.append(.close)
                curX = startX
                curY = startY
                lastCmd = cmd
                cmd = " "

            default:
                break
            }
        }
    }

    /// Converts an SVG elliptical arc command into exact cubic Bezier segments per SVG 1.1 Appendix F.6.
    private static func appendSVGArcAsCubics(
        fromX x1: CGFloat, fromY y1: CGFloat,
        rxIn: CGFloat, ryIn: CGFloat,
        xAxisRotationDeg: CGFloat,
        largeArc: Bool, sweep: Bool,
        toX x2: CGFloat, toY y2: CGFloat,
        into ops: inout [SwiftUIPathOp]
    ) {
        if abs(x1 - x2) < 1e-6 && abs(y1 - y2) < 1e-6 { return }
        var rx = abs(rxIn)
        var ry = abs(ryIn)
        if rx < 1e-6 || ry < 1e-6 {
            ops.append(.line(x2, y2))
            return
        }

        let phi = Double(xAxisRotationDeg) * .pi / 180.0
        let cosPhi = cos(phi)
        let sinPhi = sin(phi)

        let dx2 = Double(x1 - x2) * 0.5
        let dy2 = Double(y1 - y2) * 0.5
        let x1p = cosPhi * dx2 + sinPhi * dy2
        let y1p = -sinPhi * dx2 + cosPhi * dy2

        var rxd = Double(rx)
        var ryd = Double(ry)
        let lambda = (x1p * x1p) / (rxd * rxd) + (y1p * y1p) / (ryd * ryd)
        if lambda > 1.0 {
            let s = sqrt(lambda)
            rxd *= s
            ryd *= s
            rx = CGFloat(rxd)
            ry = CGFloat(ryd)
        }

        let num = max(0.0, rxd * rxd * ryd * ryd - rxd * rxd * y1p * y1p - ryd * ryd * x1p * x1p)
        let den = max(1e-12, rxd * rxd * y1p * y1p + ryd * ryd * x1p * x1p)
        let sign: Double = (largeArc == sweep) ? -1.0 : 1.0
        let coef = sign * sqrt(num / den)
        let cxp = coef * (rxd * y1p / ryd)
        let cyp = coef * (-ryd * x1p / rxd)

        let cx = cosPhi * cxp - sinPhi * cyp + Double(x1 + x2) * 0.5
        let cy = sinPhi * cxp + cosPhi * cyp + Double(y1 + y2) * 0.5

        func vecAngle(_ ux: Double, _ uy: Double, _ vx: Double, _ vy: Double) -> Double {
            let dot = ux * vx + uy * vy
            let mag = max(1e-12, sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy)))
            let clamped = max(-1.0, min(1.0, dot / mag))
            let a = acos(clamped)
            return (ux * vy - uy * vx) < 0 ? -a : a
        }

        let vx1 = (x1p - cxp) / rxd
        let vy1 = (y1p - cyp) / ryd
        let vx2 = (-x1p - cxp) / rxd
        let vy2 = (-y1p - cyp) / ryd

        let theta1 = vecAngle(1.0, 0.0, vx1, vy1)
        var dTheta = vecAngle(vx1, vy1, vx2, vy2)
        if !sweep && dTheta > 0 { dTheta -= 2.0 * .pi }
        if sweep && dTheta < 0 { dTheta += 2.0 * .pi }

        let segs = max(1, Int(ceil(abs(dTheta) / (.pi * 0.5))))
        let step = dTheta / Double(segs)
        let alpha = (4.0 / 3.0) * tan(step * 0.25)

        for k in 0..<segs {
            let a0 = theta1 + Double(k) * step
            let a1 = a0 + step
            let c0 = cos(a0), s0 = sin(a0)
            let c1 = cos(a1), s1 = sin(a1)

            let q1x = c0 - alpha * s0
            let q1y = s0 + alpha * c0
            let q2x = c1 + alpha * s1
            let q2y = s1 - alpha * c1

            func mapPt(_ px: Double, _ py: Double) -> (CGFloat, CGFloat) {
                let ex = px * rxd
                let ey = py * ryd
                return (CGFloat(cosPhi * ex - sinPhi * ey + cx), CGFloat(sinPhi * ex + cosPhi * ey + cy))
            }

            let p1 = mapPt(q1x, q1y)
            let p2 = mapPt(q2x, q2y)
            let pEnd = (k == segs - 1) ? (x2, y2) : mapPt(c1, s1)
            ops.append(.cubic(p1.0, p1.1, p2.0, p2.1, pEnd.0, pEnd.1))
        }
    }

    // MARK: - Formatting & Escaping Utilities

    private static func parseLength(_ raw: String) -> CGFloat? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var numStr = ""
        for ch in trimmed {
            if ch.isNumber || ch == "." || ch == "-" || ch == "+" || ch == "e" || ch == "E" {
                numStr.append(ch)
            } else {
                break
            }
        }
        guard let v = Double(numStr), v.isFinite else { return nil }
        return CGFloat(v)
    }

    private static func parseNumberList(_ raw: String) -> [CGFloat] {
        let cleaned = raw.replacingOccurrences(of: ",", with: " ")
        return cleaned.split(whereSeparator: { $0.isWhitespace }).compactMap { tok in
            Double(tok).flatMap { $0.isFinite ? CGFloat($0) : nil }
        }
    }

    private static func sanitizeIdentifier(_ raw: String, fallback: String) -> String {
        let parts = raw.split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) })
        var built = ""
        for p in parts {
            guard let first = p.first else { continue }
            built.append(first.uppercased())
            built.append(String(p.dropFirst()))
        }
        guard !built.isEmpty else { return fallback }
        if built.first?.isNumber == true {
            built = "Icon" + built
        }
        return built
    }

    private static func formatCGFloat(_ v: CGFloat) -> String {
        let rounded = (Double(v) * 1000.0).rounded() / 1000.0
        if abs(rounded - rounded.rounded()) < 1e-6 {
            return String(format: "%.1f", rounded)
        }
        var s = String(format: "%.3f", rounded)
        while s.hasSuffix("0") && !s.hasSuffix(".0") {
            s.removeLast()
        }
        return s
    }

    private static func hexToUnitRGB(_ hex: String) -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
        guard let norm = SVGRecolorMode.normalizeHex(hex) else { return nil }
        let digits = String(norm.dropFirst())
        guard digits.count >= 6,
              let r = UInt8(digits.prefix(2), radix: 16),
              let g = UInt8(digits.dropFirst(2).prefix(2), radix: 16),
              let b = UInt8(digits.dropFirst(4).prefix(2), radix: 16)
        else { return nil }
        return (CGFloat(r) / 255.0, CGFloat(g) / 255.0, CGFloat(b) / 255.0)
    }

    private static func xmlEscapeText(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            default: out.append(ch)
            }
        }
        return out
    }

    private static func xmlEscapeAttr(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&#39;")
            default: out.append(ch)
            }
        }
        return out
    }
}
