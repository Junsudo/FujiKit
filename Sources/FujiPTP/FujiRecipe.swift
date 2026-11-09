import Foundation

/// Film simulation recipes as people write and share them, one setting a
/// line ("Film Simulation: Classic Chrome", "White Balance: 5200K, +2 Red &
/// -3 Blue"), turned into camera values and back. Values are the SDK's, by
/// the same ids as the app's controls.
public enum FujiRecipe {
    public struct Parsed: Equatable {
        public var name: String?
        public var values: [String: Int] = [:]
        /// Lines that looked like settings but could not be read.
        public var unread: [String] = []
    }

    static func key(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "negative", with: "neg")
            .filter { $0.isLetter || $0.isNumber }
    }

    /// The first number in a piece of text, with its sign and halves.
    static func number(_ s: String) -> Double? {
        guard let r = s.range(of: #"[+\-−]?\d+(\.\d+)?"#, options: .regularExpression) else { return nil }
        return Double(s[r].replacingOccurrences(of: "−", with: "-"))
    }

    /// "+1 1/3", "-2/3", "+1": thirds of a stop.
    public static func thirds(_ s: String) -> Int? {
        let t = s.replacingOccurrences(of: "−", with: "-")
        guard let r = t.range(of: #"[+\-]?\s*\d+(\s+\d/3|/3)?"#, options: .regularExpression) else { return nil }
        let part = t[r].replacingOccurrences(of: " ", with: "")
        let negative = part.hasPrefix("-")
        let body = part.trimmingCharacters(in: CharacterSet(charactersIn: "+-"))
        var total = 0
        if body.hasSuffix("/3") {
            let digits = body.dropLast(2)
            if digits.count > 1, let whole = Int(digits.dropLast()), let frac = Int(String(digits.last!)) { total = whole * 3 + frac }
            else if let frac = Int(digits) { total = frac }
        } else if let whole = Int(body) { total = whole * 3 }
        return negative ? -total : total
    }

    private static func lookup(_ text: String, _ names: (Int) -> String, _ candidates: [Int]) -> Int? {
        let k = key(text)
        if let exact = candidates.first(where: { key(names($0)) == k }) { return exact }
        return candidates.first { !key(names($0)).isEmpty && k.contains(key(names($0))) && key(names($0)).count > 2 }
    }

    public static func parse(_ text: String) -> Parsed {
        var out = Parsed()
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            guard let colon = line.firstIndex(of: ":") else {
                if out.name == nil, out.values.isEmpty { out.name = line }
                continue
            }
            let field = key(String(line[..<colon]))
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            let v = key(value)
            var read = true
            switch field {
            case "filmsimulation", "film":
                let films = Array(1...20)
                var k = v.replacingOccurrences(of: "eternableachbypass", with: "bleachbypass")
                if k == "classicneg" { k = "classicneg" }
                if let f = films.first(where: { key(XSDKValues.filmLabel($0)) == k }) ?? lookup(value, XSDKValues.filmLabel, films.reversed()) {
                    out.values["film"] = f
                } else { read = false }
            case "graineffect", "grain":
                if v.hasPrefix("off") { out.values["grain"] = 1 }
                else {
                    let strong = v.contains("strong"), large = v.contains("large")
                    out.values["grain"] = strong ? (large ? 5 : 3) : (large ? 4 : 2)
                }
            case "colorchromeeffect", "colourchromeeffect":
                if let e = lookup(value, XSDKValues.effectLabel, [1, 2, 3]) { out.values["chrome"] = e } else { read = false }
            case "colorchromefxblue", "colourchromefxblue", "colorchromeeffectblue":
                if let e = lookup(value, XSDKValues.effectLabel, [1, 2, 3]) { out.values["chromeblue"] = e } else { read = false }
            case "smoothskineffect":
                if let e = lookup(value, XSDKValues.effectLabel, [1, 2, 3]) { out.values["skin"] = e } else { read = false }
            case "whitebalance", "wb":
                let modePart = value.split(separator: ",").first.map(String.init) ?? value
                if let k = modePart.range(of: #"\d{4,5}\s*K"#, options: .regularExpression) {
                    out.values["wb"] = 0x8007
                    out.values["kelvin"] = Int(modePart[k].filter(\.isNumber))
                } else if key(modePart).contains("white") {
                    out.values["wb"] = 0x8020
                } else if key(modePart).contains("ambience") {
                    out.values["wb"] = 0x8021
                } else if let m = lookup(modePart, XSDKValues.wbLabel, [0x2, 0x4, 0x6, 0x8, 0x8001, 0x8002, 0x8003, 0x8006]) {
                    out.values["wb"] = m
                } else { read = false }
                if let r = value.range(of: #"[+\-−]?\d+\s*Red"#, options: [.regularExpression, .caseInsensitive]), let n = number(String(value[r])) {
                    out.values["wbred"] = Int(n)
                }
                if let b = value.range(of: #"[+\-−]?\d+\s*Blue"#, options: [.regularExpression, .caseInsensitive]), let n = number(String(value[b])) {
                    out.values["wbblue"] = Int(n)
                }
            case "dynamicrange":
                if v.hasPrefix("auto") { out.values["dr"] = 0xFFFF }
                else if let n = number(value), [100, 200, 400].contains(Int(n)) { out.values["dr"] = Int(n) } else { read = false }
            case "highlight", "highlights", "highlighttone":
                if let n = number(value) { out.values["highlight"] = Int((n * 10).rounded()) } else { read = false }
            case "shadow", "shadows", "shadowtone":
                if let n = number(value) { out.values["shadow"] = Int((n * 10).rounded()) } else { read = false }
            case "color", "colour", "saturation":
                if let n = number(value) { out.values["color"] = Int(n) * 10 } else { read = false }
            case "sharpness", "sharpening":
                if let n = number(value) { out.values["sharpness"] = Int(n) * 10 } else { read = false }
            case "clarity":
                if let n = number(value) { out.values["clarity"] = Int(n) * 10 } else { read = false }
            case "highisonr", "noisereduction", "nr":
                if let n = number(value), let code = [0x5000, 0x6000, 0x0000, 0x1000, 0x2000, 0x3000, 0x4000, 0x7000, 0x8000]
                    .first(where: { Double(XSDKValues.noiseReductionLabel($0)) == n }) {
                    out.values["nr"] = code
                } else { read = false }
            case "exposurecompensation", "ev":
                if let t = thirds(value) { out.values["ev"] = t * 10 } else { read = false }
            case "iso":
                // "Auto, up to ISO 6400" is a range the SDK cannot take as one value.
                if !v.contains("auto"), let n = number(value) { out.values["iso"] = Int(n) } else { read = false }
            case "monochromaticcolor", "monochromaticcolour":
                if let r = value.range(of: #"WC\s*[+\-−]?\d+"#, options: [.regularExpression, .caseInsensitive]), let n = number(String(value[r])) {
                    out.values["monowarm"] = Int(n) * 10
                }
                if let r = value.range(of: #"MG\s*[+\-−]?\d+"#, options: [.regularExpression, .caseInsensitive]), let n = number(String(value[r])) {
                    out.values["monogreen"] = Int(n) * 10
                }
            default:
                read = false
            }
            if !read { out.unread.append(line) }
        }
        return out
    }

    /// The camera's settings, written the way recipes are shared.
    public static func text(name: String, values v: [String: Int]) -> String {
        var lines = [name]
        func add(_ title: String, _ id: String, _ label: (Int) -> String) { if let x = v[id] { lines.append("\(title): \(label(x))") } }
        add("Film Simulation", "film", XSDKValues.filmLabel)
        if let g = v["grain"] {
            lines.append("Grain Effect: " + ([1: "Off", 2: "Weak, Small", 3: "Strong, Small", 4: "Weak, Large", 5: "Strong, Large", 7: "Off"][g] ?? "Off"))
        }
        add("Color Chrome Effect", "chrome", XSDKValues.effectLabel)
        add("Color Chrome FX Blue", "chromeblue", XSDKValues.effectLabel)
        if let wb = v["wb"] {
            let mode = wb == 0x8007 ? "\(v["kelvin"] ?? 5500)K" : XSDKValues.wbLabel(wb)
            lines.append("White Balance: \(mode), \(XSDKValues.signedLabel(v["wbred"] ?? 0)) Red & \(XSDKValues.signedLabel(v["wbblue"] ?? 0)) Blue")
        }
        add("Dynamic Range", "dr", XSDKValues.dynamicRangeLabel)
        add("Highlight", "highlight", XSDKValues.toneLabel)
        add("Shadow", "shadow", XSDKValues.toneLabel)
        add("Color", "color", XSDKValues.tensLabel)
        add("Sharpness", "sharpness", XSDKValues.tensLabel)
        add("High ISO NR", "nr", XSDKValues.noiseReductionLabel)
        add("Clarity", "clarity", XSDKValues.tensLabel)
        add("Exposure Compensation", "ev", XSDKValues.evLabel)
        return lines.joined(separator: "\n")
    }
}
