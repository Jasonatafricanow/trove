import AppKit
import Foundation
import ImageIO
import PDFKit
import Quartz
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers
import WebKit

extension Notification.Name {
    static let troveBookTurnPage = Notification.Name("com.trove.bookTurnPage")
}

// MARK: - STATE_DIR Reading Progress LRU Store (Zero Library Pollution)

struct BookReadingProgress: Codable, Equatable, Sendable {
    var pageIndex: Int
    var isSpreadMode: Bool
    var isRTL: Bool
    var coverSolo: Bool
    var zoomScale: Double
    var updatedAt: TimeInterval
}

final class BookReadingProgressStore: @unchecked Sendable {
    static let shared = BookReadingProgressStore()

    private let lock = NSLock()
    private let maxEntries = 1000
    private var cache: [String: BookReadingProgress]? = nil

    private var fileURL: URL {
        TrovePaths.ensureDirectory(TrovePaths.stateRoot())
            .appendingPathComponent("book_reading_progress.json")
    }

    func load(itemId: String) -> BookReadingProgress? {
        guard !itemId.isEmpty else { return nil }
        return lock.withLock {
            ensureLoadedLocked()
            return cache?[itemId]
        }
    }

    func save(_ progress: BookReadingProgress, forItemId itemId: String) {
        guard !itemId.isEmpty else { return }
        let snapshot: [String: BookReadingProgress] = lock.withLock {
            ensureLoadedLocked()
            var dict = cache ?? [:]
            dict[itemId] = progress
            if dict.count > maxEntries {
                let sorted = dict.sorted { $0.value.updatedAt > $1.value.updatedAt }
                dict = Dictionary(uniqueKeysWithValues: sorted.prefix(maxEntries).map { ($0.key, $0.value) })
            }
            cache = dict
            return dict
        }
        let targetURL = fileURL
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: targetURL, options: .atomic)
            }
        }
    }

    private func ensureLoadedLocked() {
        guard cache == nil else { return }
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: BookReadingProgress].self, from: data)
        {
            cache = decoded
        } else {
            cache = [:]
        }
    }
}

// MARK: - Real EPUB OPF / Spine / TOC / DRM Parser (Foundation XMLParser)

struct EPUBChapterSpec: Equatable, Sendable {
    let id: String
    let title: String
    let zipPath: String
    let plainText: String
}

struct EPUBParsedBook: Sendable {
    let title: String?
    let creator: String?
    let isRTL: Bool
    let hasDRM: Bool
    let drmReason: String?
    let chapters: [EPUBChapterSpec]
    let toc: [(title: String, chapterIndex: Int)]
}

enum EPUBPackageParser {
    private static let benignFontObfuscationAlgorithms: Set<String> = [
        "http://www.idpf.org/2008/embedding",
        "http://ns.adobe.com/pdf/enc#RC",
        "http://ns.adobe.com/pdf/enc#rc",
    ]

    static func parse(reader: ZipArchiveReader) -> EPUBParsedBook {
        // 1. Check DRM (META-INF/encryption.xml, META-INF/rights.xml, META-INF/sinf.xml)
        if reader.entry(named: "META-INF/rights.xml") != nil || reader.entry(named: "META-INF/sinf.xml") != nil {
            return EPUBParsedBook(
                title: nil,
                creator: nil,
                isRTL: false,
                hasDRM: true,
                drmReason: TroveL10n.t("book.epub.drm_detected", fallback: "检测到受 DRM 保护的电子书（Apple FairPlay / Adobe ADEPT），无法直接解密渲染"),
                chapters: [],
                toc: []
            )
        }
        if let encEntry = reader.entry(named: "META-INF/encryption.xml"),
           let encData = try? reader.extract(encEntry, maxBytes: 512 * 1024),
           let drmAlgo = detectBlockingEncryption(in: encData)
        {
            return EPUBParsedBook(
                title: nil,
                creator: nil,
                isRTL: false,
                hasDRM: true,
                drmReason: TroveL10n.f("book.epub.drm_algo", fallback: "检测到受 DRM 加密保护的电子书内容（%@），请使用授权阅读器打开", drmAlgo),
                chapters: [],
                toc: []
            )
        }

        // 2. Locate OPF via META-INF/container.xml (fallback: first *.opf)
        var opfPath: String? = nil
        if let contEntry = reader.entry(named: "META-INF/container.xml"),
           let contData = try? reader.extract(contEntry, maxBytes: 256 * 1024)
        {
            opfPath = parseContainerRootfile(data: contData)
        }
        if opfPath == nil {
            opfPath = reader.entries.first(where: { !$0.isDir && $0.name.lowercased().hasSuffix(".opf") })?.name
        }

        if let opfPath,
           let opfEntry = reader.entry(named: opfPath),
           let opfData = try? reader.extract(opfEntry, maxBytes: 4 * 1024 * 1024)
        {
            let opfDir = parentZipDir(of: opfEntry.name)
            let opf = parseOPF(data: opfData)

            // Resolve spine items in strict OPF reading order
            var spineZipPaths: [(id: String, zipPath: String)] = []
            var seenPaths = Set<String>()
            for idref in opf.spineIdrefs {
                guard let item = opf.manifest[idref] else { continue }
                let mt = item.mediaType.lowercased()
                let isHTML = mt.contains("html") || mt.contains("xml")
                    || item.href.lowercased().hasSuffix(".xhtml")
                    || item.href.lowercased().hasSuffix(".html")
                    || item.href.lowercased().hasSuffix(".htm")
                guard isHTML else { continue }
                let resolved = resolveRelativeZipPath(baseDir: opfDir, href: item.href)
                if let hit = reader.entry(named: resolved), !hit.isDir, seenPaths.insert(hit.name).inserted {
                    spineZipPaths.append((id: idref, zipPath: hit.name))
                }
            }

            if !spineZipPaths.isEmpty {
                let pathToChapterIndex: [String: Int] = Dictionary(
                    spineZipPaths.enumerated().map { ($1.zipPath.lowercased(), $0) },
                    uniquingKeysWith: { first, _ in first }
                )

                // Parse TOC: prefer EPUB3 nav, then EPUB2 NCX
                var rawTOC: [(title: String, targetZipPath: String)] = []
                if let navItem = opf.manifest.values.first(where: { $0.properties.split(separator: " ").contains("nav") }) {
                    let navPath = resolveRelativeZipPath(baseDir: opfDir, href: navItem.href)
                    if let navEntry = reader.entry(named: navPath),
                       let navData = try? reader.extract(navEntry, maxBytes: 2 * 1024 * 1024)
                    {
                        let navDir = parentZipDir(of: navEntry.name)
                        rawTOC = parseEPUB3NavTOC(data: navData, navDir: navDir)
                    }
                }
                if rawTOC.isEmpty {
                    let ncxItem = opf.spineTocId.flatMap { opf.manifest[$0] }
                        ?? opf.manifest.values.first(where: {
                            $0.mediaType.lowercased().contains("dtbncx") || $0.href.lowercased().hasSuffix(".ncx")
                        })
                    if let ncxItem {
                        let ncxPath = resolveRelativeZipPath(baseDir: opfDir, href: ncxItem.href)
                        if let ncxEntry = reader.entry(named: ncxPath),
                           let ncxData = try? reader.extract(ncxEntry, maxBytes: 2 * 1024 * 1024)
                        {
                            let ncxDir = parentZipDir(of: ncxEntry.name)
                            rawTOC = parseNCXTOC(data: ncxData, ncxDir: ncxDir)
                        }
                    }
                }

                var chapterTitles: [Int: String] = [:]
                var tocEntries: [(title: String, chapterIndex: Int)] = []
                for item in rawTOC {
                    let cleanTarget = item.targetZipPath.lowercased()
                    if let idx = pathToChapterIndex[cleanTarget] {
                        if chapterTitles[idx] == nil {
                            chapterTitles[idx] = item.title
                        }
                        tocEntries.append((title: item.title, chapterIndex: idx))
                    }
                }

                var chapters: [EPUBChapterSpec] = []
                chapters.reserveCapacity(spineZipPaths.count)
                for (i, sp) in spineZipPaths.enumerated() {
                    let rawData = try? reader.extract(named: sp.zipPath, maxBytes: 4 * 1024 * 1024)
                    let html = rawData.flatMap { decodeHTMLData($0) } ?? ""
                    let plain = BookSpreadStageView.stripHTMLToPlainText(html)
                    let fallbackTitle = extractHTMLTitle(html)
                        ?? URL(fileURLWithPath: sp.zipPath).deletingPathExtension().lastPathComponent
                    let title = chapterTitles[i] ?? fallbackTitle
                    chapters.append(EPUBChapterSpec(
                        id: "sp_\(i)_\(sp.id)",
                        title: title,
                        zipPath: sp.zipPath,
                        plainText: plain
                    ))
                }

                if tocEntries.isEmpty {
                    tocEntries = chapters.enumerated().map { (title: $1.title, chapterIndex: $0) }
                }

                return EPUBParsedBook(
                    title: opf.title,
                    creator: opf.creator,
                    isRTL: opf.isRTL,
                    hasDRM: false,
                    drmReason: nil,
                    chapters: chapters,
                    toc: tocEntries
                )
            }
        }

        // 3. Fallback when OPF is missing/malformed: natural-sorted XHTML/HTML entries
        let htmlEntries = reader.entries
            .filter { !$0.isDir && !$0.isEncrypted && !$0.isSymlink }
            .filter {
                let e = URL(fileURLWithPath: $0.name).pathExtension.lowercased()
                return e == "xhtml" || e == "html" || e == "htm"
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        var fallbackChapters: [EPUBChapterSpec] = []
        var fallbackTOC: [(title: String, chapterIndex: Int)] = []
        for (i, entry) in htmlEntries.prefix(300).enumerated() {
            guard let data = try? reader.extract(entry, maxBytes: 4 * 1024 * 1024),
                  let html = decodeHTMLData(data)
            else { continue }
            let plain = BookSpreadStageView.stripHTMLToPlainText(html)
            let title = extractHTMLTitle(html)
                ?? URL(fileURLWithPath: entry.name).deletingPathExtension().lastPathComponent
            fallbackChapters.append(EPUBChapterSpec(id: "fb_\(i)", title: title, zipPath: entry.name, plainText: plain))
            fallbackTOC.append((title: title, chapterIndex: fallbackChapters.count - 1))
        }
        return EPUBParsedBook(
            title: nil,
            creator: nil,
            isRTL: false,
            hasDRM: false,
            drmReason: nil,
            chapters: fallbackChapters,
            toc: fallbackTOC
        )
    }

    static func parentZipDir(of zipPath: String) -> String {
        if let slash = zipPath.lastIndex(of: "/") {
            return String(zipPath[..<slash])
        }
        return ""
    }

    static func resolveRelativeZipPath(baseDir: String, href: String) -> String {
        let withoutFrag = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? href
        let withoutQuery = withoutFrag.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? withoutFrag
        let decoded = withoutQuery.removingPercentEncoding ?? withoutQuery
        let rawCombined: String
        if decoded.hasPrefix("/") {
            rawCombined = String(decoded.dropFirst())
        } else if baseDir.isEmpty {
            rawCombined = decoded
        } else {
            rawCombined = "\(baseDir)/\(decoded)"
        }
        var parts: [String] = []
        for seg in rawCombined.split(separator: "/") {
            if seg == "." || seg.isEmpty { continue }
            if seg == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else {
                parts.append(String(seg))
            }
        }
        return parts.joined(separator: "/")
    }

    private static func decodeHTMLData(_ data: Data) -> String? {
        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .utf16) { return s }
        return String(data: data, encoding: .isoLatin1)
    }

    private static let htmlTitleRegex = try? NSRegularExpression(pattern: #"(?is)<title[^>]*>(.*?)</title>"#)

    private static func extractHTMLTitle(_ html: String) -> String? {
        guard let re = htmlTitleRegex else { return nil }
        let ns = html as NSString
        guard let m = re.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1
        else { return nil }
        let raw = BookSpreadStageView.decodeHTMLEntities(ns.substring(with: m.range(at: 1)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw
    }

    // MARK: XMLParser Delegates (Fail-Closed External Entity Policy)

    private static func makeSafeXMLParser(data: Data) -> XMLParser {
        let p = XMLParser(data: data)
        p.shouldProcessNamespaces = false
        p.shouldReportNamespacePrefixes = false
        p.shouldResolveExternalEntities = false
        p.externalEntityResolvingPolicy = .never
        return p
    }

    private final class EncryptionDelegate: NSObject, XMLParserDelegate {
        var currentAlgo: String? = nil
        var blockingAlgo: String? = nil

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let local = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
            if local == "encryptionmethod" {
                currentAlgo = attributeDict["Algorithm"] ?? attributeDict["algorithm"]
            } else if local == "cipherreference" {
                let uri = (attributeDict["URI"] ?? attributeDict["uri"] ?? "").lowercased()
                let algo = currentAlgo ?? "DRM"
                let isFont = uri.hasSuffix(".otf") || uri.hasSuffix(".ttf") || uri.hasSuffix(".woff") || uri.hasSuffix(".woff2")
                if !benignFontObfuscationAlgorithms.contains(algo) && !isFont {
                    blockingAlgo = algo
                }
            }
        }
    }

    private static func detectBlockingEncryption(in data: Data) -> String? {
        let p = makeSafeXMLParser(data: data)
        let del = EncryptionDelegate()
        p.delegate = del
        _ = p.parse()
        return del.blockingAlgo
    }

    private final class ContainerDelegate: NSObject, XMLParserDelegate {
        var rootfilePath: String? = nil
        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let local = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
            if local == "rootfile", rootfilePath == nil {
                if let fp = attributeDict["full-path"], !fp.isEmpty {
                    rootfilePath = fp
                }
            }
        }
    }

    private static func parseContainerRootfile(data: Data) -> String? {
        let p = makeSafeXMLParser(data: data)
        let del = ContainerDelegate()
        p.delegate = del
        _ = p.parse()
        return del.rootfilePath
    }

    private struct ManifestItem {
        let id: String
        let href: String
        let mediaType: String
        let properties: String
    }

    private struct ParsedOPF {
        var title: String?
        var creator: String?
        var isRTL: Bool = false
        var spineTocId: String?
        var manifest: [String: ManifestItem] = [:]
        var spineIdrefs: [String] = []
    }

    private final class OPFDelegate: NSObject, XMLParserDelegate {
        var result = ParsedOPF()
        private var captureTag: String? = nil
        private var buffer: String = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let local = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
            switch local {
            case "title":
                if result.title == nil { captureTag = "title"; buffer = "" }
            case "creator":
                if result.creator == nil { captureTag = "creator"; buffer = "" }
            case "item":
                if let id = attributeDict["id"], let href = attributeDict["href"], !id.isEmpty, !href.isEmpty {
                    let mt = attributeDict["media-type"] ?? ""
                    let props = attributeDict["properties"] ?? ""
                    result.manifest[id] = ManifestItem(id: id, href: href, mediaType: mt, properties: props)
                }
            case "spine":
                result.spineTocId = attributeDict["toc"]
                if let dir = attributeDict["page-progression-direction"]?.lowercased(), dir == "rtl" {
                    result.isRTL = true
                }
            case "itemref":
                if let idref = attributeDict["idref"], !idref.isEmpty {
                    let linear = attributeDict["linear"]?.lowercased() ?? "yes"
                    if linear != "no" {
                        result.spineIdrefs.append(idref)
                    }
                }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if captureTag != nil {
                buffer.append(string)
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let local = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
            if local == captureTag {
                let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    if local == "title" { result.title = trimmed }
                    if local == "creator" { result.creator = trimmed }
                }
                captureTag = nil
                buffer = ""
            }
        }
    }

    private static func parseOPF(data: Data) -> ParsedOPF {
        let p = makeSafeXMLParser(data: data)
        let del = OPFDelegate()
        p.delegate = del
        _ = p.parse()
        return del.result
    }

    private final class NCXDelegate: NSObject, XMLParserDelegate {
        let ncxDir: String
        var items: [(title: String, targetZipPath: String)] = []
        private var inText = false
        private var currentLabel = ""
        private var labelStack: [String] = []

        init(ncxDir: String) { self.ncxDir = ncxDir }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let local = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
            if local == "navpoint" {
                labelStack.append("")
            } else if local == "text" {
                inText = true
                currentLabel = ""
            } else if local == "content", let src = attributeDict["src"], !src.isEmpty {
                let title = labelStack.last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let target = resolveRelativeZipPath(baseDir: ncxDir, href: src)
                if !title.isEmpty && !target.isEmpty {
                    items.append((title: title, targetZipPath: target))
                }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inText { currentLabel.append(string) }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let local = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
            if local == "text" {
                inText = false
                if !labelStack.isEmpty {
                    labelStack[labelStack.count - 1] = currentLabel
                }
            } else if local == "navpoint" {
                if !labelStack.isEmpty { labelStack.removeLast() }
            }
        }
    }

    private static func parseNCXTOC(data: Data, ncxDir: String) -> [(title: String, targetZipPath: String)] {
        let p = makeSafeXMLParser(data: data)
        let del = NCXDelegate(ncxDir: ncxDir)
        p.delegate = del
        _ = p.parse()
        return del.items
    }

    private static let epubNavTocRegex = try? NSRegularExpression(pattern: #"(?is)<nav\b[^>]*toc[^>]*>(.*?)</nav>"#)
    private static let epubNavAnchorRegex = try? NSRegularExpression(pattern: #"(?is)<a\b[^>]*href\s*=\s*["']([^"']+)["'][^>]*>(.*?)</a>"#)

    private static func parseEPUB3NavTOC(data: Data, navDir: String) -> [(title: String, targetZipPath: String)] {
        guard let html = decodeHTMLData(data) else { return [] }
        // Isolate <nav ... epub:type="toc" ...>...</nav> if present
        var scope = html
        if let navRe = epubNavTocRegex {
            let ns = html as NSString
            if let m = navRe.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges > 1 {
                scope = ns.substring(with: m.range(at: 1))
            }
        }
        guard let aRe = epubNavAnchorRegex else {
            return []
        }
        let ns = scope as NSString
        var out: [(String, String)] = []
        for m in aRe.matches(in: scope, range: NSRange(location: 0, length: ns.length)) {
            guard m.numberOfRanges > 2 else { continue }
            let href = ns.substring(with: m.range(at: 1))
            let inner = BookSpreadStageView.stripHTMLToPlainText(ns.substring(with: m.range(at: 2)))
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !inner.isEmpty else { continue }
            let target = resolveRelativeZipPath(baseDir: navDir, href: href)
            if !target.isEmpty {
                out.append((inner, target))
            }
        }
        return out
    }
}

// MARK: - Sandboxed EPUB WKWebView (Custom Scheme Serving ZIP Assets, JS Disabled, Strict CSP)

enum EPUBReadingTheme: String, CaseIterable, Sendable {
    case light
    case sepia
    case dark

    var displayName: String {
        switch self {
        case .light: return TroveL10n.t("book.theme.light", fallback: "亮色")
        case .sepia: return TroveL10n.t("book.theme.sepia", fallback: "护眼")
        case .dark:  return TroveL10n.t("book.theme.dark", fallback: "深色")
        }
    }

    var backgroundHex: String {
        switch self {
        case .light: return "#FAF8F3"
        case .sepia: return "#F4ECD8"
        case .dark:  return "#161618"
        }
    }

    var foregroundHex: String {
        switch self {
        case .light: return "#1D1D1F"
        case .sepia: return "#3B2F23"
        case .dark:  return "#E8E6E1"
        }
    }

    var linkHex: String {
        switch self {
        case .light: return "#0066CC"
        case .sepia: return "#8C4A19"
        case .dark:  return "#7CB7FF"
        }
    }

    var ruleRGBA: String {
        switch self {
        case .light: return "rgba(0,0,0,0.12)"
        case .sepia: return "rgba(59,47,35,0.16)"
        case .dark:  return "rgba(255,255,255,0.14)"
        }
    }
}

final class EPUBZipSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "trove-epub"

    var reader: ZipArchiveReader?
    var sessionToken: String = ""
    var isSpreadMode: Bool = true
    var isRTL: Bool = false
    var zoomScale: Double = 1.0
    var theme: EPUBReadingTheme = .light

    private static let cspHeader = "default-src 'none'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; font-src 'self' data:; media-src 'none'; script-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'"

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let reqURL = urlSchemeTask.request.url,
              let reader,
              reqURL.scheme?.lowercased() == Self.scheme,
              reqURL.host?.lowercased() == "book"
        else {
            urlSchemeTask.didFailWithError(NSError(domain: "TroveEPUBSandbox", code: 403))
            return
        }

        let rawPath = reqURL.path
        let prefix = "/\(sessionToken)/"
        guard !sessionToken.isEmpty, rawPath.hasPrefix(prefix) else {
            urlSchemeTask.didFailWithError(NSError(domain: "TroveEPUBSandbox", code: 403))
            return
        }
        let relPath = String(rawPath.dropFirst(prefix.count))
        guard let decodedRel = relPath.removingPercentEncoding ?? Optional(relPath),
              let entry = reader.entry(named: decodedRel),
              let rawData = try? reader.extract(entry, maxBytes: 16 * 1024 * 1024)
        else {
            urlSchemeTask.didFailWithError(NSError(domain: "TroveEPUBSandbox", code: 404))
            return
        }

        let ext = URL(fileURLWithPath: entry.name).pathExtension.lowercased()
        let mime = Self.mimeType(for: ext)
        var payload = rawData
        var finalMime = mime

        if ext == "xhtml" || ext == "html" || ext == "htm" {
            let htmlText = String(data: rawData, encoding: .utf8) ?? String(data: rawData, encoding: .isoLatin1) ?? ""
            let injected = Self.injectReaderStyles(
                into: htmlText,
                isSpread: isSpreadMode,
                isRTL: isRTL,
                zoomScale: zoomScale,
                theme: theme
            )
            payload = Data(injected.utf8)
            finalMime = "text/html"
        }

        let headers: [String: String] = [
            "Content-Type": finalMime.hasPrefix("text/") ? "\(finalMime); charset=utf-8" : finalMime,
            "Content-Length": "\(payload.count)",
            "Content-Security-Policy": Self.cspHeader,
            "X-Content-Type-Options": "nosniff",
            "Cache-Control": "no-store",
        ]
        if let resp = HTTPURLResponse(url: reqURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) {
            urlSchemeTask.didReceive(resp)
            urlSchemeTask.didReceive(payload)
            urlSchemeTask.didFinish()
        } else {
            urlSchemeTask.didFailWithError(NSError(domain: "TroveEPUBSandbox", code: 500))
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        // Synchronous ZIP payload already completed or abandoned.
    }

    private static func mimeType(for ext: String) -> String {
        switch ext {
        case "xhtml", "html", "htm": return "text/html"
        case "css": return "text/css"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "otf": return "font/otf"
        case "ttf": return "font/ttf"
        default: return "application/octet-stream"
        }
    }

    private static let activeElementStripRegex = try? NSRegularExpression(
        pattern: #"(?is)<(?:script|iframe|object|embed|applet)\b[^>]*>.*?</(?:script|iframe|object|embed|applet)>"#
    )
    private static let baseTagStripRegex = try? NSRegularExpression(pattern: #"(?is)<base\b[^>]*/?>"#)

    private static func injectReaderStyles(
        into rawHTML: String,
        isSpread: Bool,
        isRTL: Bool,
        zoomScale: Double,
        theme: EPUBReadingTheme
    ) -> String {
        var html = rawHTML
        // Defense-in-depth: strip active <script>/<iframe>/<object>/<embed>/<base> tags
        if let re = activeElementStripRegex {
            html = re.stringByReplacingMatches(in: html, range: NSRange(location: 0, length: (html as NSString).length), withTemplate: "")
        }
        if let baseRe = baseTagStripRegex {
            html = baseRe.stringByReplacingMatches(in: html, range: NSRange(location: 0, length: (html as NSString).length), withTemplate: "")
        }

        let pct = max(65, min(250, Int((zoomScale * 100.0).rounded())))
        let bg = theme.backgroundHex
        let fg = theme.foregroundHex
        let linkColor = theme.linkHex
        let ruleColor = theme.ruleRGBA
        let dirCSS = isRTL ? "rtl" : "ltr"
        let layoutCSS: String = isSpread
            ? """
              html {
                height: 100vh !important;
                overflow-x: auto !important;
                overflow-y: hidden !important;
                scroll-snap-type: x proximity;
              }
              body {
                height: calc(100vh - 16px) !important;
                column-width: calc(50vw - 44px);
                column-gap: 36px;
                column-fill: auto;
                column-rule: 1px solid \(ruleColor);
                margin: 0 !important;
                padding: 20px 28px !important;
                box-sizing: border-box;
              }
              """
            : """
              html {
                overflow-x: hidden !important;
                overflow-y: auto !important;
              }
              body {
                max-width: 720px;
                margin: 0 auto !important;
                padding: 22px 28px !important;
                box-sizing: border-box;
              }
              """

        let styleTag = """
        <style id="trove-epub-reader-style">
          html, body {
            background: \(bg) !important;
            color: \(fg) !important;
            font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", "Hiragino Sans GB", Georgia, serif;
            font-size: \(pct)% !important;
            line-height: 1.72 !important;
            direction: \(dirCSS);
            -webkit-font-smoothing: antialiased;
          }
          \(layoutCSS)
          img, svg, figure {
            max-width: 100% !important;
            max-height: 82vh !important;
            height: auto !important;
            object-fit: contain;
            break-inside: avoid;
            page-break-inside: avoid;
          }
          h1, h2, h3, h4 {
            color: \(fg) !important;
            break-after: avoid;
            page-break-after: avoid;
          }
          a { color: \(linkColor) !important; }
          pre, code { white-space: pre-wrap; word-break: break-word; }
          table { max-width: 100%; border-collapse: collapse; }
        </style>
        """

        if let headEnd = html.range(of: "</head>", options: .caseInsensitive) {
            html.insert(contentsOf: styleTag, at: headEnd.lowerBound)
            return html
        }
        return "<!doctype html><html><head><meta charset=\"utf-8\">\(styleTag)</head><body>\(html)</body></html>"
    }
}

struct SandboxedEPUBWebView: NSViewRepresentable {
    let reader: ZipArchiveReader
    let chapterZipPath: String
    let isSpreadMode: Bool
    let isRTL: Bool
    let zoomScale: Double
    let theme: EPUBReadingTheme
    let onNavigateToZipPath: (String) -> Void

    final class Coordinator: NSObject, WKNavigationDelegate {
        let handler = EPUBZipSchemeHandler()
        let token: String = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        var lastLoadedKey: String = ""
        var onNavigateToZipPath: (String) -> Void

        init(onNavigateToZipPath: @escaping (String) -> Void) {
            self.onNavigateToZipPath = onNavigateToZipPath
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            if url.scheme?.lowercased() == EPUBZipSchemeHandler.scheme,
               url.host?.lowercased() == "book",
               url.path.hasPrefix("/\(token)/")
            {
                if navigationAction.navigationType == .linkActivated {
                    let rel = String(url.path.dropFirst(token.count + 2))
                    let decoded = rel.removingPercentEncoding ?? rel
                    onNavigateToZipPath(decoded)
                    decisionHandler(.cancel)
                    return
                }
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onNavigateToZipPath: onNavigateToZipPath)
    }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false
        cfg.preferences.isElementFullscreenEnabled = false
        cfg.setURLSchemeHandler(context.coordinator.handler, forURLScheme: EPUBZipSchemeHandler.scheme)
        context.coordinator.handler.sessionToken = context.coordinator.token

        let webView = WKWebView(frame: .zero, configuration: cfg)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = true
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let coord = context.coordinator
        coord.onNavigateToZipPath = onNavigateToZipPath
        coord.handler.reader = reader
        coord.handler.isSpreadMode = isSpreadMode
        coord.handler.isRTL = isRTL
        coord.handler.zoomScale = zoomScale
        coord.handler.theme = theme

        let key = "\(reader.url.path)|\(chapterZipPath)|\(isSpreadMode)|\(isRTL)|\(Int((zoomScale * 100).rounded()))|\(theme.rawValue)"
        guard coord.lastLoadedKey != key else { return }
        coord.lastLoadedKey = key

        let encodedPath = chapterZipPath
            .split(separator: "/")
            .map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        if let targetURL = URL(string: "\(EPUBZipSchemeHandler.scheme)://book/\(coord.token)/\(encodedPath)") {
            webView.load(URLRequest(url: targetURL))
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.stopLoading()
        nsView.navigationDelegate = nil
        coordinator.handler.reader = nil
    }
}

// MARK: - Unified Native PDFView (2-Up Spread + Text Selection + Links + Search Highlights)

struct NativeSpreadPDFView: NSViewRepresentable {
    let document: PDFDocument
    let isSpreadMode: Bool
    let coverSolo: Bool
    let isRTL: Bool
    let zoomScale: Double
    let isDark: Bool
    let targetPageIndex: Int
    let navigationToken: UInt64
    let highlightedSelections: [PDFSelection]
    let activeSelectionIndex: Int
    let searchToken: UInt64
    let onPageChanged: (Int) -> Void

    final class Coordinator: NSObject {
        weak var pdfView: PDFView?
        var lastDocId: ObjectIdentifier?
        var lastNavToken: UInt64 = 0
        var lastSearchToken: UInt64 = 0
        var lastActiveHitIndex: Int = -1
        var isApplyingProgrammaticJump: Bool = false
        var onPageChanged: (Int) -> Void
        var pageObserver: NSObjectProtocol?

        init(onPageChanged: @escaping (Int) -> Void) {
            self.onPageChanged = onPageChanged
        }

        func installObserver(for pdfView: PDFView) {
            self.pdfView = pdfView
            if let obs = pageObserver {
                NotificationCenter.default.removeObserver(obs)
            }
            pageObserver = NotificationCenter.default.addObserver(
                forName: Notification.Name.PDFViewPageChanged,
                object: pdfView,
                queue: .main
            ) { [weak self, weak pdfView] _ in
                guard let self, let pdfView, !self.isApplyingProgrammaticJump else { return }
                guard let doc = pdfView.document, let page = pdfView.currentPage else { return }
                let idx = doc.index(for: page)
                if idx >= 0 {
                    self.onPageChanged(idx)
                }
            }
        }

        deinit {
            if let obs = pageObserver {
                NotificationCenter.default.removeObserver(obs)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPageChanged: onPageChanged)
    }

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView(frame: .zero)
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.autoScales = true
        view.minScaleFactor = 0.5
        view.maxScaleFactor = 4.0
        view.backgroundColor = isDark ? NSColor(white: 0.11, alpha: 1.0) : NSColor(white: 0.92, alpha: 1.0)
        context.coordinator.installObserver(for: view)
        return view
    }

    func updateNSView(_ pdfView: PDFView, context: Context) {
        let coord = context.coordinator
        coord.onPageChanged = onPageChanged

        let desiredBg = isDark ? NSColor(white: 0.11, alpha: 1.0) : NSColor(white: 0.92, alpha: 1.0)
        if pdfView.backgroundColor != desiredBg {
            pdfView.backgroundColor = desiredBg
        }

        let docId = ObjectIdentifier(document)
        let docChanged = coord.lastDocId != docId
        if docChanged {
            coord.lastDocId = docId
            coord.isApplyingProgrammaticJump = true
            pdfView.document = document
            coord.isApplyingProgrammaticJump = false
        }

        let desiredMode: PDFDisplayMode = isSpreadMode ? .twoUp : .singlePage
        if pdfView.displayMode != desiredMode {
            pdfView.displayMode = desiredMode
        }
        if pdfView.displaysAsBook != coverSolo {
            pdfView.displaysAsBook = coverSolo
        }
        if pdfView.displaysRTL != isRTL {
            pdfView.displaysRTL = isRTL
        }

        if abs(zoomScale - 1.0) < 0.02 {
            if !pdfView.autoScales {
                pdfView.autoScales = true
            }
        } else {
            let fit = max(0.25, pdfView.scaleFactorForSizeToFit)
            let targetFactor = fit * CGFloat(zoomScale)
            if pdfView.autoScales {
                pdfView.autoScales = false
            }
            if abs(pdfView.scaleFactor - targetFactor) > 0.015 {
                pdfView.scaleFactor = targetFactor
            }
        }

        if docChanged || coord.lastNavToken != navigationToken {
            coord.lastNavToken = navigationToken
            if targetPageIndex >= 0 && targetPageIndex < document.pageCount,
               let page = document.page(at: targetPageIndex)
            {
                coord.isApplyingProgrammaticJump = true
                pdfView.go(to: page)
                coord.isApplyingProgrammaticJump = false
            }
        }

        if coord.lastSearchToken != searchToken || coord.lastActiveHitIndex != activeSelectionIndex {
            coord.lastSearchToken = searchToken
            coord.lastActiveHitIndex = activeSelectionIndex
            pdfView.highlightedSelections = highlightedSelections.isEmpty ? nil : highlightedSelections
            if highlightedSelections.indices.contains(activeSelectionIndex) {
                let sel = highlightedSelections[activeSelectionIndex]
                coord.isApplyingProgrammaticJump = true
                pdfView.setCurrentSelection(sel, animate: true)
                pdfView.go(to: sel)
                coord.isApplyingProgrammaticJump = false
            } else if highlightedSelections.isEmpty {
                pdfView.clearSelection()
            }
        }
    }

    static func dismantleNSView(_ nsView: PDFView, coordinator: Coordinator) {
        if let obs = coordinator.pageObserver {
            NotificationCenter.default.removeObserver(obs)
            coordinator.pageObserver = nil
        }
        nsView.document = nil
    }
}

// MARK: - Native RTF Attributed Document View

struct RichRTFDocumentView: NSViewRepresentable {
    let attributedString: NSAttributedString
    let zoomScale: Double

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor(white: 0.98, alpha: 1.0)

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = true
        textView.backgroundColor = NSColor(white: 0.98, alpha: 1.0)
        textView.textContainerInset = NSSize(width: 28, height: 24)
        textView.autoresizingMask = [.width]
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.textContainer?.widthTracksTextView = true

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if textView.attributedString() != attributedString {
            textView.textStorage?.setAttributedString(attributedString)
        }
        let clamped = CGFloat(max(0.75, min(2.5, zoomScale)))
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.75
        scrollView.maxMagnification = 3.0
        if abs(scrollView.magnification - clamped) > 0.01 {
            scrollView.magnification = clamped
        }
    }
}

