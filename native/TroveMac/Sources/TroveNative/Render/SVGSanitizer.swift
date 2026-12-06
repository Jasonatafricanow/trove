import Foundation

/// Pure-Foundation fail-closed SVG sanitizer protecting CoreSVG / AppKit / WebKit rasterization
/// against XSS (`<script>`, `on*`, `javascript:`), XXE (`<!ENTITY`, external DTDs),
/// external network/file exfiltration (`http(s)://`, `file://`, `//`), and `<use>` expansion bombs.
///
/// Zero third-party dependencies, zero `WebKit` linkage, safe to invoke from any background thread.
enum SVGSanitizer {
    /// Maximum accepted SVG input/output byte size (8 MiB).
    static let defaultMaxBytes: Int = 8 * 1024 * 1024
    /// Maximum allowed nested `<use>` reference depth.
    static let maxUseDepth: Int = 8
    /// Maximum allowed total `<use>` expansions across the document.
    static let maxUseExpansions: Int = 512
    /// Maximum XML element nesting depth to prevent stack-exhaustion bombs.
    static let maxElementDepth: Int = 256
    /// Maximum total XML elements accepted in a single SVG document.
    static let maxElementCount: Int = 100_000

    /// Sanitizes raw SVG bytes before passing them to `NSImage` / CoreSVG or sandboxed viewers.
    /// Returns `nil` (fail-closed) when input is empty, exceeds `maxBytes`, contains XXE/entity
    /// declarations, is malformed XML, lacks an `<svg>` root, or trips `<use>` depth/expansion limits.
    static func sanitize(_ data: Data, maxBytes: Int = defaultMaxBytes) -> Data? {
        guard !data.isEmpty, maxBytes > 0, data.count <= maxBytes else {
            return nil
        }

        guard let rawString = decodeSVGString(data) else {
            return nil
        }

        // Fail-closed pre-parse XXE / DTD / entity bomb gate.
        guard let preCleaned = preScanAndStripSafeDoctype(rawString, maxBytes: maxBytes) else {
            return nil
        }

        guard let parseData = preCleaned.data(using: .utf8), !parseData.isEmpty else {
            return nil
        }

        let parser = XMLParser(data: parseData)
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never

        let delegate = SanitizerParserDelegate()
        parser.delegate = delegate

        guard parser.parse(),
              !delegate.aborted,
              parser.parserError == nil,
              delegate.sawSVGRoot,
              delegate.validateUseGraph(maxDepth: maxUseDepth, maxExpansions: maxUseExpansions)
        else {
            return nil
        }

        guard let outData = delegate.output.data(using: .utf8),
              !outData.isEmpty,
              outData.count <= maxBytes
        else {
            return nil
        }
        return outData
    }

    // MARK: - Decoding & Pre-Parse XXE Guard

    private static func decodeSVGString(_ data: Data) -> String? {
        var decoded: String?
        if data.count >= 3,
           data[data.startIndex] == 0xEF,
           data[data.startIndex + 1] == 0xBB,
           data[data.startIndex + 2] == 0xBF
        {
            decoded = String(data: data.dropFirst(3), encoding: .utf8)
        } else if data.count >= 2,
                  data[data.startIndex] == 0xFE,
                  data[data.startIndex + 1] == 0xFF
        {
            decoded = String(data: data.dropFirst(2), encoding: .utf16BigEndian)
        } else if data.count >= 2,
                  data[data.startIndex] == 0xFF,
                  data[data.startIndex + 1] == 0xFE
        {
            decoded = String(data: data.dropFirst(2), encoding: .utf16LittleEndian)
        } else {
            decoded = String(data: data, encoding: .utf8)
        }

        guard var text = decoded else { return nil }
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        // Reject embedded NUL bytes to prevent parser differentials.
        if text.unicodeScalars.contains(where: { $0.value == 0 }) {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return text
    }

    private static let forbiddenDTDPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<!\s*(?:entity|element|attlist|notation)\b"#,
        options: [.caseInsensitive]
    )

    private static let doctypeStartPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<!\s*doctype\b"#,
        options: [.caseInsensitive]
    )

    /// Strict allowlist for standard W3C SVG 1.0/1.1/Tiny/Basic PUBLIC DOCTYPE headers emitted by
    /// Illustrator/Inkscape; matched headers (and optional Adobe Illustrator XML namespace `<!ENTITY>`
    /// internal subsets) are stripped safely (never fetched), while any SYSTEM, arbitrary internal
    /// subset, XXE/Billion-Laughs entity, or non-W3C DOCTYPE is rejected fail-closed.
    private static let benignW3CSvgDoctypeHeadPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^<!\s*DOCTYPE\s+svg\s+PUBLIC\s+(?:"-//W3C//DTD SVG [0-9A-Za-z. -]+//EN"|'-//W3C//DTD SVG [0-9A-Za-z. -]+//EN')\s+(?:"https?://www\.w3\.org/Graphics/SVG/[0-9A-Za-z./_-]+\.dtd"|'https?://www\.w3\.org/Graphics/SVG/[0-9A-Za-z./_-]+\.dtd')\s*$"#,
        options: [.caseInsensitive]
    )

    private static let benignNamespaceEntityDeclPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^<!\s*ENTITY\s+([A-Za-z_][A-Za-z0-9_.-]{0,63})\s+(?:"([^"&<>%\s]{8,256})"|'([^'&<>%\s]{8,256})')\s*>$"#,
        options: [.caseInsensitive]
    )

    private static let allowedXmlNamespacePrefixes: [String] = [
        "http://www.w3.org/",
        "https://www.w3.org/",
        "http://ns.adobe.com/",
        "https://ns.adobe.com/",
        "http://purl.org/",
        "http://creativecommons.org/",
        "http://www.inkscape.org/",
        "http://sodipodi.sourceforge.net/",
    ]

    private static let stylesheetPIPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<\?\s*xml-stylesheet\b[^>]*\?>"#,
        options: [.caseInsensitive]
    )

    /// Parses a W3C SVG DOCTYPE internal `[...]` subset, allowing ONLY benign Adobe Illustrator /
    /// W3C XML namespace `<!ENTITY ns_* "http://...">` declarations (capped at 16 entries, zero
    /// `SYSTEM`/`PUBLIC`, zero parameter `%` entities, zero `&` recursive expansions).
    /// Returns `nil` (fail-closed) if ANY non-allowlisted construct appears.
    private static func parseBenignInternalNamespaceSubset(_ subsetContent: String) -> [(name: String, uri: String)]? {
        guard let entityRe = benignNamespaceEntityDeclPattern else { return nil }
        var entities: [(name: String, uri: String)] = []
        var idx = subsetContent.startIndex
        let end = subsetContent.endIndex

        while idx < end {
            // Skip ASCII whitespace.
            while idx < end {
                let c = subsetContent[idx]
                if c == " " || c == "\t" || c == "\n" || c == "\r" {
                    idx = subsetContent.index(after: idx)
                } else {
                    break
                }
            }
            if idx >= end { break }

            // Allow harmless XML comments `<!-- ... -->` inside the subset.
            if subsetContent[idx...].hasPrefix("<!--") {
                let afterOpen = subsetContent.index(idx, offsetBy: 4)
                guard let closeRange = subsetContent.range(of: "-->", range: afterOpen..<end) else {
                    return nil
                }
                idx = closeRange.upperBound
                continue
            }

            // Everything else MUST be a single `<!ENTITY name "namespace-uri">`.
            guard subsetContent[idx...].hasPrefix("<!") else {
                return nil
            }
            var scan = subsetContent.index(idx, offsetBy: 2)
            var quote: Character? = nil
            var declClose: String.Index? = nil
            while scan < end {
                let ch = subsetContent[scan]
                if let q = quote {
                    if ch == q { quote = nil }
                } else {
                    if ch == "\"" || ch == "'" {
                        quote = ch
                    } else if ch == "<" || ch == "[" {
                        return nil
                    } else if ch == ">" {
                        declClose = scan
                        break
                    }
                }
                scan = subsetContent.index(after: scan)
            }
            guard let closeAngle = declClose else { return nil }
            let declStr = String(subsetContent[idx...closeAngle])
            let ns = NSRange(declStr.startIndex..<declStr.endIndex, in: declStr)
            guard let match = entityRe.firstMatch(in: declStr, options: [], range: ns),
                  let nameRange = Range(match.range(at: 1), in: declStr)
            else {
                // Any SYSTEM/PUBLIC/parameter/ELEMENT/ATTLIST/NOTATION or recursive entity -> fail-closed.
                return nil
            }
            let uriRange = Range(match.range(at: 2), in: declStr) ?? Range(match.range(at: 3), in: declStr)
            guard let validURIRange = uriRange else { return nil }
            let name = String(declStr[nameRange])
            let uri = String(declStr[validURIRange])
            let uriLower = uri.lowercased()

            // Verify value is strictly an allowlisted static XML namespace URI (no `&`, no scripts, no file://).
            guard allowedXmlNamespacePrefixes.contains(where: { uriLower.hasPrefix($0) }),
                  !uri.contains("&"), !uri.contains("<"), !uri.contains(">"), !uri.contains("\"")
            else {
                return nil
            }
            // Disallow shadowing XML built-in entities.
            let nameLower = name.lowercased()
            if nameLower == "amp" || nameLower == "lt" || nameLower == "gt" || nameLower == "quot" || nameLower == "apos" {
                return nil
            }
            entities.append((name: name, uri: uri))
            if entities.count > 16 {
                return nil
            }
            idx = subsetContent.index(after: closeAngle)
        }
        return entities
    }

    private static func preScanAndStripSafeDoctype(_ raw: String, maxBytes: Int) -> String? {
        // 1. Inspect every `<!DOCTYPE ...>` declaration first so benign W3C SVG 1.1 headers
        //    (including Adobe Illustrator's `<!ENTITY ns_svg ...>` namespace subset) are validated,
        //    stripped, and non-recursively substituted before the global DTD ban runs.
        var text = raw
        var safeNamespaceEntities: [(name: String, uri: String)] = []

        if let dtRe = doctypeStartPattern {
            var searchStart = text.startIndex
            while searchStart < text.endIndex {
                let nsRange = NSRange(searchStart..<text.endIndex, in: text)
                guard let match = dtRe.firstMatch(in: text, options: [], range: nsRange),
                      let matchRange = Range(match.range, in: text)
                else { break }

                // Locate either `[` (internal subset) or closing `>` outside quotes.
                var idx = matchRange.upperBound
                var quote: Character? = nil
                var bracketStart: String.Index? = nil
                var closeIdx: String.Index? = nil
                while idx < text.endIndex {
                    let ch = text[idx]
                    if let q = quote {
                        if ch == q { quote = nil }
                    } else {
                        if ch == "\"" || ch == "'" {
                            quote = ch
                        } else if ch == "[" {
                            bracketStart = idx
                            break
                        } else if ch == ">" {
                            closeIdx = idx
                            break
                        }
                    }
                    idx = text.index(after: idx)
                }

                let headStr: String
                if let bStart = bracketStart {
                    headStr = String(text[matchRange.lowerBound..<bStart])
                    // Scan internal subset to matching `]` (ignoring quotes and `<!-- ... -->`), then expect whitespace + `>`.
                    var scan = text.index(after: bStart)
                    var subQuote: Character? = nil
                    var bracketEnd: String.Index? = nil
                    while scan < text.endIndex {
                        if subQuote == nil && text[scan...].hasPrefix("<!--") {
                            let afterComment = text.index(scan, offsetBy: 4)
                            guard let commentEnd = text.range(of: "-->", range: afterComment..<text.endIndex) else {
                                return nil
                            }
                            scan = commentEnd.upperBound
                            continue
                        }
                        let ch = text[scan]
                        if let q = subQuote {
                            if ch == q { subQuote = nil }
                        } else {
                            if ch == "\"" || ch == "'" {
                                subQuote = ch
                            } else if ch == "[" {
                                // Nested bracket inside internal subset -> fail-closed.
                                return nil
                            } else if ch == "]" {
                                bracketEnd = scan
                                break
                            }
                        }
                        scan = text.index(after: scan)
                    }
                    guard let bEnd = bracketEnd else { return nil }
                    var afterBracket = text.index(after: bEnd)
                    while afterBracket < text.endIndex {
                        let c = text[afterBracket]
                        if c == " " || c == "\t" || c == "\n" || c == "\r" {
                            afterBracket = text.index(after: afterBracket)
                        } else {
                            break
                        }
                    }
                    guard afterBracket < text.endIndex, text[afterBracket] == ">" else {
                        return nil
                    }
                    closeIdx = afterBracket

                    let subsetInner = String(text[text.index(after: bStart)..<bEnd])
                    guard let parsedEntities = parseBenignInternalNamespaceSubset(subsetInner) else {
                        return nil
                    }
                    safeNamespaceEntities.append(contentsOf: parsedEntities)
                    if safeNamespaceEntities.count > 16 {
                        return nil
                    }
                } else {
                    guard let endAngle = closeIdx else {
                        // Unclosed DOCTYPE -> fail-closed.
                        return nil
                    }
                    headStr = String(text[matchRange.lowerBound..<endAngle])
                }

                guard let endAngle = closeIdx else { return nil }
                let headTrimmed = headStr.trimmingCharacters(in: .whitespacesAndNewlines)
                let headNS = NSRange(headTrimmed.startIndex..<headTrimmed.endIndex, in: headTrimmed)
                guard let benignRe = benignW3CSvgDoctypeHeadPattern,
                      benignRe.firstMatch(in: headTrimmed, options: [], range: headNS) != nil
                else {
                    // External SYSTEM DTD or non-W3C DOCTYPE -> fail-closed.
                    return nil
                }

                // Strip benign W3C DOCTYPE (and its validated namespace subset) so downstream XML/CoreSVG
                // parsers never attempt a DTD fetch or see internal entity declarations.
                let fullDT = matchRange.lowerBound...endAngle
                text.replaceSubrange(fullDT, with: "")
                searchStart = matchRange.lowerBound
            }
        }

        // 2. Fail-closed on ANY remaining `<!ENTITY`, `<!ELEMENT`, `<!ATTLIST`, or `<!NOTATION` declaration.
        let postRange = NSRange(text.startIndex..<text.endIndex, in: text)
        if let re = forbiddenDTDPattern, re.firstMatch(in: text, options: [], range: postRange) != nil {
            return nil
        }

        // 3. Single-pass non-recursive substitution of validated Illustrator XML namespace entities
        //    with strict output byte budget enforcement to prevent ~85x amplification spikes.
        if !safeNamespaceEntities.isEmpty {
            for ent in safeNamespaceEntities {
                let token = "&\(ent.name);"
                if text.contains(token) {
                    let tokenBytes = token.utf8.count
                    let uriBytes = ent.uri.utf8.count
                    if uriBytes > tokenBytes {
                        var occurrences = 0
                        var cursor = text.startIndex
                        while let r = text.range(of: token, range: cursor..<text.endIndex) {
                            occurrences += 1
                            let growth = occurrences * (uriBytes - tokenBytes)
                            if text.utf8.count + growth > maxBytes {
                                return nil
                            }
                            cursor = r.upperBound
                        }
                    }
                    text = text.replacingOccurrences(of: token, with: ent.uri)
                    if text.utf8.count > maxBytes {
                        return nil
                    }
                }
            }
        }

        // 4. Strip any `<?xml-stylesheet ...?>` external stylesheet processing instructions.
        if let piRe = stylesheetPIPattern {
            let r = NSRange(text.startIndex..<text.endIndex, in: text)
            text = piRe.stringByReplacingMatches(in: text, options: [], range: r, withTemplate: "")
        }

        return text
    }

    // MARK: - URI & CSS Sanitization Helpers

    private static let allowedRasterDataPrefixRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^data:image/(?:png|jpeg|jpg|webp|gif);base64,[A-Za-z0-9+/=\r\n\t ]+$"#,
        options: [.caseInsensitive]
    )

    /// Validates a URI value for `href`, `xlink:href`, `src`, and CSS `url(...)`.
    /// Allows ONLY `#local-id` fragment references and safe base64 raster `data:image/(png|jpeg|jpg|webp|gif)` URIs.
    fileprivate static func sanitizeAllowedURI(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Build control-character-stripped lowercase view to defeat `java\tscript:` / `ht\ntp://` obfuscation.
        var normalized = ""
        normalized.reserveCapacity(trimmed.count)
        for scalar in trimmed.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value == 0x7F {
                continue
            }
            normalized.unicodeScalars.append(scalar)
        }
        let lowerNorm = normalized.lowercased()
        guard !lowerNorm.isEmpty else { return nil }

        // 1. Local fragment reference `#id` (strictly no scheme, slashes, or whitespace).
        if trimmed.hasPrefix("#") {
            guard trimmed.count >= 2 else { return nil }
            for scalar in trimmed.dropFirst().unicodeScalars {
                if scalar.value <= 0x20 || scalar.value == 0x7F {
                    return nil
                }
                switch scalar {
                case ":", "/", "\\", "(", ")", "<", ">", "\"", "'", ";":
                    return nil
                default:
                    break
                }
            }
            return trimmed
        }

        // 2. Safe base64 raster image data URI (explicitly excludes `data:image/svg+xml`, `data:text/html`, etc.).
        if lowerNorm.hasPrefix("data:image/") {
            let ns = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let re = allowedRasterDataPrefixRegex,
               re.firstMatch(in: trimmed, options: [], range: ns) != nil
            {
                return trimmed
            }
            return nil
        }

        // Block everything else (`javascript:`, `vbscript:`, `http://`, `https://`, `file://`, `ftp://`, `//`, paths).
        return nil
    }

    /// Checks whether an arbitrary attribute value carries a forbidden scheme (`javascript:`, `http(s)://`, `file://`, etc.).
    fileprivate static func containsForbiddenScheme(_ raw: String) -> Bool {
        var compact = ""
        compact.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value == 0x7F {
                continue
            }
            compact.unicodeScalars.append(scalar)
        }
        let lower = compact.lowercased()
        if lower.contains("javascript:")
            || lower.contains("vbscript:")
            || lower.contains("livescript:")
            || lower.contains("data:text/")
            || lower.contains("data:application/")
            || lower.contains("data:image/svg")
            || lower.contains("http://")
            || lower.contains("https://")
            || lower.contains("file://")
            || lower.contains("ftp://")
            || lower.hasPrefix("//")
        {
            return true
        }
        return false
    }

    /// Strips CSS comments (`/* ... */`) and decodes CSS backslash escapes so obfuscated
    /// `@import`, `expression(`, and `url(...)` rules cannot evade sanitization.
    private static func stripCSSCommentsAndEscapes(_ css: String) -> String {
        // Pass 1: Strip CSS comments `/* ... */` (unclosed comment drops remainder fail-closed).
        var noComments = ""
        noComments.reserveCapacity(css.count)
        let scalars = Array(css.unicodeScalars)
        var i = 0
        while i < scalars.count {
            if scalars[i] == "/" && (i + 1) < scalars.count && scalars[i + 1] == "*" {
                i += 2
                var closed = false
                while (i + 1) < scalars.count {
                    if scalars[i] == "*" && scalars[i + 1] == "/" {
                        i += 2
                        closed = true
                        break
                    }
                    i += 1
                }
                if !closed { break }
                noComments.append(" ")
            } else {
                noComments.unicodeScalars.append(scalars[i])
                i += 1
            }
        }

        // Pass 2: Decode CSS hex/character escapes (`\XX` or `\c`).
        let sc2 = Array(noComments.unicodeScalars)
        var decoded = ""
        decoded.reserveCapacity(sc2.count)
        var j = 0
        while j < sc2.count {
            if sc2[j] == "\\" && (j + 1) < sc2.count {
                let next = sc2[j + 1]
                if next == "\n" || next == "\r" {
                    j += 2
                    continue
                }
                if isHexScalar(next) {
                    var hexVal: UInt32 = 0
                    var k = j + 1
                    var count = 0
                    while k < sc2.count && count < 6 && isHexScalar(sc2[k]) {
                        hexVal = (hexVal << 4) | hexDigitValue(sc2[k])
                        k += 1
                        count += 1
                    }
                    // Consume single trailing whitespace per CSS Syntax Level 3.
                    if k < sc2.count && (sc2[k] == " " || sc2[k] == "\t" || sc2[k] == "\n" || sc2[k] == "\r") {
                        k += 1
                    }
                    if hexVal > 0 && hexVal <= 0x10FFFF, let uni = UnicodeScalar(hexVal) {
                        decoded.unicodeScalars.append(uni)
                    }
                    j = k
                } else {
                    decoded.unicodeScalars.append(next)
                    j += 2
                }
            } else {
                decoded.unicodeScalars.append(sc2[j])
                j += 1
            }
        }
        return decoded
    }

    private static let cssImportPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"@import\b[^;\r\n}]*(?:;|\r?\n|$)"#,
        options: [.caseInsensitive]
    )

    private static let cssExpressionPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"expression\s*\("#,
        options: [.caseInsensitive]
    )

    private static let cssBehaviorPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:behavior|-moz-binding)\s*:"#,
        options: [.caseInsensitive]
    )

    /// Sanitizes CSS text inside `<style>` blocks or inline `style="..."` attributes.
    fileprivate static func sanitizeCSS(_ raw: String) -> String {
        var text = stripCSSCommentsAndEscapes(raw)

        // Strip `@import` rules.
        if let re = cssImportPattern {
            let r = NSRange(text.startIndex..<text.endIndex, in: text)
            text = re.stringByReplacingMatches(in: text, options: [], range: r, withTemplate: "")
        }

        // Neutralize legacy dynamic script properties.
        if let re = cssExpressionPattern {
            let r = NSRange(text.startIndex..<text.endIndex, in: text)
            text = re.stringByReplacingMatches(in: text, options: [], range: r, withTemplate: "invalid(")
        }
        if let re = cssBehaviorPattern {
            let r = NSRange(text.startIndex..<text.endIndex, in: text)
            text = re.stringByReplacingMatches(in: text, options: [], range: r, withTemplate: "invalid-prop:")
        }

        // Validate every `url(...)` and `image-set(...)` reference inside CSS.
        text = sanitizeCSSURLs(text)
        text = sanitizeCSSImageSets(text)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let cssImageSetPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:-[a-z0-9-]+-)?image-set\s*\("#,
        options: [.caseInsensitive]
    )

    /// Neutralizes CSS `image-set(...)` / `-webkit-image-set(...)` calls (which accept bare quoted
    /// string URLs without `url(...)`) unless every quoted string inside is an allowlisted URI.
    fileprivate static func sanitizeCSSImageSets(_ input: String) -> String {
        guard let re = cssImageSetPattern else { return input }
        let fullRange = NSRange(input.startIndex..<input.endIndex, in: input)
        guard re.firstMatch(in: input, options: [], range: fullRange) != nil else {
            return input
        }
        var out = ""
        out.reserveCapacity(input.count)
        var cursor = input.startIndex
        while cursor < input.endIndex {
            let remRange = NSRange(cursor..<input.endIndex, in: input)
            guard let m = re.firstMatch(in: input, options: [], range: remRange),
                  let matchRange = Range(m.range, in: input)
            else {
                out.append(contentsOf: input[cursor..<input.endIndex])
                break
            }
            out.append(contentsOf: input[cursor..<matchRange.lowerBound])
            // Walk balanced parentheses starting right after `image-set(`.
            var idx = matchRange.upperBound
            var depth = 1
            var inQuote: Character? = nil
            var escaped = false
            while idx < input.endIndex && depth > 0 {
                let ch = input[idx]
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if let q = inQuote {
                    if ch == q { inQuote = nil }
                } else if ch == "\"" || ch == "'" {
                    inQuote = ch
                } else if ch == "(" {
                    depth += 1
                } else if ch == ")" {
                    depth -= 1
                }
                idx = input.index(after: idx)
            }
            // Replace image-set(...) with `none` so bare-string external URLs cannot bypass url() filtering.
            out.append("none")
            cursor = idx
        }
        return out
    }

    /// Scans and replaces any disallowed `url(...)` with `none`, preserving only `#local-id`
    /// and safe raster `data:image/(png|jpeg|jpg|webp|gif);base64,...` URIs.
    fileprivate static func sanitizeCSSURLs(_ input: String) -> String {
        let chars = Array(input)
        let n = chars.count
        var out = ""
        out.reserveCapacity(n)
        var i = 0

        while i < n {
            if i + 3 < n,
               (chars[i] == "u" || chars[i] == "U"),
               (chars[i + 1] == "r" || chars[i + 1] == "R"),
               (chars[i + 2] == "l" || chars[i + 2] == "L")
            {
                // Ensure `url` is not part of a longer identifier (e.g. `curl(...)`).
                let prevIsIdent = i > 0 && isCSSIdentChar(chars[i - 1])
                if !prevIsIdent {
                    var openParen = i + 3
                    while openParen < n && (chars[openParen] == " " || chars[openParen] == "\t" || chars[openParen] == "\n" || chars[openParen] == "\r") {
                        openParen += 1
                    }
                    if openParen < n && chars[openParen] == "(" {
                        var j = openParen + 1
                        var quote: Character? = nil
                        var closeParen: Int? = nil
                        while j < n {
                            let c = chars[j]
                            if let q = quote {
                                if c == q { quote = nil }
                            } else {
                                if c == "\"" || c == "'" {
                                    quote = c
                                } else if c == ")" {
                                    closeParen = j
                                    break
                                }
                            }
                            j += 1
                        }

                        guard let endParen = closeParen else {
                            // Unclosed `url(` -> fail-closed by replacing remainder with `none`.
                            out.append("none")
                            break
                        }

                        var inner = String(chars[(openParen + 1)..<endParen])
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if (inner.hasPrefix("\"") && inner.hasSuffix("\"") && inner.count >= 2)
                            || (inner.hasPrefix("'") && inner.hasSuffix("'") && inner.count >= 2)
                        {
                            inner = String(inner.dropFirst().dropLast())
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                        }

                        if let safeURI = sanitizeAllowedURI(inner) {
                            out.append("url(")
                            out.append(safeURI)
                            out.append(")")
                        } else {
                            out.append("none")
                        }
                        i = endParen + 1
                        continue
                    }
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    private static func isCSSIdentChar(_ c: Character) -> Bool {
        guard let s = c.unicodeScalars.first, c.unicodeScalars.count == 1 else { return false }
        let v = s.value
        return (v >= 0x41 && v <= 0x5A)
            || (v >= 0x61 && v <= 0x7A)
            || (v >= 0x30 && v <= 0x39)
            || v == 0x5F // _
            || v == 0x2D // -
    }

    private static func isHexScalar(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (v >= 0x30 && v <= 0x39)
            || (v >= 0x41 && v <= 0x46)
            || (v >= 0x61 && v <= 0x66)
    }

    private static func hexDigitValue(_ s: UnicodeScalar) -> UInt32 {
        let v = s.value
        if v >= 0x30 && v <= 0x39 { return v - 0x30 }
        if v >= 0x41 && v <= 0x46 { return v - 0x41 + 10 }
        return v - 0x61 + 10
    }

    fileprivate static func xmlEscapeText(_ s: String) -> String {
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

    fileprivate static func xmlEscapeAttr(_ s: String) -> String {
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

    fileprivate static func localNameOf(_ name: String) -> String {
        let lower = name.lowercased()
        if let colon = lower.lastIndex(of: ":") {
            return String(lower[lower.index(after: colon)...])
        }
        return lower
    }

    fileprivate static func isValidXMLName(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        for scalar in name.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value == 0x7F { return false }
            switch scalar {
            case "<", ">", "\"", "'", "/", "=", "&", ";":
                return false
            default:
                break
            }
        }
        return true
    }

    fileprivate static func isEventHandlerAttr(_ localName: String) -> Bool {
        guard localName.count >= 3, localName.hasPrefix("on") else { return false }
        let thirdIdx = localName.index(localName.startIndex, offsetBy: 2)
        guard let scalar = localName[thirdIdx].unicodeScalars.first else { return false }
        let v = scalar.value
        return (v >= 0x61 && v <= 0x7A) || (v >= 0x41 && v <= 0x5A)
    }
}

// MARK: - Foundation XMLParser Sanitizer Delegate

private final class SanitizerParserDelegate: NSObject, XMLParserDelegate {
    private static let blockedElements: Set<String> = [
        "script", "foreignobject", "iframe", "object", "embed", "applet",
        "meta", "link", "base", "handler", "listener",
        "audio", "video", "canvas", "form", "input", "textarea", "button",
        "select", "option", "frame", "frameset", "portal", "noscript",
    ]

    private static let smilElements: Set<String> = [
        "set", "animate", "animatetransform", "animatemotion", "animatecolor",
    ]

    private static let uriAttributes: Set<String> = [
        "href", "src", "data", "action", "poster",
    ]

    private static let blockedAttributes: Set<String> = [
        "srcdoc", "formaction", "ping", "dynsrc", "lowsrc", "background",
        "cite", "longdesc", "usemap", "manifest", "archive", "codebase", "classid",
    ]

    private static let smilValueAttributes: Set<String> = [
        "from", "to", "by", "values",
    ]

    private struct GraphNode {
        let isDefinitionContainer: Bool // <defs> or <symbol>
        var useTargets: [String]
        var children: [Int]
    }

    var output: String = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
    var aborted: Bool = false
    var sawSVGRoot: Bool = false

    private var skipSubtreeDepth: Int = 0
    private var totalElements: Int = 0
    private var openNodeStack: [Int] = []
    private var openElementNames: [String] = []
    private var insideStyleDepth: Int = 0
    private var styleBuffer: String = ""

    private var nodes: [GraphNode] = []
    private var idToNode: [String: Int] = [:]

    // MARK: Fail-Closed DTD / Entity Callbacks (Defense-in-Depth)

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        abort(parser)
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        abort(parser)
    }

    func parser(_ parser: XMLParser, foundUnparsedEntityDeclarationWithName name: String, publicID: String?, systemID: String?, notationName: String?) {
        abort(parser)
    }

    func parser(_ parser: XMLParser, foundNotationDeclarationWithName name: String, publicID: String?, systemID: String?) {
        abort(parser)
    }

    func parser(_ parser: XMLParser, foundElementDeclarationWithName elementName: String, model: String) {
        abort(parser)
    }

    func parser(_ parser: XMLParser, foundAttributeDeclarationWithName attributeName: String, forElement elementName: String, type: String?, defaultValue: String?) {
        abort(parser)
    }

    func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? {
        abort(parser)
        return nil
    }

    private func abort(_ parser: XMLParser) {
        aborted = true
        parser.abortParsing()
    }

    // MARK: Element & Content Callbacks

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if aborted { return }

        if skipSubtreeDepth > 0 {
            skipSubtreeDepth += 1
            return
        }

        totalElements += 1
        if totalElements > SVGSanitizer.maxElementCount || openNodeStack.count >= SVGSanitizer.maxElementDepth {
            abort(parser)
            return
        }

        guard SVGSanitizer.isValidXMLName(elementName) else {
            abort(parser)
            return
        }

        let local = SVGSanitizer.localNameOf(elementName)

        // Enforce `<svg>` root element.
        if !sawSVGRoot {
            guard local == "svg" else {
                abort(parser)
                return
            }
            sawSVGRoot = true
        }

        // Strip dangerous active/embedded elements and their entire subtrees.
        if Self.blockedElements.contains(local) {
            skipSubtreeDepth = 1
            return
        }

        // Block SMIL `<set>` / `<animate*>` targeting URI, event handler, or style attributes.
        if Self.smilElements.contains(local) {
            for (k, v) in attributeDict where SVGSanitizer.localNameOf(k) == "attributename" {
                let targetLocal = SVGSanitizer.localNameOf(v.trimmingCharacters(in: .whitespacesAndNewlines))
                if Self.uriAttributes.contains(targetLocal)
                    || targetLocal == "style"
                    || Self.blockedAttributes.contains(targetLocal)
                    || SVGSanitizer.isEventHandlerAttr(targetLocal)
                {
                    skipSubtreeDepth = 1
                    return
                }
            }
        }

        // Sanitize attributes deterministically.
        var sanitizedAttrs: [(String, String)] = []
        sanitizedAttrs.reserveCapacity(attributeDict.count)
        var elementIds: [String] = []
        var useTargets: [String] = []

        for key in attributeDict.keys.sorted() {
            guard SVGSanitizer.isValidXMLName(key), let rawVal = attributeDict[key] else { continue }
            let keyLower = key.lowercased()
            let localKey = SVGSanitizer.localNameOf(keyLower)

            // 1. Strip all `on*` inline event handlers and explicitly dangerous attributes.
            if SVGSanitizer.isEventHandlerAttr(localKey) || Self.blockedAttributes.contains(localKey) {
                continue
            }

            // 2. Preserve standard XML namespace declarations (`xmlns` / `xmlns:*`).
            if keyLower == "xmlns" || keyLower.hasPrefix("xmlns:") {
                let compact = rawVal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if compact.hasPrefix("javascript:") || compact.hasPrefix("vbscript:") || compact.hasPrefix("data:") {
                    continue
                }
                sanitizedAttrs.append((key, rawVal))
                continue
            }

            // 3. Strictly filter URI-bearing attributes (`href`, `xlink:href`, `src`, `data`, `action`, `poster`).
            if Self.uriAttributes.contains(localKey) {
                if let safeURI = SVGSanitizer.sanitizeAllowedURI(rawVal) {
                    sanitizedAttrs.append((key, safeURI))
                    if local == "use" && localKey == "href" && safeURI.hasPrefix("#") {
                        let target = String(safeURI.dropFirst())
                        if !target.isEmpty && !useTargets.contains(target) {
                            useTargets.append(target)
                        }
                    }
                }
                continue
            }

            // 4. Sanitize inline CSS `style="..."`.
            if localKey == "style" {
                let cleanedCSS = SVGSanitizer.sanitizeCSS(rawVal)
                if !cleanedCSS.isEmpty {
                    sanitizedAttrs.append((key, cleanedCSS))
                }
                continue
            }

            // 5. Sanitize SMIL animation value attributes (`from`, `to`, `by`, `values`).
            if Self.smilElements.contains(local) && Self.smilValueAttributes.contains(localKey) {
                let cleaned = rawVal.lowercased().contains("url(") ? SVGSanitizer.sanitizeCSSURLs(rawVal) : rawVal
                if SVGSanitizer.containsForbiddenScheme(cleaned) {
                    continue
                }
                sanitizedAttrs.append((key, cleaned))
                continue
            }

            // 6. All other presentation / geometry attributes (`fill`, `stroke`, `filter`, `clip-path`, `mask`, ...).
            let processedVal = rawVal.lowercased().contains("url(") ? SVGSanitizer.sanitizeCSSURLs(rawVal) : rawVal
            if SVGSanitizer.containsForbiddenScheme(processedVal) {
                continue
            }
            if localKey == "id" {
                let trimmedId = processedVal.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedId.isEmpty && !elementIds.contains(trimmedId) {
                    elementIds.append(trimmedId)
                }
            }
            sanitizedAttrs.append((key, processedVal))
        }

        // Record node in `<use>` dependency graph (tracking ALL id/href variants so `a:href`/`z:id` cannot shadow).
        let nodeIdx = nodes.count
        let isDefContainer = (local == "defs" || local == "symbol")
        nodes.append(GraphNode(isDefinitionContainer: isDefContainer, useTargets: useTargets, children: []))
        if let parentIdx = openNodeStack.last {
            nodes[parentIdx].children.append(nodeIdx)
        }
        for eid in elementIds where idToNode[eid] == nil {
            idToNode[eid] = nodeIdx
        }
        openNodeStack.append(nodeIdx)
        openElementNames.append(elementName)

        // Emit sanitized start tag.
        output.append("<")
        output.append(elementName)
        for (k, v) in sanitizedAttrs {
            output.append(" ")
            output.append(k)
            output.append("=\"")
            output.append(SVGSanitizer.xmlEscapeAttr(v))
            output.append("\"")
        }
        output.append(">")

        if local == "style" {
            insideStyleDepth += 1
            if insideStyleDepth == 1 {
                styleBuffer.removeAll(keepingCapacity: true)
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if aborted || skipSubtreeDepth > 0 { return }
        if insideStyleDepth > 0 {
            styleBuffer.append(string)
        } else {
            output.append(SVGSanitizer.xmlEscapeText(string))
        }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if aborted || skipSubtreeDepth > 0 { return }
        guard let str = String(data: CDATABlock, encoding: .utf8) else { return }
        if insideStyleDepth > 0 {
            styleBuffer.append(str)
        } else {
            output.append(SVGSanitizer.xmlEscapeText(str))
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if aborted { return }

        if skipSubtreeDepth > 0 {
            skipSubtreeDepth -= 1
            return
        }

        let local = SVGSanitizer.localNameOf(elementName)
        if local == "style" && insideStyleDepth > 0 {
            insideStyleDepth -= 1
            if insideStyleDepth == 0 {
                let cleanedCSS = SVGSanitizer.sanitizeCSS(styleBuffer)
                styleBuffer.removeAll(keepingCapacity: true)
                if !cleanedCSS.isEmpty {
                    output.append(SVGSanitizer.xmlEscapeText(cleanedCSS))
                }
            }
        }

        if !openNodeStack.isEmpty {
            openNodeStack.removeLast()
        }
        let closingName = openElementNames.isEmpty ? elementName : openElementNames.removeLast()
        output.append("</")
        output.append(closingName)
        output.append(">")
    }

    // MARK: `<use>` Graph Cycle, Depth (<= 8) & Expansion (<= 512) Validation

    func validateUseGraph(maxDepth: Int, maxExpansions: Int) -> Bool {
        guard !nodes.isEmpty else { return false }

        var totalExpansions = 0
        var visiting = Set<String>()

        func traverseRendered(_ nodeIdx: Int, useDepth: Int, insideExpansion: Bool) -> Bool {
            let node = nodes[nodeIdx]
            // Direct `<defs>`/`<symbol>` definitions are not rendered unless referenced via `<use>`.
            if !insideExpansion && node.isDefinitionContainer {
                return true
            }

            for target in node.useTargets {
                if visiting.contains(target) {
                    return false // Cycle detected
                }
                totalExpansions += 1
                if totalExpansions > maxExpansions {
                    return false // Expansion bomb
                }
                let nextDepth = useDepth + 1
                if nextDepth > maxDepth {
                    return false // Nesting depth exceeded
                }
                if let targetIdx = idToNode[target] {
                    visiting.insert(target)
                    let ok = traverseRendered(targetIdx, useDepth: nextDepth, insideExpansion: true)
                    visiting.remove(target)
                    if !ok { return false }
                }
            }

            for child in node.children {
                if !traverseRendered(child, useDepth: useDepth, insideExpansion: insideExpansion) {
                    return false
                }
            }
            return true
        }

        // Pass 1: Validate full rendered expansion budget & depth starting at root `<svg>`.
        guard traverseRendered(0, useDepth: 0, insideExpansion: false) else {
            return false
        }

        // Pass 2: O(V + E) 3-color cycle & max-depth DP over ALL nodes (including unreferenced `<defs>`/`<symbol>`).
        // state: 0 = unvisited, 1 = visiting (active stack), 2 = finished (memoized max `<use>` depth in `depthMemo`).
        var state = [UInt8](repeating: 0, count: nodes.count)
        var depthMemo = [Int](repeating: 0, count: nodes.count)

        func computeMaxUseDepth(_ nodeIdx: Int) -> Int? {
            if state[nodeIdx] == 1 {
                return nil // Cycle detected
            }
            if state[nodeIdx] == 2 {
                return depthMemo[nodeIdx]
            }
            state[nodeIdx] = 1
            var best = 0
            let node = nodes[nodeIdx]
            for target in node.useTargets {
                if let targetIdx = idToNode[target] {
                    guard let subDepth = computeMaxUseDepth(targetIdx) else { return nil }
                    let candidate = 1 + subDepth
                    if candidate > maxDepth { return nil }
                    if candidate > best { best = candidate }
                } else {
                    if 1 > maxDepth { return nil }
                    if 1 > best { best = 1 }
                }
            }
            for child in node.children {
                guard let childDepth = computeMaxUseDepth(child) else { return nil }
                if childDepth > maxDepth { return nil }
                if childDepth > best { best = childDepth }
            }
            state[nodeIdx] = 2
            depthMemo[nodeIdx] = best
            return best
        }

        for idx in 0..<nodes.count where state[idx] == 0 {
            guard computeMaxUseDepth(idx) != nil else {
                return false
            }
        }

        return true
    }
}
