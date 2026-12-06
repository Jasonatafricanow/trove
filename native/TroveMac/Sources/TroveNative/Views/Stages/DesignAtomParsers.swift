import AppKit
import CoreGraphics
import Foundation
import SQLite3
import SwiftUI

// MARK: - Color Space Math (OKLCH, SwiftUI Color, CSS Variables & WCAG 2.1 Contrast)

enum DesignAtomAltCopyFormat: String, CaseIterable, Identifiable, Sendable {
    case oklch = "OKLCH"
    case swiftUI = "SwiftUI"
    case cssVar = "CSS Var"

    var id: String { rawValue }
}

enum DesignAtomColorMath {
    struct RGB: Equatable, Sendable {
        let r: Double
        let g: Double
        let b: Double
    }

    static func parseHex(_ raw: String) -> RGB? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        if clean.count == 6, let v = UInt32(clean, radix: 16) {
            return RGB(
                r: Double((v >> 16) & 0xFF) / 255.0,
                g: Double((v >> 8) & 0xFF) / 255.0,
                b: Double(v & 0xFF) / 255.0
            )
        }
        if clean.count == 8, let v = UInt32(clean, radix: 16) {
            return RGB(
                r: Double((v >> 24) & 0xFF) / 255.0,
                g: Double((v >> 16) & 0xFF) / 255.0,
                b: Double((v >> 8) & 0xFF) / 255.0
            )
        }
        if clean.count == 3, let v = UInt32(clean, radix: 16) {
            return RGB(
                r: Double(((v >> 8) & 0xF) * 17) / 255.0,
                g: Double(((v >> 4) & 0xF) * 17) / 255.0,
                b: Double((v & 0xF) * 17) / 255.0
            )
        }
        return nil
    }

    static func formatHex(_ rgb: RGB) -> String {
        let ri = max(0, min(255, Int((rgb.r * 255.0).rounded())))
        let gi = max(0, min(255, Int((rgb.g * 255.0).rounded())))
        let bi = max(0, min(255, Int((rgb.b * 255.0).rounded())))
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }

    static func color(fromHex hex: String) -> Color {
        if let rgb = parseHex(hex) {
            return Color(red: rgb.r, green: rgb.g, blue: rgb.b)
        }
        return Color.gray
    }

    /// Parses `#RGB`, `#RRGGBB`, `#RRGGBBAA`, `rgb(...)`, `rgba(...)`, `hsl(...)`, `hsla(...)`, and `oklch(...)`.
    static func parseCSSColor(_ raw: String) -> RGB? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("#") {
            return parseHex(trimmed)
        }
        let lower = trimmed.lowercased()
        guard let openIdx = lower.firstIndex(of: "("),
              let closeIdx = lower.lastIndex(of: ")"),
              openIdx < closeIdx
        else { return nil }
        let fn = String(lower[..<openIdx]).trimmingCharacters(in: .whitespaces)
        let argsRaw = String(lower[lower.index(after: openIdx)..<closeIdx])
            .replacingOccurrences(of: "/", with: " ")
            .replacingOccurrences(of: ",", with: " ")
        let parts = argsRaw.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard parts.count >= 3 else { return nil }

        func parseChannel(_ s: String, maxVal: Double) -> Double? {
            if s.hasSuffix("%"), let v = Double(s.dropLast()) {
                return max(0, min(1, v / 100.0))
            }
            guard let v = Double(s) else { return nil }
            return max(0, min(1, v / maxVal))
        }

        func parseAngleDeg(_ s: String) -> Double? {
            if s.hasSuffix("deg"), let v = Double(s.dropLast(3)) { return v }
            if s.hasSuffix("turn"), let v = Double(s.dropLast(4)) { return v * 360.0 }
            if s.hasSuffix("rad"), let v = Double(s.dropLast(3)) { return v * 180.0 / .pi }
            return Double(s)
        }

        switch fn {
        case "rgb", "rgba":
            guard let r = parseChannel(parts[0], maxVal: 255.0),
                  let g = parseChannel(parts[1], maxVal: 255.0),
                  let b = parseChannel(parts[2], maxVal: 255.0)
            else { return nil }
            return RGB(r: r, g: g, b: b)

        case "hsl", "hsla":
            guard let hDeg = parseAngleDeg(parts[0]),
                  let s = parseChannel(parts[1], maxVal: 100.0),
                  let l = parseChannel(parts[2], maxVal: 100.0)
            else { return nil }
            return hslToRGB(hDeg: hDeg, s: s, l: l)

        case "oklch":
            let lVal: Double? = parts[0].hasSuffix("%")
                ? Double(parts[0].dropLast()).map { $0 / 100.0 }
                : Double(parts[0])
            guard let L = lVal,
                  let C = Double(parts[1]),
                  let H = parseAngleDeg(parts[2])
            else { return nil }
            return oklchToRGB(l: L, c: C, hDeg: H)

        default:
            return nil
        }
    }

    static func hslToRGB(hDeg: Double, s: Double, l: Double) -> RGB {
        let h = ((hDeg.truncatingRemainder(dividingBy: 360.0)) + 360.0).truncatingRemainder(dividingBy: 360.0) / 360.0
        let sat = max(0, min(1, s))
        let lig = max(0, min(1, l))
        if sat <= 0.0001 { return RGB(r: lig, g: lig, b: lig) }
        let q = lig < 0.5 ? lig * (1.0 + sat) : lig + sat - lig * sat
        let p = 2.0 * lig - q
        func hue2rgb(_ tIn: Double) -> Double {
            var t = tIn
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6.0 { return p + (q - p) * 6.0 * t }
            if t < 1.0 / 2.0 { return q }
            if t < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - t) * 6.0 }
            return p
        }
        return RGB(r: hue2rgb(h + 1.0 / 3.0), g: hue2rgb(h), b: hue2rgb(h - 1.0 / 3.0))
    }

    /// Exact Björn Ottosson OKLCH -> sRGB conversion.
    static func oklchToRGB(l: Double, c: Double, hDeg: Double) -> RGB {
        let rad = hDeg * .pi / 180.0
        let a = c * cos(rad)
        let b = c * sin(rad)

        let l_ = l + 0.3963377774 * a + 0.2158037573 * b
        let m_ = l - 0.1055613458 * a - 0.0638541728 * b
        let s_ = l - 0.0894841775 * a - 1.2914855480 * b

        let l3 = l_ * l_ * l_
        let m3 = m_ * m_ * m_
        let s3 = s_ * s_ * s_

        let lr =  4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3
        let lg = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3
        let lb = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3

        func linearToSRGB(_ v: Double) -> Double {
            let cl = max(0, min(1, v))
            return cl <= 0.0031308 ? (12.92 * cl) : (1.055 * pow(cl, 1.0 / 2.4) - 0.055)
        }
        return RGB(r: linearToSRGB(lr), g: linearToSRGB(lg), b: linearToSRGB(lb))
    }

    static func srgbToLinear(_ c: Double) -> Double {
        c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
    }

    /// Exact Björn Ottosson sRGB -> OKLCH conversion.
    static func toOKLCH(_ rgb: RGB) -> (l: Double, c: Double, h: Double) {
        let lr = srgbToLinear(rgb.r)
        let lg = srgbToLinear(rgb.g)
        let lb = srgbToLinear(rgb.b)

        let l = 0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb
        let m = 0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb
        let s = 0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb

        let l_ = cbrt(max(0, l))
        let m_ = cbrt(max(0, m))
        let s_ = cbrt(max(0, s))

        let L = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_
        let a = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_
        let b = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_

        let C = hypot(a, b)
        var H = atan2(b, a) * 180.0 / .pi
        if H < 0 { H += 360.0 }
        return (max(0, min(1, L)), C, C < 0.0001 ? 0 : H)
    }

    static func formatOKLCH(_ rgb: RGB) -> String {
        let v = toOKLCH(rgb)
        return String(format: "oklch(%.3f %.3f %.1f)", v.l, v.c, v.h)
    }

    static func formatSwiftUIColor(_ rgb: RGB) -> String {
        String(format: "Color(red: %.3f, green: %.3f, blue: %.3f)", rgb.r, rgb.g, rgb.b)
    }

    static func formatCSSVariable(index: Int, hex: String, tokenName: String? = nil) -> String {
        let name = (tokenName?.isEmpty == false) ? tokenName! : "swatch-\(index + 1)"
        return "--\(name): \(hex.uppercased());"
    }

    static func relativeLuminance(_ rgb: RGB) -> Double {
        0.2126 * srgbToLinear(rgb.r) + 0.7152 * srgbToLinear(rgb.g) + 0.0722 * srgbToLinear(rgb.b)
    }

    static func contrastRatio(_ a: RGB, _ b: RGB) -> Double {
        let la = relativeLuminance(a)
        let lb = relativeLuminance(b)
        let hi = max(la, lb)
        let lo = min(la, lb)
        return (hi + 0.05) / (lo + 0.05)
    }

    static func wcagGrade(ratio: Double) -> String {
        if ratio >= 7.0 { return "AAA" }
        if ratio >= 4.5 { return "AA" }
        if ratio >= 3.0 { return "AA+" }
        return "Fail"
    }
}

// MARK: - Easing Math (Cubic-Bezier Newton Solver & Damped Spring)

enum EasingEvalMath {
    static func evalCubicBezier(t: Double, x1: Double, y1: Double, x2: Double, y2: Double) -> Double {
        let clamped = max(0, min(1, t))
        func sampleX(_ u: Double) -> Double {
            let inv = 1 - u
            return 3 * inv * inv * u * x1 + 3 * inv * u * u * x2 + u * u * u
        }
        func sampleDX(_ u: Double) -> Double {
            let inv = 1 - u
            return 3 * inv * inv * x1 + 6 * inv * u * (x2 - x1) + 3 * u * u * (1 - x2)
        }
        func sampleY(_ u: Double) -> Double {
            let inv = 1 - u
            return 3 * inv * inv * u * y1 + 3 * inv * u * u * y2 + u * u * u
        }
        var u = clamped
        for _ in 0..<8 {
            let err = sampleX(u) - clamped
            if abs(err) < 1e-5 { break }
            let dx = sampleDX(u)
            if abs(dx) < 1e-6 { break }
            u = max(0, min(1, u - err / dx))
        }
        return sampleY(u)
    }

    /// Evaluates normalized damped harmonic spring displacement `[0 -> 1]` at `t` seconds.
    static func evalSpring(t: Double, response: Double, dampingFraction: Double) -> Double {
        guard t > 0 else { return 0 }
        let omega0 = (2.0 * .pi) / max(0.05, response)
        let zeta = max(0.05, min(2.0, dampingFraction))
        if zeta < 1.0 {
            let omegaD = omega0 * sqrt(1.0 - zeta * zeta)
            let env = exp(-zeta * omega0 * t)
            let coeff = (zeta * omega0) / omegaD
            return 1.0 - env * (cos(omegaD * t) + coeff * sin(omegaD * t))
        } else if abs(zeta - 1.0) < 0.001 {
            let env = exp(-omega0 * t)
            return 1.0 - env * (1.0 + omega0 * t)
        } else {
            let r1 = -omega0 * (zeta - sqrt(zeta * zeta - 1.0))
            let r2 = -omega0 * (zeta + sqrt(zeta * zeta - 1.0))
            let c1 = r2 / (r2 - r1)
            let c2 = -r1 / (r2 - r1)
            return 1.0 - (c1 * exp(r1 * t) + c2 * exp(r2 * t))
        }
    }
}

// MARK: - Lightweight Header-Only Safetensors & ComfyUI Topology Parsers

struct SafetensorsHeaderSummary: Equatable, Sendable {
    let architecture: String
    let precisionSummary: String
    let tensorCount: Int
    let triggerWords: [String]
    let metadataPairs: [(key: String, value: String)]

    static func == (lhs: SafetensorsHeaderSummary, rhs: SafetensorsHeaderSummary) -> Bool {
        lhs.architecture == rhs.architecture
            && lhs.precisionSummary == rhs.precisionSummary
            && lhs.tensorCount == rhs.tensorCount
            && lhs.triggerWords == rhs.triggerWords
    }

    /// Zero-weight-load reader: reads ONLY the 8-byte header length + JSON header (capped at 2 MiB).
    static func inspect(url: URL, fallbackArch: String?) -> SafetensorsHeaderSummary? {
        guard !ICloudPlatformService.isDataless(path: url.path),
              let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let lenData = try? fh.read(upToCount: 8), lenData.count == 8 else { return nil }
        let headerLen = lenData.withUnsafeBytes { $0.load(as: UInt64.self).littleEndian }
        guard headerLen >= 2, headerLen <= 2 * 1024 * 1024 else { return nil }
        guard let jsonData = try? fh.read(upToCount: Int(headerLen)),
              let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any]
        else { return nil }

        var dtypes: [String: Int] = [:]
        var tensorCount = 0
        var hasFluxKeys = false
        var hasLoraKeys = false
        var hasSDXLKeys = false
        var hasSD3Keys = false

        for (k, v) in root {
            if k == "__metadata__" { continue }
            tensorCount += 1
            if k.contains("lora_") { hasLoraKeys = true }
            if k.contains("double_blocks") || k.contains("single_blocks") { hasFluxKeys = true }
            if k.contains("conditioner.embedders.1") { hasSDXLKeys = true }
            if k.contains("joint_blocks") { hasSD3Keys = true }
            if let tDict = v as? [String: Any], let dt = tDict["dtype"] as? String {
                dtypes[dt, default: 0] += 1
            }
        }

        let meta = (root["__metadata__"] as? [String: Any]) ?? [:]
        var triggers: [String] = []
        for k in ["modelspec.trigger_phrase", "trigger_words", "ss_output_name"] {
            if let s = meta[k] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                triggers.append(contentsOf: s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            }
        }
        if let tagFreqRaw = meta["ss_tag_frequency"] as? String,
           let td = tagFreqRaw.data(using: .utf8),
           let tfObj = try? JSONSerialization.jsonObject(with: td) as? [String: Any]
        {
            var counts: [(String, Int)] = []
            for (_, inner) in tfObj {
                if let map = inner as? [String: NSNumber] {
                    for (tag, n) in map { counts.append((tag, n.intValue)) }
                }
            }
            counts.sort { $0.1 > $1.1 }
            for (t, _) in counts.prefix(8) where !triggers.contains(t) {
                triggers.append(t)
            }
        }

        let arch: String = {
            if let a = fallbackArch, !a.isEmpty { return a }
            if let spec = meta["modelspec.architecture"] as? String, !spec.isEmpty { return spec }
            if let base = meta["ss_base_model_version"] as? String, !base.isEmpty { return base }
            if hasFluxKeys { return hasLoraKeys ? "Flux LoRA" : "Flux" }
            if hasSD3Keys { return hasLoraKeys ? "SD3 LoRA" : "SD 3" }
            if hasSDXLKeys { return hasLoraKeys ? "SDXL LoRA" : "SDXL" }
            if hasLoraKeys { return "LoRA" }
            return "Safetensors"
        }()

        let precSummary = dtypes
            .sorted { $0.value > $1.value }
            .prefix(3)
            .map { "\($0.key) (\($0.value))" }
            .joined(separator: " · ")

        var pairs: [(String, String)] = []
        for k in ["modelspec.title", "modelspec.author", "ss_network_dim", "ss_network_alpha", "ss_resolution"] {
            if let s = meta[k] as? String, !s.isEmpty {
                pairs.append((k, s))
            }
        }

        return SafetensorsHeaderSummary(
            architecture: arch,
            precisionSummary: precSummary.isEmpty ? "Unknown" : precSummary,
            tensorCount: tensorCount,
            triggerWords: Array(triggers.prefix(12)),
            metadataPairs: pairs
        )
    }
}

struct ComfyWorkflowSummary: Equatable, Sendable {
    let nodeCount: Int
    let linkCount: Int
    let checkpoints: [String]
    let loras: [String]
    let samplerSummary: String?
    let positivePrompts: [String]
    let negativePrompts: [String]
    let topNodeTypes: [(type: String, count: Int)]

    static func == (lhs: ComfyWorkflowSummary, rhs: ComfyWorkflowSummary) -> Bool {
        lhs.nodeCount == rhs.nodeCount && lhs.linkCount == rhs.linkCount
            && lhs.checkpoints == rhs.checkpoints && lhs.loras == rhs.loras
            && lhs.samplerSummary == rhs.samplerSummary
            && lhs.positivePrompts == rhs.positivePrompts
            && lhs.negativePrompts == rhs.negativePrompts
    }

    static func parse(jsonString: String) -> ComfyWorkflowSummary? {
        guard let data = jsonString.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        var typeCounts: [String: Int] = [:]
        var ckpts: [String] = []
        var loras: [String] = []
        var samplerInfo: String? = nil
        var positives: [String] = []
        var negatives: [String] = []
        var nodeCount = 0
        var linkCount = 0

        func appendPrompt(_ raw: String, isNegative: Bool) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count >= 2 else { return }
            if isNegative {
                if !negatives.contains(trimmed) { negatives.append(trimmed) }
            } else {
                if !positives.contains(trimmed) { positives.append(trimmed) }
            }
        }

        if let nodes = root["nodes"] as? [[String: Any]] {
            nodeCount = nodes.count
            let rawLinks = (root["links"] as? [Any]) ?? []
            linkCount = rawLinks.count

            // Build map of linkId -> target input name (e.g. "positive" / "negative") from nodes' inputs
            var negativeSourceNodeIds = Set<Int>()
            var linkOriginById: [Int: Int] = [:]
            for linkItem in rawLinks {
                if let arr = linkItem as? [Any], arr.count >= 4,
                   let lid = (arr[0] as? NSNumber)?.intValue,
                   let srcId = (arr[1] as? NSNumber)?.intValue
                {
                    linkOriginById[lid] = srcId
                }
            }
            for node in nodes {
                guard let inputs = node["inputs"] as? [[String: Any]] else { continue }
                for inp in inputs {
                    let inName = ((inp["name"] as? String) ?? "").lowercased()
                    if inName.contains("negative"), let lid = (inp["link"] as? NSNumber)?.intValue,
                       let srcId = linkOriginById[lid]
                    {
                        negativeSourceNodeIds.insert(srcId)
                    }
                }
            }

            for node in nodes {
                let t = (node["type"] as? String) ?? "Node"
                let tLow = t.lowercased()
                let titleLow = ((node["title"] as? String) ?? "").lowercased()
                let nodeId = (node["id"] as? NSNumber)?.intValue ?? -1
                typeCounts[t, default: 0] += 1
                let widgets = (node["widgets_values"] as? [Any]) ?? []
                if tLow.contains("checkpoint"), let first = widgets.first as? String, !ckpts.contains(first) {
                    ckpts.append(first)
                } else if tLow.contains("lora"), let first = widgets.first as? String, !loras.contains(first) {
                    loras.append(first)
                } else if tLow.contains("ksampler"), samplerInfo == nil {
                    let nums = widgets.compactMap { ($0 as? NSNumber)?.doubleValue }
                    let strs = widgets.compactMap { $0 as? String }
                    if !strs.isEmpty || !nums.isEmpty {
                        samplerInfo = (strs.prefix(2) + nums.prefix(3).map { String(format: "%.2g", $0) }).joined(separator: " · ")
                    }
                } else if tLow.contains("cliptextencode") || tLow.contains("prompt") {
                    let isNeg = negativeSourceNodeIds.contains(nodeId)
                        || titleLow.contains("negative")
                        || titleLow.contains("neg")
                        || tLow.contains("negative")
                    for w in widgets {
                        if let s = w as? String {
                            appendPrompt(s, isNegative: isNeg)
                        }
                    }
                }
            }
        } else {
            // API prompt format: { "1": { "class_type": "...", "inputs": { ... } } }
            var negativeNodeKeys = Set<String>()
            for (_, rawVal) in root {
                guard let node = rawVal as? [String: Any],
                      let inputs = node["inputs"] as? [String: Any]
                else { continue }
                if let negRef = inputs["negative"] as? [Any], let first = negRef.first {
                    negativeNodeKeys.insert("\(first)")
                }
            }

            for (key, rawVal) in root {
                guard let node = rawVal as? [String: Any],
                      let cls = node["class_type"] as? String
                else { continue }
                let clsLow = cls.lowercased()
                nodeCount += 1
                typeCounts[cls, default: 0] += 1
                let inputs = (node["inputs"] as? [String: Any]) ?? [:]
                for (_, iv) in inputs {
                    if let arr = iv as? [Any], arr.count == 2 { linkCount += 1 }
                }
                if let ck = inputs["ckpt_name"] as? String, !ckpts.contains(ck) { ckpts.append(ck) }
                if let lr = inputs["lora_name"] as? String, !loras.contains(lr) { loras.append(lr) }
                if clsLow.contains("sampler"), samplerInfo == nil {
                    var parts: [String] = []
                    if let steps = (inputs["steps"] as? NSNumber)?.intValue { parts.append("\(steps) steps") }
                    if let cfg = (inputs["cfg"] as? NSNumber)?.doubleValue { parts.append(String(format: "CFG %.1f", cfg)) }
                    if let sn = inputs["sampler_name"] as? String { parts.append(sn) }
                    if let sc = inputs["scheduler"] as? String { parts.append(sc) }
                    if !parts.isEmpty { samplerInfo = parts.joined(separator: " · ") }
                }
                if clsLow.contains("cliptextencode") || clsLow.contains("prompt") {
                    let metaTitle = ((node["_meta"] as? [String: Any])?["title"] as? String ?? "").lowercased()
                    let isNeg = negativeNodeKeys.contains(key) || metaTitle.contains("negative") || metaTitle.contains("neg") || clsLow.contains("negative")
                    for promptKey in ["text", "text_g", "text_l", "prompt", "positive", "string"] {
                        if let s = inputs[promptKey] as? String {
                            appendPrompt(s, isNegative: isNeg)
                        }
                    }
                    if let negText = inputs["negative"] as? String {
                        appendPrompt(negText, isNegative: true)
                    }
                }
            }
        }

        guard nodeCount > 0 else { return nil }
        let top = typeCounts.sorted { $0.value > $1.value }.prefix(10).map { ($0.key, $0.value) }
        return ComfyWorkflowSummary(
            nodeCount: nodeCount,
            linkCount: linkCount,
            checkpoints: ckpts,
            loras: loras,
            samplerSummary: samplerInfo,
            positivePrompts: Array(positives.prefix(6)),
            negativePrompts: Array(negatives.prefix(4)),
            topNodeTypes: top
        )
    }
}

// MARK: - Pure-Swift Binary Palette Parsers (.ase / .aco / .clr / .swatches / .gpl / Design Tokens)

struct DesignAtomSwatch: Identifiable, Equatable, Sendable {
    let id: String
    let name: String?
    let group: String?
    let hex: String
    let rgb: DesignAtomColorMath.RGB
}

enum DesignPaletteParser {
    private static let maxFileBytes = 16 * 1024 * 1024
    private static let maxSwatches = 128

    static func parse(
        url: URL?,
        ext: String,
        payloadSwatches: [String],
        payloadJson: String?,
        payloadText: String?
    ) -> [DesignAtomSwatch] {
        // 1. Virtual payload swatches / tokens
        if !payloadSwatches.isEmpty {
            return makeSwatches(fromHexes: payloadSwatches)
        }
        if let json = payloadJson, !json.isEmpty {
            let fromTokens = parseJSONDesignTokens(json)
            if !fromTokens.isEmpty { return fromTokens }
            let fromHex = extractTextHexSwatches(json)
            if !fromHex.isEmpty { return fromHex }
        }
        if let txt = payloadText, !txt.isEmpty {
            let fromHex = extractTextHexSwatches(txt)
            if !fromHex.isEmpty { return fromHex }
        }

        // 2. Disk file parsing (off-main-thread)
        guard let url else { return [] }
        let path = url.path
        guard !ICloudPlatformService.isDataless(path: path),
              FileManager.default.fileExists(atPath: path)
        else { return [] }

        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let sz = attrs[.size] as? NSNumber,
           sz.int64Value <= 0 || sz.int64Value > Int64(maxFileBytes)
        {
            return []
        }

        switch ext {
        case "clr":
            return parseCLR(path: path)
        case "ase":
            guard let data = try? Data(contentsOf: url) else { return [] }
            return parseASE(data)
        case "aco":
            guard let data = try? Data(contentsOf: url) else { return [] }
            return parseACO(data)
        case "swatches":
            return parseProcreateSwatches(path: path)
        case "gpl":
            guard let txt = try? String(contentsOf: url, encoding: .utf8) else { return [] }
            return parseGPL(txt)
        default:
            guard let data = try? Data(contentsOf: url) else { return [] }
            if data.count >= 4, data[0] == 0x41, data[1] == 0x53, data[2] == 0x45, data[3] == 0x46 {
                return parseASE(data)
            }
            if let txt = String(data: data, encoding: .utf8) {
                let fromTokens = parseJSONDesignTokens(txt)
                if !fromTokens.isEmpty { return fromTokens }
                return extractTextHexSwatches(txt)
            }
            return []
        }
    }

    private static func formatHex(_ r: Double, _ g: Double, _ b: Double) -> String {
        let ri = max(0, min(255, Int((r * 255.0).rounded())))
        let gi = max(0, min(255, Int((g * 255.0).rounded())))
        let bi = max(0, min(255, Int((b * 255.0).rounded())))
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }

    private static func makeSwatch(index: Int, name: String?, group: String?, r: Double, g: Double, b: Double) -> DesignAtomSwatch {
        let rc = max(0, min(1, r))
        let gc = max(0, min(1, g))
        let bc = max(0, min(1, b))
        let hex = formatHex(rc, gc, bc)
        let cleanName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanGroup = group?.trimmingCharacters(in: .whitespacesAndNewlines)
        return DesignAtomSwatch(
            id: "\(index):\(hex):\(cleanName ?? "")",
            name: (cleanName?.isEmpty == false) ? cleanName : nil,
            group: (cleanGroup?.isEmpty == false) ? cleanGroup : nil,
            hex: hex,
            rgb: DesignAtomColorMath.RGB(r: rc, g: gc, b: bc)
        )
    }

    private static func makeSwatches(fromHexes hexes: [String]) -> [DesignAtomSwatch] {
        var out: [DesignAtomSwatch] = []
        for (idx, h) in hexes.prefix(maxSwatches).enumerated() {
            guard let rgb = DesignAtomColorMath.parseHex(h) else { continue }
            out.append(makeSwatch(index: idx, name: nil, group: nil, r: rgb.r, g: rgb.g, b: rgb.b))
        }
        return out
    }

    private static func hsbToRGB(h: Double, s: Double, b: Double) -> (Double, Double, Double) {
        let hue = ((h.truncatingRemainder(dividingBy: 1.0)) + 1.0).truncatingRemainder(dividingBy: 1.0)
        let sat = max(0, min(1, s))
        let bri = max(0, min(1, b))
        if sat <= 0.0001 { return (bri, bri, bri) }
        let sector = hue * 6.0
        let i = Int(floor(sector)) % 6
        let f = sector - floor(sector)
        let p = bri * (1.0 - sat)
        let q = bri * (1.0 - sat * f)
        let t = bri * (1.0 - sat * (1.0 - f))
        switch i {
        case 0: return (bri, t, p)
        case 1: return (q, bri, p)
        case 2: return (p, bri, t)
        case 3: return (p, q, bri)
        case 4: return (t, p, bri)
        default: return (bri, p, q)
        }
    }

    private static func cmykToRGB(c: Double, m: Double, y: Double, k: Double) -> (Double, Double, Double) {
        let r = (1.0 - max(0, min(1, c))) * (1.0 - max(0, min(1, k)))
        let g = (1.0 - max(0, min(1, m))) * (1.0 - max(0, min(1, k)))
        let b = (1.0 - max(0, min(1, y))) * (1.0 - max(0, min(1, k)))
        return (r, g, b)
    }

    /// CIE Lab (D65/D50 approx, L in 0...100, a/b in -128...127) -> sRGB `[0...1]`.
    private static func labToRGB(l: Double, a: Double, b: Double) -> (Double, Double, Double) {
        let fy = (l + 16.0) / 116.0
        let fx = a / 500.0 + fy
        let fz = fy - b / 200.0
        func finv(_ t: Double) -> Double {
            let t3 = t * t * t
            return t3 > 0.008856 ? t3 : (t - 16.0 / 116.0) / 7.787
        }
        let x = 0.95047 * finv(fx)
        let y = 1.00000 * finv(fy)
        let z = 1.08883 * finv(fz)
        let lr = 3.2406 * x - 1.5372 * y - 0.4986 * z
        let lg = -0.9689 * x + 1.8758 * y + 0.0415 * z
        let lb = 0.0557 * x - 0.2040 * y + 1.0570 * z
        func gamma(_ c: Double) -> Double {
            let cl = max(0, min(1, c))
            return cl <= 0.0031308 ? 12.92 * cl : 1.055 * pow(cl, 1.0 / 2.4) - 0.055
        }
        return (gamma(lr), gamma(lg), gamma(lb))
    }

    // 1. Apple `.clr` (`NSColorList`)
    private static func parseCLR(path: String) -> [DesignAtomSwatch] {
        guard let list = NSColorList(name: "", fromFile: path) else { return [] }
        var out: [DesignAtomSwatch] = []
        for (idx, key) in list.allKeys.prefix(maxSwatches).enumerated() {
            guard let color = list.color(withKey: key)?.usingColorSpace(.sRGB) else { continue }
            out.append(makeSwatch(
                index: idx,
                name: key,
                group: nil,
                r: Double(color.redComponent),
                g: Double(color.greenComponent),
                b: Double(color.blueComponent)
            ))
        }
        return out
    }

    // 2. Adobe Swatch Exchange (`.ase`) binary big-endian parser
    private static func parseASE(_ data: Data) -> [DesignAtomSwatch] {
        var c = BinaryCursor(data)
        guard c.readASCII(4) == "ASEF", c.skip(4), let rawCount = c.readUInt32BE() else { return [] }
        let blockCount = Int(min(rawCount, 4096))
        var currentGroup: String? = nil
        var out: [DesignAtomSwatch] = []

        for _ in 0..<blockCount {
            guard out.count < maxSwatches,
                  let blockType = c.readUInt16BE(),
                  let rawLen = c.readUInt32BE(),
                  let body = c.readSlice(Int(rawLen))
            else { break }
            var bc = BinaryCursor(body)

            if blockType == 0xC001 {
                if let nameChars = bc.readUInt16BE() {
                    currentGroup = bc.readUTF16BE(codeUnits: Int(nameChars))
                }
            } else if blockType == 0xC002 {
                currentGroup = nil
            } else if blockType == 0x0001 {
                guard let nameChars = bc.readUInt16BE(),
                      let name = (nameChars == 0 ? Optional<String>.some("") : bc.readUTF16BE(codeUnits: Int(nameChars))),
                      let model = bc.readASCII(4)
                else { continue }
                let rgb: (Double, Double, Double)?
                switch model {
                case "RGB ":
                    if let r = bc.readFloat32BE(), let g = bc.readFloat32BE(), let b = bc.readFloat32BE() {
                        rgb = (Double(r), Double(g), Double(b))
                    } else { rgb = nil }
                case "CMYK":
                    if let cv = bc.readFloat32BE(), let mv = bc.readFloat32BE(), let yv = bc.readFloat32BE(), let kv = bc.readFloat32BE() {
                        rgb = cmykToRGB(c: Double(cv), m: Double(mv), y: Double(yv), k: Double(kv))
                    } else { rgb = nil }
                case "LAB ":
                    if let l = bc.readFloat32BE(), let a = bc.readFloat32BE(), let b = bc.readFloat32BE() {
                        let rawL = Double(l)
                        rgb = labToRGB(l: rawL <= 1.05 ? rawL * 100.0 : rawL, a: Double(a), b: Double(b))
                    } else { rgb = nil }
                case "GRAY":
                    if let g = bc.readFloat32BE() { rgb = (Double(g), Double(g), Double(g)) } else { rgb = nil }
                default:
                    rgb = nil
                }
                if let rgb {
                    out.append(makeSwatch(index: out.count, name: name.isEmpty ? nil : name, group: currentGroup, r: rgb.0, g: rgb.1, b: rgb.2))
                }
            }
        }
        return out
    }

    // 3. Adobe Photoshop Color Swatch (`.aco`) binary big-endian v1 & v2 parser
    private static func parseACO(_ data: Data) -> [DesignAtomSwatch] {
        func convertColor(space: UInt16, w: UInt16, x: UInt16, y: UInt16, z: UInt16) -> (Double, Double, Double)? {
            switch space {
            case 0: return (Double(w) / 65535.0, Double(x) / 65535.0, Double(y) / 65535.0)
            case 1: return hsbToRGB(h: Double(w) / 65535.0, s: Double(x) / 65535.0, b: Double(y) / 65535.0)
            case 2:
                return cmykToRGB(
                    c: 1.0 - Double(w) / 65535.0, m: 1.0 - Double(x) / 65535.0,
                    y: 1.0 - Double(y) / 65535.0, k: 1.0 - Double(z) / 65535.0
                )
            case 7:
                return labToRGB(l: Double(w) / 100.0, a: Double(Int16(bitPattern: x)) / 100.0, b: Double(Int16(bitPattern: y)) / 100.0)
            case 8:
                let lum = 1.0 - max(0, min(1, Double(w) / 10000.0))
                return (lum, lum, lum)
            default: return nil
            }
        }

        func readSection(_ c: inout BinaryCursor) -> (swatches: [DesignAtomSwatch], version: UInt16)? {
            guard let version = c.readUInt16BE(), version == 1 || version == 2,
                  let count = c.readUInt16BE()
            else { return nil }
            var out: [DesignAtomSwatch] = []
            for i in 0..<min(Int(count), 4096) {
                guard let space = c.readUInt16BE(),
                      let w = c.readUInt16BE(), let x = c.readUInt16BE(),
                      let y = c.readUInt16BE(), let z = c.readUInt16BE()
                else { break }
                var name: String? = nil
                if version == 2 {
                    guard let nameLenChars = c.readUInt32BE(),
                          let decoded = c.readUTF16BE(codeUnits: Int(nameLenChars))
                    else { break }
                    name = decoded.isEmpty ? nil : decoded
                }
                if i < maxSwatches, let rgb = convertColor(space: space, w: w, x: x, y: y, z: z) {
                    out.append(makeSwatch(index: out.count, name: name, group: nil, r: rgb.0, g: rgb.1, b: rgb.2))
                }
            }
            return (out, version)
        }

        var cursor = BinaryCursor(data)
        guard let first = readSection(&cursor) else { return [] }
        // ACO files typically store v1 followed immediately by v2 (which includes swatch names).
        if first.version == 1, let second = readSection(&cursor), second.version == 2, !second.swatches.isEmpty {
            return second.swatches
        }
        return first.swatches
    }

    // 4. Procreate `.swatches` (ZIP containing `Swatches.json` with HSB colors)
    private static func parseProcreateSwatches(path: String) -> [DesignAtomSwatch] {
        let entries = ZipEmbeddedDecoder.listEntries(atPath: path, maxEntries: 64)
        guard let target = entries.first(where: { !$0.isDirectory && $0.name.lowercased().hasSuffix("swatches.json") })
            ?? entries.first(where: { !$0.isDirectory && $0.name.lowercased().hasSuffix(".json") }),
              let data = ZipEmbeddedDecoder.extractEntryData(atPath: path, entryName: target.name, maxBytes: 4 * 1024 * 1024),
              let raw = try? JSONSerialization.jsonObject(with: data)
        else { return [] }

        let palettes: [[String: Any]]
        if let arr = raw as? [[String: Any]] {
            palettes = arr
        } else if let obj = raw as? [String: Any] {
            palettes = [obj]
        } else {
            return []
        }

        var out: [DesignAtomSwatch] = []
        for pal in palettes {
            let groupName = pal["name"] as? String
            guard let swatchesArr = pal["swatches"] as? [Any] else { continue }
            for rawItem in swatchesArr {
                guard out.count < maxSwatches else { break }
                guard let sw = rawItem as? [String: Any] else { continue }
                if let h = (sw["hue"] as? NSNumber)?.doubleValue,
                   let s = (sw["saturation"] as? NSNumber)?.doubleValue,
                   let b = (sw["brightness"] as? NSNumber)?.doubleValue
                {
                    let rgb = hsbToRGB(h: h, s: s, b: b)
                    out.append(makeSwatch(index: out.count, name: sw["name"] as? String, group: groupName, r: rgb.0, g: rgb.1, b: rgb.2))
                } else if let components = sw["components"] as? [NSNumber], components.count >= 3 {
                    let space = (sw["colorSpace"] as? NSNumber)?.intValue ?? 0
                    if space == 0 {
                        let rgb = hsbToRGB(h: components[0].doubleValue, s: components[1].doubleValue, b: components[2].doubleValue)
                        out.append(makeSwatch(index: out.count, name: sw["name"] as? String, group: groupName, r: rgb.0, g: rgb.1, b: rgb.2))
                    } else {
                        out.append(makeSwatch(index: out.count, name: sw["name"] as? String, group: groupName, r: components[0].doubleValue, g: components[1].doubleValue, b: components[2].doubleValue))
                    }
                }
            }
        }
        return out
    }

    // 5. GIMP Palette (`.gpl`)
    private static func parseGPL(_ text: String) -> [DesignAtomSwatch] {
        var out: [DesignAtomSwatch] = []
        for line in text.split(whereSeparator: \.isNewline) {
            guard out.count < maxSwatches else { break }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("GIMP") || trimmed.hasPrefix("Name:") || trimmed.hasPrefix("Columns:") {
                continue
            }
            let parts = trimmed.split(maxSplits: 3, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 3,
                  let r = Double(parts[0]), let g = Double(parts[1]), let b = Double(parts[2]),
                  r >= 0, r <= 255, g >= 0, g <= 255, b >= 0, b <= 255
            else { continue }
            let name = parts.count >= 4 ? String(parts[3]) : nil
            out.append(makeSwatch(index: out.count, name: name, group: nil, r: r / 255.0, g: g / 255.0, b: b / 255.0))
        }
        return out
    }

    // 6. W3C Design Tokens JSON (`#HEX`, `rgb()`, `hsl()`, `oklch()`)
    private static func parseJSONDesignTokens(_ jsonText: String) -> [DesignAtomSwatch] {
        guard let data = jsonText.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data)
        else { return [] }
        var out: [DesignAtomSwatch] = []
        func walk(_ node: Any, path: [String]) {
            guard out.count < maxSwatches else { return }
            if let dict = node as? [String: Any] {
                if let val = (dict["$value"] as? String) ?? (dict["value"] as? String),
                   let rgb = DesignAtomColorMath.parseCSSColor(val)
                {
                    let tokenName = path.joined(separator: "-")
                    out.append(makeSwatch(index: out.count, name: tokenName.isEmpty ? nil : tokenName, group: path.first, r: rgb.r, g: rgb.g, b: rgb.b))
                    return
                }
                for key in dict.keys.sorted() where !key.hasPrefix("$") {
                    walk(dict[key] as Any, path: path + [key])
                }
            } else if let arr = node as? [Any] {
                for (i, elem) in arr.enumerated() {
                    if let s = elem as? String, let rgb = DesignAtomColorMath.parseCSSColor(s) {
                        out.append(makeSwatch(index: out.count, name: nil, group: path.first, r: rgb.r, g: rgb.g, b: rgb.b))
                    } else {
                        walk(elem, path: path + ["\(i)"])
                    }
                }
            } else if let s = node as? String, let rgb = DesignAtomColorMath.parseCSSColor(s) {
                let tokenName = path.joined(separator: "-")
                out.append(makeSwatch(index: out.count, name: tokenName.isEmpty ? nil : tokenName, group: path.first, r: rgb.r, g: rgb.g, b: rgb.b))
            }
        }
        walk(root, path: [])
        return out
    }

    private static let textColorRegex = try? NSRegularExpression(
        pattern: #"(?i)(#[0-9a-f]{6}(?:[0-9a-f]{2})?\b|(?:rgba?|hsla?|oklch)\([^)]+\))"#
    )

    // 7. Generic `#RRGGBB` / `rgb()` / `hsl()` / `oklch()` text & CSS fallback (zero fake colors if none found)
    private static func extractTextHexSwatches(_ text: String) -> [DesignAtomSwatch] {
        guard let re = textColorRegex else { return [] }
        let ns = text as NSString
        var seen: Set<String> = []
        var out: [DesignAtomSwatch] = []
        for m in re.matches(in: text, range: NSRange(location: 0, length: min(ns.length, 512 * 1024))) {
            guard out.count < maxSwatches else { break }
            let raw = ns.substring(with: m.range)
            guard let rgb = DesignAtomColorMath.parseCSSColor(raw) else { continue }
            let hex = DesignAtomColorMath.formatHex(rgb)
            guard seen.insert(hex).inserted else { continue }
            out.append(makeSwatch(index: out.count, name: nil, group: nil, r: rgb.r, g: rgb.g, b: rgb.b))
        }
        return out
    }

    // 8. Non-color Design Tokens (spacing, font-size, radius, shadow, dimension)
    static func parseScaleTokens(
        url: URL?,
        payloadJson: String?,
        payloadText: String?
    ) -> [DesignAtomScaleToken] {
        let sourceText: String? = {
            if let payloadJson, !payloadJson.isEmpty { return payloadJson }
            if let payloadText, !payloadText.isEmpty { return payloadText }
            guard let url, !ICloudPlatformService.isDataless(path: url.path) else { return nil }
            let ext = url.pathExtension.lowercased()
            guard ["json", "tokens", "css", "scss", "less", "txt"].contains(ext) else { return nil }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let sz = attrs[.size] as? NSNumber,
               sz.int64Value <= 0 || sz.int64Value > 4 * 1024 * 1024
            {
                return nil
            }
            return try? String(contentsOf: url, encoding: .utf8)
        }()
        guard let text = sourceText, !text.isEmpty else { return [] }

        var out: [DesignAtomScaleToken] = []
        let limit = 64

        func classify(name: String, explicitType: String?, value: String) -> DesignAtomScaleToken.Category? {
            let n = (name + " " + (explicitType ?? "")).lowercased()
            let v = value.lowercased()
            if n.contains("radius") || n.contains("corner") || n.contains("round") {
                return .radius
            }
            if n.contains("font") || n.contains("text") || n.contains("type") || n.contains("size") && (n.contains("heading") || n.contains("body") || n.contains("title")) {
                if v.contains("px") || v.contains("rem") || v.contains("em") || v.contains("pt") {
                    return .fontSize
                }
            }
            if n.contains("space") || n.contains("spacing") || n.contains("gap") || n.contains("pad") || n.contains("margin") || n.contains("dimension") {
                return .spacing
            }
            if n.contains("shadow") || n.contains("elevation") {
                return .shadow
            }
            if v.hasSuffix("px") || v.hasSuffix("rem") || v.hasSuffix("em") || v.hasSuffix("pt") {
                return .spacing
            }
            return nil
        }

        func parseNumericPx(_ raw: String) -> Double? {
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if s.hasSuffix("px"), let v = Double(s.dropLast(2)) { return v }
            if s.hasSuffix("rem"), let v = Double(s.dropLast(3)) { return v * 16.0 }
            if s.hasSuffix("em"), let v = Double(s.dropLast(2)) { return v * 16.0 }
            if s.hasSuffix("pt"), let v = Double(s.dropLast(2)) { return v }
            return Double(s)
        }

        if let data = text.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data)
        {
            func walk(_ node: Any, path: [String]) {
                guard out.count < limit else { return }
                if let dict = node as? [String: Any] {
                    let rawVal: String? = {
                        if let s = (dict["$value"] as? String) ?? (dict["value"] as? String) { return s }
                        if let n = (dict["$value"] as? NSNumber) ?? (dict["value"] as? NSNumber) { return "\(n.doubleValue)px" }
                        return nil
                    }()
                    if let val = rawVal, DesignAtomColorMath.parseCSSColor(val) == nil {
                        let explicitType = (dict["$type"] as? String) ?? (dict["type"] as? String)
                        let fullName = path.joined(separator: ".")
                        if !fullName.isEmpty, let cat = classify(name: fullName, explicitType: explicitType, value: val) {
                            out.append(DesignAtomScaleToken(
                                id: "\(out.count):\(fullName)",
                                name: fullName,
                                value: val,
                                category: cat,
                                numericPx: parseNumericPx(val)
                            ))
                            return
                        }
                    }
                    for key in dict.keys.sorted() where !key.hasPrefix("$") {
                        walk(dict[key] as Any, path: path + [key])
                    }
                } else if let s = node as? String, !path.isEmpty, DesignAtomColorMath.parseCSSColor(s) == nil {
                    let fullName = path.joined(separator: ".")
                    if let cat = classify(name: fullName, explicitType: nil, value: s) {
                        out.append(DesignAtomScaleToken(
                            id: "\(out.count):\(fullName)",
                            name: fullName,
                            value: s,
                            category: cat,
                            numericPx: parseNumericPx(s)
                        ))
                    }
                }
            }
            walk(root, path: [])
        } else if let re = try? NSRegularExpression(pattern: #"(--[A-Za-z0-9_-]+)\s*:\s*([^;}\n]+)"#) {
            let bounded = String(text.prefix(256 * 1024))
            let ns = bounded as NSString
            for m in re.matches(in: bounded, range: NSRange(location: 0, length: ns.length)) where m.numberOfRanges >= 3 {
                guard out.count < limit else { break }
                let name = ns.substring(with: m.range(at: 1))
                let val = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard DesignAtomColorMath.parseCSSColor(val) == nil,
                      let cat = classify(name: name, explicitType: nil, value: val)
                else { continue }
                out.append(DesignAtomScaleToken(
                    id: "\(out.count):\(name)",
                    name: name,
                    value: val,
                    category: cat,
                    numericPx: parseNumericPx(val)
                ))
            }
        }
        return out
    }
}

struct DesignAtomScaleToken: Identifiable, Equatable, Sendable {
    enum Category: String, Sendable {
        case spacing = "Spacing"
        case fontSize = "Type"
        case radius = "Radius"
        case shadow = "Shadow"
    }
    let id: String
    let name: String
    let value: String
    let category: Category
    let numericPx: Double?
}

// MARK: - Gradient Spec Parser (Real Angle & Stop Positions for `.gradient` Virtual Assets)

struct DesignGradientStop: Equatable, Sendable {
    let rgb: DesignAtomColorMath.RGB
    let hex: String
    let location: Double // 0...1
}

struct DesignGradientSpec: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case linear(angleDeg: Double)
        case radial
    }
    let kind: Kind
    let stops: [DesignGradientStop]

    var cssString: String {
        let stopParts = stops.map { s in
            "\(s.hex) \(Int((s.location * 100.0).rounded()))%"
        }.joined(separator: ", ")
        switch kind {
        case .linear(let deg):
            return "linear-gradient(\(Int(deg.rounded()))deg, \(stopParts))"
        case .radial:
            return "radial-gradient(circle, \(stopParts))"
        }
    }

    var swiftUIStartEnd: (start: UnitPoint, end: UnitPoint) {
        guard case .linear(let deg) = kind else { return (.center, .bottomTrailing) }
        // CSS 0deg = bottom->top, 90deg = left->right, 135deg = topLeft->bottomRight
        let rad = (deg - 90.0) * .pi / 180.0
        let dx = cos(rad) * 0.5
        let dy = sin(rad) * 0.5
        return (
            UnitPoint(x: 0.5 - dx, y: 0.5 - dy),
            UnitPoint(x: 0.5 + dx, y: 0.5 + dy)
        )
    }
}

enum DesignGradientParser {
    static func parse(
        payloadJson: String?,
        payloadText: String?,
        swatches: [DesignAtomSwatch]
    ) -> DesignGradientSpec? {
        // 1. Structured JSON gradient specification
        if let json = payloadJson,
           let data = json.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            let typeStr = ((dict["type"] as? String) ?? (dict["kind"] as? String) ?? "linear").lowercased()
            let angle = (dict["angle"] as? NSNumber)?.doubleValue
                ?? (dict["angleDeg"] as? NSNumber)?.doubleValue
                ?? (dict["degrees"] as? NSNumber)?.doubleValue
                ?? 135.0
            let isRadial = typeStr.contains("radial")

            var parsedStops: [DesignGradientStop] = []
            if let rawStops = dict["stops"] as? [[String: Any]] {
                for (i, st) in rawStops.enumerated() {
                    let colorRaw = (st["color"] as? String) ?? (st["hex"] as? String) ?? ""
                    guard let rgb = DesignAtomColorMath.parseCSSColor(colorRaw) else { continue }
                    let rawLoc = (st["location"] as? NSNumber)?.doubleValue
                        ?? (st["position"] as? NSNumber)?.doubleValue
                        ?? (st["offset"] as? NSNumber)?.doubleValue
                    let loc: Double
                    if let rawLoc {
                        loc = rawLoc > 1.0 ? max(0, min(1, rawLoc / 100.0)) : max(0, min(1, rawLoc))
                    } else {
                        loc = rawStops.count > 1 ? Double(i) / Double(rawStops.count - 1) : 0
                    }
                    parsedStops.append(DesignGradientStop(rgb: rgb, hex: DesignAtomColorMath.formatHex(rgb), location: loc))
                }
            } else if let rawColors = (dict["colors"] as? [String]) ?? (dict["swatches"] as? [String]) {
                let valid = rawColors.compactMap { DesignAtomColorMath.parseCSSColor($0) }
                for (i, rgb) in valid.enumerated() {
                    let loc = valid.count > 1 ? Double(i) / Double(valid.count - 1) : 0
                    parsedStops.append(DesignGradientStop(rgb: rgb, hex: DesignAtomColorMath.formatHex(rgb), location: loc))
                }
            }
            if parsedStops.count >= 2 {
                return DesignGradientSpec(
                    kind: isRadial ? .radial : .linear(angleDeg: angle),
                    stops: parsedStops.sorted { $0.location < $1.location }
                )
            }
            if let css = (dict["css"] as? String) ?? (dict["gradient"] as? String),
               let fromCSS = parseCSSGradient(css)
            {
                return fromCSS
            }
        }

        // 2. CSS linear-gradient(...) / radial-gradient(...) inside bodyText
        if let txt = payloadText, let fromCSS = parseCSSGradient(txt) {
            return fromCSS
        }

        // 3. Fallback from extracted swatches
        if swatches.count >= 2 {
            let limited = Array(swatches.prefix(12))
            let stops = limited.enumerated().map { idx, sw in
                DesignGradientStop(rgb: sw.rgb, hex: sw.hex, location: Double(idx) / Double(limited.count - 1))
            }
            return DesignGradientSpec(kind: .linear(angleDeg: 135), stops: stops)
        }
        return nil
    }

    private static func parseCSSGradient(_ raw: String) -> DesignGradientSpec? {
        let lower = raw.lowercased()
        let isRadial = lower.contains("radial-gradient(")
        let keyword = isRadial ? "radial-gradient(" : "linear-gradient("
        guard let startRange = lower.range(of: keyword) else { return nil }
        // Balance parentheses to extract argument list
        var depth = 1
        var idx = startRange.upperBound
        while idx < raw.endIndex && depth > 0 {
            let ch = raw[idx]
            if ch == "(" { depth += 1 }
            else if ch == ")" { depth -= 1 }
            if depth > 0 { idx = raw.index(after: idx) }
        }
        let inner = String(raw[startRange.upperBound..<idx])
        // Split top-level commas (ignore commas inside rgb()/hsl())
        var parts: [String] = []
        var cur = ""
        var pDepth = 0
        for ch in inner {
            if ch == "(" { pDepth += 1; cur.append(ch) }
            else if ch == ")" { pDepth = max(0, pDepth - 1); cur.append(ch) }
            else if ch == "," && pDepth == 0 {
                parts.append(cur.trimmingCharacters(in: .whitespacesAndNewlines))
                cur = ""
            } else {
                cur.append(ch)
            }
        }
        if !cur.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(cur.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard parts.count >= 2 else { return nil }

        var angleDeg = 180.0
        var stopStartIdx = 0
        if !isRadial {
            let first = parts[0].lowercased()
            if first.hasSuffix("deg"), let v = Double(first.dropLast(3).trimmingCharacters(in: .whitespaces)) {
                angleDeg = v
                stopStartIdx = 1
            } else if first.hasPrefix("to ") {
                switch first {
                case "to right": angleDeg = 90
                case "to left": angleDeg = 270
                case "to top": angleDeg = 0
                case "to bottom": angleDeg = 180
                case "to bottom right", "to right bottom": angleDeg = 135
                case "to top right", "to right top": angleDeg = 45
                case "to bottom left", "to left bottom": angleDeg = 225
                case "to top left", "to left top": angleDeg = 315
                default: angleDeg = 135
                }
                stopStartIdx = 1
            }
        } else if DesignAtomColorMath.parseCSSColor(parts[0].split(separator: " ").first.map(String.init) ?? "") == nil {
            // Skip radial shape/position spec like `circle at center`
            stopStartIdx = 1
        }

        let stopStrings = Array(parts[stopStartIdx...])
        var rawPairs: [(rgb: DesignAtomColorMath.RGB, loc: Double?)] = []
        for s in stopStrings {
            // Split off trailing percentage if present
            var colorPart = s
            var loc: Double? = nil
            if let lastSpace = s.lastIndex(of: " "), !s[lastSpace...].contains(")") {
                let tail = s[s.index(after: lastSpace)...].trimmingCharacters(in: .whitespaces)
                if tail.hasSuffix("%"), let pct = Double(tail.dropLast()) {
                    loc = max(0, min(1, pct / 100.0))
                    colorPart = String(s[..<lastSpace]).trimmingCharacters(in: .whitespaces)
                }
            }
            if let rgb = DesignAtomColorMath.parseCSSColor(colorPart) {
                rawPairs.append((rgb, loc))
            }
        }
        guard rawPairs.count >= 2 else { return nil }
        let stops: [DesignGradientStop] = rawPairs.enumerated().map { idx, pair in
            let loc = pair.loc ?? (Double(idx) / Double(rawPairs.count - 1))
            return DesignGradientStop(rgb: pair.rgb, hex: DesignAtomColorMath.formatHex(pair.rgb), location: loc)
        }.sorted { $0.location < $1.location }

        return DesignGradientSpec(kind: isRadial ? .radial : .linear(angleDeg: angleDeg), stops: stops)
    }
}

// MARK: - Pure-Swift Brush Pack Parsers (.abr / .brush / .brushset / .sut)

struct ParsedBrushStamp: Sendable {
    let name: String
    let subtitle: String?
    let cgImage: CGImage?
}

struct ParsedBrushPack: Sendable {
    let packTitle: String?
    let formatDetail: String
    let totalBrushCount: Int
    let stamps: [ParsedBrushStamp]
}

enum DesignBrushParser {
    private static let maxABRBytes = 48 * 1024 * 1024
    private static let maxStamps = 36

    static func parse(url: URL?, ext: String, members: [AssetMemberRecord]) -> ParsedBrushPack {
        // 1. Compound members (if bundled)
        if !members.isEmpty {
            var stamps: [ParsedBrushStamp] = []
            for m in members.prefix(maxStamps) {
                if let p = m.resolvedPath, !p.isEmpty, !ICloudPlatformService.isDataless(path: p) {
                    let cg = MediaImageDecoder.loadCGImage(atPath: p, maxPixelSize: 256)
                    stamps.append(ParsedBrushStamp(name: m.displayFileName, subtitle: nil, cgImage: cg))
                }
            }
            if !stamps.isEmpty {
                return ParsedBrushPack(packTitle: nil, formatDetail: ext.uppercased(), totalBrushCount: members.count, stamps: stamps)
            }
        }

        guard let url else {
            return ParsedBrushPack(packTitle: nil, formatDetail: ext.uppercased(), totalBrushCount: 0, stamps: [])
        }
        let path = url.path
        guard !ICloudPlatformService.isDataless(path: path),
              FileManager.default.fileExists(atPath: path)
        else {
            return ParsedBrushPack(packTitle: nil, formatDetail: ext.uppercased(), totalBrushCount: 0, stamps: [])
        }

        switch ext {
        case "brushset", "brush":
            return parseProcreateBrush(path: path, ext: ext)
        case "abr":
            return parsePhotoshopABR(url: url)
        case "sut":
            return parseClipStudioSUT(path: path)
        default:
            return ParsedBrushPack(packTitle: nil, formatDetail: ext.uppercased(), totalBrushCount: 0, stamps: [])
        }
    }

    // 1. Procreate `.brushset` & `.brush` ZIP archives
    private static func parseProcreateBrush(path: String, ext: String) -> ParsedBrushPack {
        let entries = ZipEmbeddedDecoder.listEntries(atPath: path, maxEntries: 2048)
        guard !entries.isEmpty else {
            return ParsedBrushPack(packTitle: nil, formatDetail: "Procreate \(ext.uppercased())", totalBrushCount: 0, stamps: [])
        }

        var packName: String? = nil
        var orderedFolderIds: [String] = []
        if let plistEntry = entries.first(where: { !$0.isDirectory && $0.name.lowercased() == "brushset.plist" }),
           let pData = ZipEmbeddedDecoder.extractEntryData(atPath: path, entryName: plistEntry.name, maxBytes: 2 * 1024 * 1024),
           let plist = try? PropertyListSerialization.propertyList(from: pData, format: nil) as? [String: Any]
        {
            packName = plist["name"] as? String
            if let brushes = plist["brushes"] as? [String] {
                orderedFolderIds = brushes
            }
        }

        // Single `.brush` archive: QuickLook/Thumbnail.png, Shape.png, Grain.png, Brush.archive at root.
        if ext == "brush" && orderedFolderIds.isEmpty {
            let brushName = extractProcreateBrushArchiveName(path: path, archiveEntry: "Brush.archive", entries: entries)
                ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            var stamps: [ParsedBrushStamp] = []
            for (candidate, label) in [
                ("QuickLook/Thumbnail.png", "Stroke Preview"),
                ("Shape.png", "Shape Source"),
                ("Grain.png", "Grain Source"),
            ] {
                if let e = entries.first(where: { !$0.isDirectory && $0.name.caseInsensitiveCompare(candidate) == .orderedSame }),
                   let imgData = ZipEmbeddedDecoder.extractEntryData(atPath: path, entryName: e.name, maxBytes: 6 * 1024 * 1024),
                   let cg = decodeCGImage(from: imgData, maxPixelSize: 256)
                {
                    stamps.append(ParsedBrushStamp(name: label == "Stroke Preview" ? brushName : label, subtitle: label, cgImage: cg))
                }
            }
            return ParsedBrushPack(
                packTitle: brushName,
                formatDetail: "Procreate Brush",
                totalBrushCount: 1,
                stamps: stamps
            )
        }

        // `.brushset`: group by top-level folder UUID
        if orderedFolderIds.isEmpty {
            var seen: Set<String> = []
            for e in entries {
                if let slash = e.name.firstIndex(of: "/") {
                    let top = String(e.name[..<slash])
                    if !top.isEmpty && !top.hasPrefix("__MACOSX") && seen.insert(top).inserted {
                        orderedFolderIds.append(top)
                    }
                }
            }
        }

        let entriesByLower: [String: ZipEmbeddedDecoder.ZipEntryInfo] = Dictionary(
            entries.filter { !$0.isDirectory }.map { ($0.name.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var stamps: [ParsedBrushStamp] = []
        for (idx, folderId) in orderedFolderIds.prefix(maxStamps).enumerated() {
            let prefix = folderId.lowercased()
            let archiveEntry = entriesByLower["\(prefix)/brush.archive"]
            let title = archiveEntry.flatMap { extractProcreateBrushArchiveName(path: path, archiveEntry: $0.name, entries: entries) }
                ?? "Brush \(idx + 1)"

            let previewEntry = entriesByLower["\(prefix)/quicklook/thumbnail.png"]
                ?? entriesByLower["\(prefix)/shape.png"]
                ?? entriesByLower["\(prefix)/grain.png"]
            var cg: CGImage? = nil
            if let pe = previewEntry,
               let imgData = ZipEmbeddedDecoder.extractEntryData(atPath: path, entryName: pe.name, maxBytes: 4 * 1024 * 1024)
            {
                cg = decodeCGImage(from: imgData, maxPixelSize: 256)
            }
            stamps.append(ParsedBrushStamp(name: title, subtitle: nil, cgImage: cg))
        }

        return ParsedBrushPack(
            packTitle: packName,
            formatDetail: "Procreate Brushset",
            totalBrushCount: max(orderedFolderIds.count, stamps.count),
            stamps: stamps
        )
    }

    private static func extractProcreateBrushArchiveName(
        path: String,
        archiveEntry: String,
        entries: [ZipEmbeddedDecoder.ZipEntryInfo]
    ) -> String? {
        guard let target = entries.first(where: { !$0.isDirectory && $0.name.caseInsensitiveCompare(archiveEntry) == .orderedSame }),
              let data = ZipEmbeddedDecoder.extractEntryData(atPath: path, entryName: target.name, maxBytes: 1 * 1024 * 1024),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let objects = plist["$objects"] as? [Any]
        else { return nil }
        // In NSKeyedArchiver `Brush.archive`, root SilicaBrush dict stores `"name"` as a CFKeyedArchiverUID pointing into `$objects`.
        for obj in objects {
            if let dict = obj as? [String: Any], let nameVal = dict["name"] {
                if let str = nameVal as? String, !str.isEmpty, str != "$null" {
                    return str
                }
                // CFKeyedArchiverUID description contains `{value = N}`
                let desc = String(describing: nameVal)
                if let eqRange = desc.range(of: "value = "),
                   let endIdx = desc[eqRange.upperBound...].firstIndex(where: { !$0.isNumber }),
                   let idx = Int(desc[eqRange.upperBound..<endIdx]),
                   idx > 0, idx < objects.count,
                   let resolved = objects[idx] as? String, !resolved.isEmpty, resolved != "$null"
                {
                    return resolved
                }
            }
        }
        return nil
    }

    // 2. Photoshop `.abr` (v1/v2 & v6/v10 8BIM `samp` + `desc` binary parser)
    private static func parsePhotoshopABR(url: URL) -> ParsedBrushPack {
        guard !ICloudPlatformService.isDataless(path: url.path) else {
            return ParsedBrushPack(packTitle: nil, formatDetail: "Photoshop ABR", totalBrushCount: 0, stamps: [])
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let sz = attrs[.size] as? NSNumber,
           sz.int64Value <= 0 || sz.int64Value > Int64(maxABRBytes)
        {
            return ParsedBrushPack(packTitle: nil, formatDetail: "Photoshop ABR", totalBrushCount: 0, stamps: [])
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count >= 12 else {
            return ParsedBrushPack(packTitle: nil, formatDetail: "Photoshop ABR", totalBrushCount: 0, stamps: [])
        }
        let bytes = [UInt8](data)
        let n = bytes.count

        func u16(_ o: Int) -> UInt16 { (UInt16(bytes[o]) << 8) | UInt16(bytes[o + 1]) }
        func u32(_ o: Int) -> UInt32 {
            (UInt32(bytes[o]) << 24) | (UInt32(bytes[o + 1]) << 16) | (UInt32(bytes[o + 2]) << 8) | UInt32(bytes[o + 3])
        }
        func i32(_ o: Int) -> Int { Int(Int32(bitPattern: u32(o))) }

        let version = u16(0)
        let subOrCount = u16(2)

        // Modern ABR v6 / v10 (`8BIM` sections: `samp`, `patt`, `desc`)
        if version == 6 || version == 10 {
            let subVersion = subOrCount
            var off = 4
            var sampRange: Range<Int>? = nil
            var descRange: Range<Int>? = nil
            while off + 12 <= n {
                guard bytes[off] == 0x38, bytes[off + 1] == 0x42, bytes[off + 2] == 0x49, bytes[off + 3] == 0x4D else {
                    break
                }
                let tag = String(bytes: bytes[(off + 4)..<(off + 8)], encoding: .ascii) ?? ""
                let secLen = Int(u32(off + 8))
                let secStart = off + 12
                guard secLen >= 0, secStart + secLen <= n else { break }
                if tag == "samp" { sampRange = secStart..<(secStart + secLen) }
                if tag == "desc" { descRange = secStart..<(secStart + secLen) }
                let padded = (secLen % 4 == 0) ? secLen : (secLen + (4 - (secLen % 4)))
                off = secStart + padded
            }

            let brushNames: [String] = descRange.map { extractABRDescNames(bytes: bytes, range: $0) } ?? []
            var totalCount = 0
            var stamps: [ParsedBrushStamp] = []

            if let sr = sampRange {
                var p = sr.lowerBound
                while p + 4 <= sr.upperBound && totalCount < 1024 {
                    let brushLen = Int(u32(p))
                    p += 4
                    guard brushLen > 0, p + brushLen <= sr.upperBound else { break }
                    let brushEnd = p + brushLen
                    let brushIdx = totalCount
                    totalCount += 1

                    if stamps.count < maxStamps {
                        let name = brushIdx < brushNames.count ? brushNames[brushIdx] : "Brush \(brushIdx + 1)"
                        let cg = decodeABRv6Sample(bytes: bytes, start: p, end: brushEnd, subVersion: subVersion)
                        let dimText = cg.map { "\($0.width)×\($0.height)" }
                        stamps.append(ParsedBrushStamp(name: name, subtitle: dimText, cgImage: cg))
                    }
                    let padded = (brushLen % 4 == 0) ? brushLen : (brushLen + (4 - (brushLen % 4)))
                    p += padded
                }
            }

            // If no sampled tips (e.g. purely computed/round brushes defined only in `desc`), list their names!
            if totalCount == 0 && !brushNames.isEmpty {
                totalCount = brushNames.count
                for name in brushNames.prefix(maxStamps) {
                    stamps.append(ParsedBrushStamp(name: name, subtitle: "Computed", cgImage: nil))
                }
            }

            return ParsedBrushPack(
                packTitle: nil,
                formatDetail: "Photoshop ABR v\(version).\(subVersion)",
                totalBrushCount: totalCount,
                stamps: stamps
            )
        }

        // Legacy ABR v1 / v2 (`count = subOrCount`)
        if version == 1 || version == 2 {
            let count = Int(subOrCount)
            var p = 4
            var stamps: [ParsedBrushStamp] = []
            for idx in 0..<min(count, 256) {
                guard p + 6 <= n else { break }
                let brushType = u16(p)
                let brushSize = Int(u32(p + 2))
                let body = p + 6
                guard brushSize >= 0, body + brushSize <= n else { break }
                if stamps.count < maxStamps {
                    if brushType == 2 { // Sampled brush
                        var q = body + 4 + 2 // misc(4) + spacing(2)
                        var name = "Brush \(idx + 1)"
                        if version == 2, q + 4 <= body + brushSize {
                            let nameChars = Int(u32(q))
                            q += 4
                            let nb = nameChars * 2
                            if nameChars > 0, q + nb <= body + brushSize {
                                var trim = nb
                                if trim >= 2 && bytes[q + trim - 2] == 0 && bytes[q + trim - 1] == 0 { trim -= 2 }
                                if trim > 0, let s = String(bytes: bytes[q..<(q + trim)], encoding: .utf16BigEndian) {
                                    name = s
                                }
                                q += nb
                            }
                        }
                        q += 1 // antialiasing
                        q += 8 // short bounds (top, left, bottom, right)
                        if q + 20 <= body + brushSize {
                            let top = i32(q), left = i32(q + 4), bottom = i32(q + 8), right = i32(q + 12)
                            let depth = Int(u16(q + 16))
                            let compression = bytes[q + 18]
                            let cg = decodeABRBitmap(
                                bytes: bytes,
                                dataStart: q + 19,
                                dataEnd: body + brushSize,
                                width: right - left,
                                height: bottom - top,
                                depth: depth,
                                compression: compression
                            )
                            stamps.append(ParsedBrushStamp(name: name, subtitle: cg.map { "\($0.width)×\($0.height)" }, cgImage: cg))
                        }
                    } else {
                        stamps.append(ParsedBrushStamp(name: "Computed Brush \(idx + 1)", subtitle: "Round", cgImage: nil))
                    }
                }
                p = body + brushSize
            }
            return ParsedBrushPack(packTitle: nil, formatDetail: "Photoshop ABR v\(version)", totalBrushCount: count, stamps: stamps)
        }

        return ParsedBrushPack(packTitle: nil, formatDetail: "Photoshop ABR", totalBrushCount: 0, stamps: [])
    }

    private static func extractABRDescNames(bytes: [UInt8], range: Range<Int>) -> [String] {
        // Scan Photoshop ActionDescriptor for `Nm  ` + `TEXT` UTF-16BE brush names.
        var names: [String] = []
        let end = range.upperBound
        var i = range.lowerBound
        while i + 12 < end && names.count < 256 {
            if bytes[i] == 0x4E, bytes[i + 1] == 0x6D, bytes[i + 2] == 0x20, bytes[i + 3] == 0x20, // "Nm  "
               bytes[i + 4] == 0x54, bytes[i + 5] == 0x45, bytes[i + 6] == 0x58, bytes[i + 7] == 0x54 // "TEXT"
            {
                let chars = Int((UInt32(bytes[i + 8]) << 24) | (UInt32(bytes[i + 9]) << 16) | (UInt32(bytes[i + 10]) << 8) | UInt32(bytes[i + 11]))
                let strStart = i + 12
                let byteLen = chars * 2
                if chars > 0, chars <= 256, strStart + byteLen <= end {
                    var trim = byteLen
                    if trim >= 2 && bytes[strStart + trim - 2] == 0 && bytes[strStart + trim - 1] == 0 { trim -= 2 }
                    if trim > 0, let s = String(bytes: bytes[strStart..<(strStart + trim)], encoding: .utf16BigEndian) {
                        let cleaned = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty { names.append(cleaned) }
                    }
                    i = strStart + byteLen
                    continue
                }
            }
            i += 1
        }
        return names
    }

    private static func decodeABRv6Sample(bytes: [UInt8], start: Int, end: Int, subVersion: UInt16) -> CGImage? {
        // Skip 37-byte ASCII UUID Pascal string (`1 + 36` or 37 bytes) + subversion-specific header.
        // In ABR 6.1: header = 37 + 10 (misc) = 47 bytes before bounds; in ABR 6.2+: 37 + 264 = 301 bytes.
        let candidateOffsets = subVersion == 1 ? [47, 45, 37] : [301, 299, 47]
        func i32(_ o: Int) -> Int {
            let u = (UInt32(bytes[o]) << 24) | (UInt32(bytes[o + 1]) << 16) | (UInt32(bytes[o + 2]) << 8) | UInt32(bytes[o + 3])
            return Int(Int32(bitPattern: u))
        }
        func u16(_ o: Int) -> UInt16 { (UInt16(bytes[o]) << 8) | UInt16(bytes[o + 1]) }

        for rel in candidateOffsets {
            let q = start + rel
            guard q + 19 < end else { continue }
            let top = i32(q), left = i32(q + 4), bottom = i32(q + 8), right = i32(q + 12)
            let w = right - left
            let h = bottom - top
            let depth = Int(u16(q + 16))
            let comp = bytes[q + 18]
            guard w >= 4, w <= 4096, h >= 4, h <= 4096, (depth == 8 || depth == 16), (comp == 0 || comp == 1) else {
                continue
            }
            if let cg = decodeABRBitmap(bytes: bytes, dataStart: q + 19, dataEnd: end, width: w, height: h, depth: depth, compression: comp) {
                return cg
            }
        }
        return nil
    }

    private static func decodeABRBitmap(
        bytes: [UInt8],
        dataStart: Int,
        dataEnd: Int,
        width: Int,
        height: Int,
        depth: Int,
        compression: UInt8
    ) -> CGImage? {
        guard width >= 2, width <= 4096, height >= 2, height <= 4096, depth == 8 || depth == 16 else { return nil }
        let bytesPerSample = depth / 8
        let rowBytes = width * bytesPerSample
        var raw = [UInt8](repeating: 0, count: rowBytes * height)

        if compression == 0 {
            let need = rowBytes * height
            guard dataStart + need <= dataEnd else { return nil }
            raw.replaceSubrange(0..<need, with: bytes[dataStart..<(dataStart + need)])
        } else if compression == 1 {
            // PackBits RLE preceded by `height` big-endian UInt16 scanline byte counts.
            let tableBytes = height * 2
            guard dataStart + tableBytes <= dataEnd else { return nil }
            var src = dataStart + tableBytes
            for row in 0..<height {
                let packedLen = Int((UInt16(bytes[dataStart + row * 2]) << 8) | UInt16(bytes[dataStart + row * 2 + 1]))
                guard src + packedLen <= dataEnd else { return nil }
                let rowEnd = src + packedLen
                var dst = row * rowBytes
                let dstLimit = dst + rowBytes
                var p = src
                while p < rowEnd && dst < dstLimit {
                    let ctrl = Int(Int8(bitPattern: bytes[p]))
                    p += 1
                    if ctrl >= 0 {
                        let count = ctrl + 1
                        guard p + count <= rowEnd else { break }
                        let copyN = min(count, dstLimit - dst)
                        for k in 0..<copyN { raw[dst + k] = bytes[p + k] }
                        p += count
                        dst += copyN
                    } else if ctrl != -128 {
                        let count = -ctrl + 1
                        guard p < rowEnd else { break }
                        let val = bytes[p]
                        p += 1
                        let fillN = min(count, dstLimit - dst)
                        for k in 0..<fillN { raw[dst + k] = val }
                        dst += fillN
                    }
                }
                src = rowEnd
            }
        } else {
            return nil
        }

        // Convert brush opacity mask (`0 = transparent`, `255 = solid tip`) into clean RGBA stamp
        // downscaled to `<= 256px` for crisp rendering on both Light and Dark canvases.
        let maxOut = 256
        let step = max(1, max(width, height) / maxOut)
        let outW = max(1, width / step)
        let outH = max(1, height / step)
        var rgba = [UInt8](repeating: 0, count: outW * outH * 4)
        for y in 0..<outH {
            let sy = min(height - 1, y * step)
            for x in 0..<outW {
                let sx = min(width - 1, x * step)
                let alpha = raw[sy * rowBytes + sx * bytesPerSample]
                let o = (y * outW + x) * 4
                // Render white-ish / crisp mid-high contrast tip with alpha so it pops on card surface.
                rgba[o] = alpha
                rgba[o + 1] = alpha
                rgba[o + 2] = alpha
                rgba[o + 3] = alpha
            }
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: outW * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    // 3. Clip Studio Paint `.sut` (read-only immutable SQLite via system libsqlite3 — zero `-shm` sidecar pollution)
    private static func parseClipStudioSUT(path: String) -> ParsedBrushPack {
        var db: OpaquePointer? = nil
        let immutableURI = URL(fileURLWithPath: path).absoluteString + "?immutable=1"
        guard sqlite3_open_v2(immutableURI, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return ParsedBrushPack(packTitle: nil, formatDetail: "Clip Studio SUT", totalBrushCount: 0, stamps: [])
        }
        defer { sqlite3_close(db) }

        var brushName: String? = nil
        var stmt: OpaquePointer? = nil
        if sqlite3_prepare_v2(db, "SELECT NodeName FROM Node WHERE NodeName IS NOT NULL AND NodeName != '' LIMIT 1;", -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) {
                brushName = String(cString: cStr)
            }
            sqlite3_finalize(stmt)
        }

        var stamps: [ParsedBrushStamp] = []
        let queries = [
            "SELECT OriginalPath, FileData FROM MaterialFile WHERE FileData IS NOT NULL LIMIT 12;",
        ]
        for sql in queries {
            var qStmt: OpaquePointer? = nil
            guard sqlite3_prepare_v2(db, sql, -1, &qStmt, nil) == SQLITE_OK else { continue }
            defer { sqlite3_finalize(qStmt) }
            while sqlite3_step(qStmt) == SQLITE_ROW && stamps.count < maxStamps {
                let label: String = {
                    if let c = sqlite3_column_text(qStmt, 0) {
                        return URL(fileURLWithPath: String(cString: c)).lastPathComponent
                    }
                    return brushName ?? "Brush Tip \(stamps.count + 1)"
                }()
                if let blobPtr = sqlite3_column_blob(qStmt, 1) {
                    let blobLen = Int(sqlite3_column_bytes(qStmt, 1))
                    if blobLen > 32 && blobLen <= 8 * 1024 * 1024 {
                        let blob = Data(bytes: blobPtr, count: blobLen)
                        // Scan for embedded PNG magic (`89 50 4E 47 0D 0A 1A 0A`)
                        let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
                        if let pngRange = blob.range(of: Data(pngMagic)) {
                            let pngSlice = blob.subdata(in: pngRange.lowerBound..<blob.count)
                            if let cg = decodeCGImage(from: pngSlice, maxPixelSize: 256) {
                                stamps.append(ParsedBrushStamp(name: label, subtitle: "\(cg.width)×\(cg.height)", cgImage: cg))
                            }
                        }
                    }
                }
            }
        }
        return ParsedBrushPack(
            packTitle: brushName,
            formatDetail: "Clip Studio SUT",
            totalBrushCount: max(1, stamps.count),
            stamps: stamps
        )
    }

    private static func decodeCGImage(from data: Data, maxPixelSize: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(src, 0, nil)
    }
}

// MARK: - Unified AI Model Header Inspector (.safetensors / .gguf / .onnx / .ckpt)

struct AIModelHeaderSummary: Equatable, Sendable {
    let formatBadge: String
    let architecture: String
    let precisionSummary: String
    let tensorCount: Int?
    let fileSizeBytes: Int64?
    let triggerWords: [String]
    let metadataPairs: [(key: String, value: String)]
    let safetyNotice: String?

    static func == (lhs: AIModelHeaderSummary, rhs: AIModelHeaderSummary) -> Bool {
        lhs.formatBadge == rhs.formatBadge
            && lhs.architecture == rhs.architecture
            && lhs.precisionSummary == rhs.precisionSummary
            && lhs.tensorCount == rhs.tensorCount
            && lhs.fileSizeBytes == rhs.fileSizeBytes
            && lhs.triggerWords == rhs.triggerWords
            && lhs.safetyNotice == rhs.safetyNotice
    }

    static func inspect(url: URL, ext: String, fallbackArch: String?) -> AIModelHeaderSummary? {
        let path = url.path
        guard !ICloudPlatformService.isDataless(path: path),
              FileManager.default.fileExists(atPath: path)
        else { return nil }
        let fileSize = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value

        switch ext {
        case "safetensors":
            guard let st = SafetensorsHeaderSummary.inspect(url: url, fallbackArch: fallbackArch) else {
                return AIModelHeaderSummary(
                    formatBadge: "SAFETENSORS",
                    architecture: fallbackArch ?? "Safetensors",
                    precisionSummary: "Header Unreadable",
                    tensorCount: nil,
                    fileSizeBytes: fileSize,
                    triggerWords: [],
                    metadataPairs: [],
                    safetyNotice: nil
                )
            }
            return AIModelHeaderSummary(
                formatBadge: "SAFETENSORS",
                architecture: st.architecture,
                precisionSummary: st.precisionSummary,
                tensorCount: st.tensorCount,
                fileSizeBytes: fileSize,
                triggerWords: st.triggerWords,
                metadataPairs: st.metadataPairs,
                safetyNotice: nil
            )
        case "gguf":
            return inspectGGUF(url: url, fileSize: fileSize, fallbackArch: fallbackArch)
        case "onnx":
            return inspectONNX(url: url, fileSize: fileSize, fallbackArch: fallbackArch)
        case "ckpt", "pt", "pth":
            return inspectCheckpoint(url: url, ext: ext, fileSize: fileSize, fallbackArch: fallbackArch)
        default:
            return nil
        }
    }

    // Pure-Swift GGUF v2/v3 header + KV reader (zero tensor weight loading; bounded 4 MiB read).
    private static func inspectGGUF(url: URL, fileSize: Int64?, fallbackArch: String?) -> AIModelHeaderSummary? {
        guard let fh = try? FileHandle(forReadingFrom: url),
              let data = try? fh.read(upToCount: 4 * 1024 * 1024)
        else { return nil }
        try? fh.close()
        var c = BinaryCursor(data)
        guard c.readASCII(4) == "GGUF",
              let version = c.readUInt32LE(),
              let rawTensors = c.readUInt64LE(),
              let rawKVs = c.readUInt64LE()
        else {
            return AIModelHeaderSummary(
                formatBadge: "GGUF",
                architecture: fallbackArch ?? "GGUF",
                precisionSummary: "Invalid Magic",
                tensorCount: nil,
                fileSizeBytes: fileSize,
                triggerWords: [],
                metadataPairs: [],
                safetyNotice: nil
            )
        }

        func readGGUFString(_ c: inout BinaryCursor) -> String? {
            guard let len = c.readUInt64LE(), len <= 16 * 1024 * 1024, let slice = c.readSlice(Int(len)) else { return nil }
            return len <= 2048 ? String(data: slice, encoding: .utf8) : nil
        }
        func scalarSize(_ vType: UInt32) -> Int? {
            switch vType {
            case 0, 1, 7: return 1
            case 2, 3: return 2
            case 4, 5, 6: return 4
            case 10, 11, 12: return 8
            default: return nil
            }
        }
        func readOrSkipValue(type: UInt32, c: inout BinaryCursor, capture: Bool) -> String? {
            if let sz = scalarSize(type) {
                guard capture else {
                    if !c.skip(sz) { c.offset = c.data.count }
                    return nil
                }
                switch type {
                case 0: return c.readUInt8().map { "\($0)" }
                case 1: return c.readUInt8().map { "\(Int8(bitPattern: $0))" }
                case 2: return c.readUInt16LE().map { "\($0)" }
                case 3: return c.readUInt16LE().map { "\(Int16(bitPattern: $0))" }
                case 4: return c.readUInt32LE().map { "\($0)" }
                case 5: return c.readUInt32LE().map { "\(Int32(bitPattern: $0))" }
                case 6: return c.readFloat32LE().map { String(format: "%.4g", $0) }
                case 7: return c.readUInt8().map { $0 != 0 ? "true" : "false" }
                case 10: return c.readUInt64LE().map { "\($0)" }
                case 11: return c.readUInt64LE().map { "\(Int64(bitPattern: $0))" }
                case 12: return c.readFloat64LE().map { String(format: "%.4g", $0) }
                default: c.offset = c.data.count; return nil
                }
            }
            if type == 8 { return readGGUFString(&c) }
            if type == 9 {
                guard let elemType = c.readUInt32LE(), let count = c.readUInt64LE(), count <= 2_000_000 else {
                    c.offset = c.data.count; return nil
                }
                if let esz = scalarSize(elemType) {
                    guard c.skip(Int(count) * esz) else { c.offset = c.data.count; return nil }
                    return capture ? "[\(count) items]" : nil
                } else if elemType == 8 {
                    for _ in 0..<Int(count) {
                        guard let slen = c.readUInt64LE(), slen <= 1_000_000, c.skip(Int(slen)) else {
                            c.offset = c.data.count; return nil
                        }
                    }
                    return capture ? "[\(count) strings]" : nil
                }
            }
            c.offset = c.data.count
            return nil
        }

        let tensorCount = Int(min(rawTensors, UInt64(Int.max)))
        let kvCount = Int(min(rawKVs, 512))
        var kvMap: [String: String] = [:]
        for _ in 0..<kvCount {
            guard c.remaining > 0, let key = readGGUFString(&c), let vType = c.readUInt32LE() else { break }
            let wantCapture = !key.hasPrefix("tokenizer.")
            if let val = readOrSkipValue(type: vType, c: &c, capture: wantCapture), wantCapture {
                kvMap[key] = val
            }
        }

        let arch = kvMap["general.architecture"] ?? fallbackArch ?? "GGUF v\(version)"
        let fileTypeCode = kvMap["general.file_type"].flatMap(Int.init)
        let quantLabel = fileTypeCode.map(ggufFileTypeName) ?? "GGUF v\(version)"

        var pairs: [(String, String)] = [("gguf.version", "v\(version)")]
        if let name = kvMap["general.name"], !name.isEmpty { pairs.append(("general.name", name)) }
        if let quant = fileTypeCode { pairs.append(("general.file_type", "\(ggufFileTypeName(quant)) (\(quant))")) }
        for suffix in ["context_length", "block_count", "embedding_length", "attention.head_count", "attention.head_count_kv", "feed_forward_length"] {
            let fullKey = "\(arch).\(suffix)"
            if let v = kvMap[fullKey] { pairs.append((fullKey, v)) }
        }
        if let author = kvMap["general.author"] { pairs.append(("general.author", author)) }
        if let license = kvMap["general.license"] { pairs.append(("general.license", license)) }

        return AIModelHeaderSummary(
            formatBadge: "GGUF v\(version)",
            architecture: arch.uppercased(),
            precisionSummary: quantLabel,
            tensorCount: tensorCount,
            fileSizeBytes: fileSize,
            triggerWords: [],
            metadataPairs: pairs,
            safetyNotice: nil
        )
    }

    private static func ggufFileTypeName(_ code: Int) -> String {
        switch code {
        case 0: return "F32"
        case 1: return "F16"
        case 2: return "Q4_0"
        case 3: return "Q4_1"
        case 7: return "Q8_0"
        case 8: return "Q5_0"
        case 9: return "Q5_1"
        case 10: return "Q2_K"
        case 11: return "Q3_K_S"
        case 12: return "Q3_K_M"
        case 13: return "Q3_K_L"
        case 14: return "Q4_K_S"
        case 15: return "Q4_K_M"
        case 16: return "Q5_K_S"
        case 17: return "Q5_K_M"
        case 18: return "Q6_K"
        case 19: return "IQ2_XXS"
        case 20: return "IQ2_XS"
        case 21: return "Q2_K_S"
        case 22: return "IQ3_XS"
        case 23: return "IQ3_XXS"
        case 24: return "IQ1_S"
        case 25: return "IQ4_NL"
        case 26: return "IQ3_S"
        case 27: return "IQ3_M"
        case 28: return "IQ2_S"
        case 29: return "IQ2_M"
        case 30: return "IQ4_XS"
        case 31: return "IQ1_M"
        case 32: return "BF16"
        default: return "Quant #\(code)"
        }
    }

    // Pure-Swift ONNX protobuf wire-format header scanner (skips Field 7 `graph` weight blob!).
    private static func inspectONNX(url: URL, fileSize: Int64?, fallbackArch: String?) -> AIModelHeaderSummary? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 128 * 1024), !head.isEmpty else { return nil }

        var c = BinaryCursor(head)
        var irVersion: UInt64? = nil
        var producerName: String? = nil
        var producerVersion: String? = nil
        var domain: String? = nil
        var modelVersion: UInt64? = nil
        var opsetVersion: UInt64? = nil

        while let tag = c.readVarint() {
            let fieldNum = tag >> 3
            let wireType = tag & 0x07
            switch wireType {
            case 0:
                guard let v = c.readVarint() else { break }
                if fieldNum == 1 { irVersion = v }
                else if fieldNum == 5 { modelVersion = v }
            case 2:
                guard let lenU64 = c.readVarint(),
                      let slice = c.readSlice(Int(min(lenU64, UInt64(Int.max))))
                else { c.offset = c.data.count; break }
                if fieldNum == 2 { producerName = String(data: slice, encoding: .utf8) }
                else if fieldNum == 3 { producerVersion = String(data: slice, encoding: .utf8) }
                else if fieldNum == 4 { domain = String(data: slice, encoding: .utf8) }
                else if fieldNum == 8 {
                    var sc = BinaryCursor(slice)
                    while let stag = sc.readVarint() {
                        let sfield = stag >> 3
                        let swire = stag & 0x07
                        if swire == 0, let sval = sc.readVarint() {
                            if sfield == 2 { opsetVersion = sval }
                        } else if swire == 2, let slen = sc.readVarint() {
                            _ = sc.skip(Int(min(slen, UInt64(sc.remaining))))
                        } else {
                            break
                        }
                    }
                }
            case 1:
                if !c.skip(8) { c.offset = c.data.count }
            case 5:
                if !c.skip(4) { c.offset = c.data.count }
            default:
                c.offset = c.data.count
            }
        }

        var pairs: [(String, String)] = []
        if let ir = irVersion { pairs.append(("onnx.ir_version", "IR v\(ir)")) }
        if let prod = producerName, !prod.isEmpty {
            let ver = (producerVersion?.isEmpty == false) ? " \(producerVersion!)" : ""
            pairs.append(("onnx.producer", "\(prod)\(ver)"))
        }
        if let dom = domain, !dom.isEmpty { pairs.append(("onnx.domain", dom)) }
        if let opset = opsetVersion { pairs.append(("onnx.opset", "opset \(opset)")) }
        if let mv = modelVersion { pairs.append(("onnx.model_version", "\(mv)")) }

        return AIModelHeaderSummary(
            formatBadge: "ONNX",
            architecture: producerName ?? fallbackArch ?? "ONNX Graph",
            precisionSummary: opsetVersion.map { "Opset \($0)" } ?? (irVersion.map { "IR v\($0)" } ?? "Protobuf"),
            tensorCount: nil,
            fileSizeBytes: fileSize,
            triggerWords: [],
            metadataPairs: pairs,
            safetyNotice: nil
        )
    }

    // Honest header inspection for `.ckpt` / `.pt` / `.pth` (zero pickle execution!).
    private static func inspectCheckpoint(url: URL, ext: String, fileSize: Int64?, fallbackArch: String?) -> AIModelHeaderSummary {
        var isZip = false
        var pickleProtocol: UInt8? = nil
        if let fh = try? FileHandle(forReadingFrom: url),
           let magic = try? fh.read(upToCount: 4), magic.count >= 2
        {
            if magic.count >= 4, magic[0] == 0x50, magic[1] == 0x4B, magic[2] == 0x03, magic[3] == 0x04 {
                isZip = true
            } else if magic[0] == 0x80 {
                pickleProtocol = magic[1]
            }
            try? fh.close()
        }

        var pairs: [(String, String)] = []
        var tensorEstimate: Int? = nil
        if isZip {
            let entries = ZipEmbeddedDecoder.listEntries(atPath: url.path, maxEntries: 4096)
            let dataEntries = entries.filter { !$0.isDirectory && $0.name.contains("/data/") }
            tensorEstimate = dataEntries.isEmpty ? nil : dataEntries.count
            pairs.append(("container", "PyTorch ZIP (\(entries.count) entries)"))
            if let versionEntry = entries.first(where: { $0.name.hasSuffix("/version") }),
               let vData = ZipEmbeddedDecoder.extractEntryData(atPath: url.path, entryName: versionEntry.name, maxBytes: 128),
               let vStr = String(data: vData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !vStr.isEmpty
            {
                pairs.append(("pytorch.archive_version", vStr))
            }
        } else if let proto = pickleProtocol {
            pairs.append(("container", "Python Pickle (protocol \(proto))"))
        } else {
            pairs.append(("container", "Binary Checkpoint"))
        }

        return AIModelHeaderSummary(
            formatBadge: ext.uppercased(),
            architecture: fallbackArch ?? (isZip ? "PyTorch Checkpoint" : "Legacy Pickle"),
            precisionSummary: isZip ? "PyTorch ZIP" : "Pickle",
            tensorCount: tensorEstimate,
            fileSizeBytes: fileSize,
            triggerWords: [],
            metadataPairs: pairs,
            safetyNotice: TroveL10n.t(
                "stage.atom.ckpt_pickle_notice",
                fallback: "此检查点包含 Python Pickle 序列化数据。Trove 仅执行静态容器头扫描，绝不反序列化或执行其中代码。"
            )
        )
    }
}

