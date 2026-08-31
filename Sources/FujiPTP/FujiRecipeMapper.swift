// Development tooling for the Mac only: it drives exiftool as a
// subprocess, which iOS has no equivalent of.
#if os(macOS)
import Foundation

/// Development-only: maps unnamed PTP properties to their real meaning by
/// changing each one, taking a frame, and seeing which Fujifilm metadata field
/// moves. macOS-only (shells out to exiftool); never shipped in the app.
public extension FujiPTPClient {

    /// Never blind-write these while surveying: they command the camera rather
    /// than describe a picture setting.
    static let controlRegisters: Set<UInt16> = [
        0xD039,  // ReleaseEx — the other half of the capture control
        0xD207,  // PriorityMode
        0xD208,  // CCameraCommandShoot::SelectCaptureFunction — fires the shutter
        0xD209,  // AFStatus
        0xD20C,  // MediaRecord
        0xD211,  // MediaStatus
        0xD212,  // EventsList
        0xD21B,  // DeviceError
        0xD230,  // ForceMode
        0xD38C,  // lens zoom caps
        0xD17F,  // ResetSetting / FormatMemoryCard
        0xD17B,  // PowerControl / firmware update
        0xD21D,  // firmware update status
        0xD183,  // StartRawConversion
        0xD145, 0xD146,  // Password
        0xDF00, 0xDF01, 0xDF24,  // camera/client state, remote version
        0x5011,  // DateTime
    ]

    struct RecipeMapping: Sendable {
        public let code: UInt16
        public let from: Int64
        public let to: Int64
        /// Metadata fields that changed, as "Field: base -> new".
        public let changes: [String]
    }

    /// Walks one property through every allowed value, shooting a frame at each
    /// and reading back what the file says. This is the only way to learn what a
    /// number *means*: the SDK deals in raw integers and ships no value names,
    /// so the camera's own metadata is the authority.
    ///
    /// Restores the original value when finished.
    public func probeValues(code: UInt16,
                            exiftool: String = "/opt/homebrew/bin/exiftool",
                            limit: Int = 12,
                            progress: @escaping (Int64, [String]) -> Void) async throws {
        let desc = try await getPropertyDesc(code, name: fujiName(code) ?? "?")
        guard desc.allowed.count > 1 else { return }
        let original = desc.current
        let base = try await captureFieldsPublic(exiftool: exiftool)

        // Sample evenly when the list is long: 40 flash-power steps do not need
        // 40 frames to reveal which metadata field they drive.
        let values = desc.allowed.count <= limit
            ? desc.allowed
            : stride(from: 0, to: desc.allowed.count, by: max(1, desc.allowed.count / limit))
                .map { desc.allowed[$0] }

        for value in values where value != original {
            do {
                try await setProperty(code, value: value, dataType: desc.dataType)
                // The body needs a moment to fold a new setting into the frame it
                // is about to render; shooting immediately captures the old one.
                try await Task.sleep(nanoseconds: 1_200_000_000)
                let readBack = (try? await getProperty(code, dataType: desc.dataType)) ?? value
                let fields = try await captureFieldsPublic(exiftool: exiftool)
                guard readBack == value else {
                    progress(value, ["(camera reverted to \(readBack))"])
                    continue
                }
                progress(value, Self.diff(base, fields))
            } catch {
                progress(value, ["(error: \(error.localizedDescription))"])
            }
        }
        try? await setProperty(code, value: original, dataType: desc.dataType)
    }

    /// Capture a frame and return its Fujifilm metadata.
    public func captureFieldsPublic(exiftool: String) async throws -> [String: String] {
        let data = try await captureAndFetch()
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("fujiprobe-\(data.count).raf")
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        return Self.runExiftool(exiftool, path: tmp.path)
    }

    /// For each settable, unnamed property: change it, capture, diff metadata,
    /// restore. `progress` reports each result as it lands.
    func mapUnnamedRecipe(exiftool: String = "/opt/homebrew/bin/exiftool",
                          includeNamed: Bool = false,
                          only: [UInt16]? = nil,
                          progress: @escaping (RecipeMapping) -> Void) async throws {
        let baseFields = try await captureFields(exiftool: exiftool)

        let codes: [UInt16]
        if let only { codes = only } else { codes = try await supportedPropertyCodes() }
        for code in codes {
            let named = fujiName(code) != nil
            if only == nil, named, !includeNamed { continue }
            guard let desc = try? await getPropertyDesc(code, name: "?"),
                  !desc.isLocked, desc.allowed.count > 1
            else { continue }
            // Sample a few distinct values so a field that only moves at the
            // extremes still shows up.
            let candidates = Array(desc.allowed.filter { $0 != desc.current }.prefix(3))
            guard let target = candidates.first else { continue }

            do {
                for value in candidates {
                    try await setProperty(code, value: value, dataType: desc.dataType)
                    try await Task.sleep(nanoseconds: 800_000_000)  // let the setting apply
                    let fields = try await captureFields(exiftool: exiftool)
                    let changes = Self.diff(baseFields, fields)
                    progress(RecipeMapping(code: code, from: desc.current, to: value, changes: changes))
                }
                // Restore so later diffs stay against a stable baseline.
                try? await setProperty(code, value: desc.current, dataType: desc.dataType)
            } catch FujiPTPError.ptpFailed(0xA002) {
                // Not writable in the camera's current state — skip quietly so
                // the survey keeps moving.
                progress(RecipeMapping(code: code, from: desc.current, to: target,
                                       changes: ["(not writable in this camera state)"]))
            } catch {
                progress(RecipeMapping(code: code, from: desc.current, to: target,
                                       changes: ["(error: \(error.localizedDescription))"]))
            }
        }
    }

    /// Captures a frame and returns its Fujifilm metadata as field:value pairs.
    private func captureFields(exiftool: String) async throws -> [String: String] {
        let data = try await captureAndFetch()
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("fujimap-\(UInt64(data.count)).raf")
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        return Self.runExiftool(exiftool, path: tmp.path)
    }

    static func runExiftool(_ tool: String, path: String) -> [String: String] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: tool)
        // -s -s -s: tag names only; -FujiFilm:all: just the maker-note recipe.
        proc.arguments = ["-s", "-s", "-s", "-FujiFilm:all", path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return [:] }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        var fields: [String: String] = [:]
        for line in String(decoding: out, as: UTF8.self).split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            fields[key] = value
        }
        return fields
    }

    static func diff(_ base: [String: String], _ now: [String: String]) -> [String] {
        var out: [String] = []
        for (key, value) in now where base[key] != value {
            // Ignore fields that always move frame to frame.
            if ["Image Count", "Sequence Number", "Exposure Count",
                "Internal Serial Number"].contains(key) { continue }
            out.append("\(key): \(base[key] ?? "—") -> \(value)")
        }
        return out.sorted()
    }
}
#endif
