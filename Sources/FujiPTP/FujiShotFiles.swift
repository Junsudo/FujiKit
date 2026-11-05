import Foundation

/// Reads back the names tethered shots are saved under, `GFX_<date>_<time>`
/// with an optional `-n`, so a RAW and JPEG of one release stay one shot.
public enum FujiShotFiles {
    /// Newest first, JPEG leading in each group. Other files are ignored.
    public static func group(_ names: [String]) -> [[String]] {
        var groups: [String: [String]] = [:]
        for name in names where name.hasPrefix("GFX_") {
            let url = URL(fileURLWithPath: name)
            guard ["RAF", "JPG"].contains(url.pathExtension.uppercased()) else { continue }
            groups[url.deletingPathExtension().lastPathComponent, default: []].append(name)
        }
        return groups.keys.sorted(by: >).map { stem in
            groups[stem]!.sorted { $0.hasSuffix("JPG") && !$1.hasSuffix("JPG") }
        }
    }
}
