import Foundation

/// Reads back the names tethered shots are saved under, `GFX_<date>_<time>`
/// with an optional `-n`, so a RAW and JPEG of one release stay one shot.
public enum FujiShotFiles {
    /// JPEG first, then HEIF, then RAW: the order a viewer can open fastest.
    private static let extensions = ["JPG", "HEIC", "RAF"]

    /// Newest first, JPEG leading in each group. Other files are ignored.
    public static func group(_ names: [String]) -> [[String]] {
        var groups: [String: [String]] = [:]
        for name in names where !name.hasPrefix(".") {
            let url = URL(fileURLWithPath: name)
            guard extensions.contains(url.pathExtension.uppercased()) else { continue }
            groups[url.deletingPathExtension().lastPathComponent, default: []].append(name)
        }
        func rank(_ name: String) -> Int {
            extensions.firstIndex(of: URL(fileURLWithPath: name).pathExtension.uppercased()) ?? extensions.count
        }
        return groups.keys.sorted(by: >).map { stem in groups[stem]!.sorted { rank($0) < rank($1) } }
    }

    /// The stem for a new shot. `{name}` is the session, `{n}` a four-digit
    /// count, `{date}` and `{time}` the moment; dark frames lead with DARK_.
    public static func stem(_ template: String, name: String, number: Int, date: Date, dark: Bool = false) -> String {
        let d = DateFormatter(), t = DateFormatter()
        d.dateFormat = "yyyyMMdd"
        t.dateFormat = "HHmmss"
        let stem = template
            .replacingOccurrences(of: "{name}", with: name)
            .replacingOccurrences(of: "{n}", with: String(format: "%04d", number))
            .replacingOccurrences(of: "{date}", with: d.string(from: date))
            .replacingOccurrences(of: "{time}", with: t.string(from: date))
        return dark ? "DARK_" + stem : stem
    }

    /// The number after the highest already in the folder for this template,
    /// so a session picks up where it stopped instead of overwriting.
    public static func nextNumber(after names: [String], template: String, name: String) -> Int {
        guard template.contains("{n}") else { return 1 }
        var pattern = NSRegularExpression.escapedPattern(for: template)
        pattern = pattern.replacingOccurrences(of: "\\{name\\}", with: NSRegularExpression.escapedPattern(for: name))
            .replacingOccurrences(of: "\\{n\\}", with: "(\\d+)")
            .replacingOccurrences(of: "\\{date\\}", with: "\\d{8}")
            .replacingOccurrences(of: "\\{time\\}", with: "\\d{6}")
        guard let regex = try? NSRegularExpression(pattern: "^(?:DARK_)?" + pattern + "(?:-\\d+)?$") else { return 1 }
        var highest = 0
        for file in names {
            let stem = URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent
            let range = NSRange(stem.startIndex..., in: stem)
            if let m = regex.firstMatch(in: stem, range: range), let r = Range(m.range(at: 1), in: stem), let n = Int(stem[r]) {
                highest = max(highest, n)
            }
        }
        return highest + 1
    }

    /// A folder name from what someone typed: no path, nothing Finder hides.
    public static func sessionFolderName(_ text: String) -> String {
        let cleaned = text.components(separatedBy: CharacterSet(charactersIn: "/\\:\n\r\t")).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
        return String(cleaned.prefix(80))
    }
}

/// Decides which shot each incoming file belongs to. One release gives one
/// shot, except that a burst or a camera bracket gives many from one release:
/// a second file of a kind already seen is the next frame.
public struct FujiShotAssembler {
    private var kinds: Set<String> = []
    private var release = -1
    private var last = Date.distantPast
    private let gap: TimeInterval

    public init(gap: TimeInterval = 5) { self.gap = gap }

    /// True when this file starts a new shot.
    public mutating func add(kind: String, release: Int, at date: Date) -> Bool {
        let isNew = kinds.isEmpty || release != self.release || kinds.contains(kind) || date.timeIntervalSince(last) > gap
        if isNew { kinds = [] }
        kinds.insert(kind)
        self.release = release
        last = date
        return isNew
    }
}

/// Star ratings kept beside the file as an XMP sidecar, where Capture One and
/// Lightroom read them. -1 is Lightroom's "rejected".
public enum FujiShotSidecar {
    public static func updated(_ existing: String?, rating: Int) -> String {
        guard let existing, !existing.isEmpty else {
            return """
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
             <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="\(rating)"/>
             </rdf:RDF>
            </x:xmpmeta>

            """
        }
        // Someone else's sidecar: everything but the rating stays as it was.
        if let range = existing.range(of: #"xmp:Rating="-?\d+""#, options: .regularExpression) {
            return existing.replacingCharacters(in: range, with: "xmp:Rating=\"\(rating)\"")
        }
        guard let open = existing.range(of: "<rdf:Description") else { return existing }
        let namespace = existing.contains("xmlns:xmp=") ? "" : #" xmlns:xmp="http://ns.adobe.com/xap/1.0/""#
        return existing.replacingCharacters(in: open, with: "<rdf:Description\(namespace) xmp:Rating=\"\(rating)\"")
    }

    /// A new sidecar with keywords and a caption, for the shots of a session.
    public static func fresh(rating: Int, keywords: [String], caption: String, copyright: String = "") -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        }
        let words = keywords.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var body = ""
        if !words.isEmpty {
            body += "   <dc:subject><rdf:Bag>" + words.map { "<rdf:li>\(esc($0))</rdf:li>" }.joined() + "</rdf:Bag></dc:subject>\n"
        }
        if !caption.isEmpty {
            body += "   <dc:description><rdf:Alt><rdf:li xml:lang=\"x-default\">\(esc(caption))</rdf:li></rdf:Alt></dc:description>\n"
        }
        if !copyright.isEmpty {
            body += "   <dc:rights><rdf:Alt><rdf:li xml:lang=\"x-default\">\(esc(copyright))</rdf:li></rdf:Alt></dc:rights>\n"
        }
        return """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmp:Rating="\(rating)">
        \(body)  </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>

        """
    }

    public static func rating(in text: String) -> Int? {
        guard let range = text.range(of: #"xmp:Rating="-?\d+""#, options: .regularExpression) else { return nil }
        return Int(text[range].dropFirst(12).dropLast())
    }
}
