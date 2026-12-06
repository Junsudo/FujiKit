import Foundation
import CFujiXSDK
import FujiPTP

/// Swift side of the FUJIFILM Camera Control SDK bridge.
///
/// The SDK's macOS redistributable set (XAPI.bundle, FTLPTPIP.dylib, the
/// FF00xxAPI.bundle model modules, XSDK.DAT) lives in Vendor/FujiXSDK/macOS
/// and is copied into the app by build-app.sh. Every call blocks, so run them
/// off the main thread; one camera handle at a time.
public enum FujiXSDK {
    public enum Interface {
        case wifiLocal
        case wifiIP(String)
        case usb

        var code: Int {
            switch self {
            case .usb: return 0x01
            case .wifiLocal: return 0x10
            case .wifiIP: return 0x20
            }
        }
        var address: String? { if case .wifiIP(let a) = self { return a } else { return nil } }
        public var isWireless: Bool { if case .usb = self { return false } else { return true } }
    }

    public struct Failure: LocalizedError {
        public let what: String
        public let apiCode: Int
        public let errCode: Int
        /// Why a camera "running another function" was busy, from XSDK_GetErrorDetails.
        public var busyWith: String?
        public init(what: String, apiCode: Int, errCode: Int, busyWith: String? = nil) {
            self.what = what; self.apiCode = apiCode; self.errCode = errCode; self.busyWith = busyWith
        }
        public var errorDescription: String? {
            if let busyWith { return "the camera is busy: \(busyWith)" }
            return "\(what) failed: \(XSDKValues.errorName(errCode)) (api 0x\(String(apiCode, radix: 16)), err 0x\(String(errCode, radix: 16)))"
        }
        public var isCommunication: Bool { errCode == 0x2001 || errCode == 0x2002 }
    }

    public struct LoadFailure: LocalizedError {
        public let tried: [String: String]
        public var errorDescription: String? {
            "FUJIFILM SDK not found — tried:\n" + tried.map { "  \($0.key): \($0.value)" }.sorted().joined(separator: "\n")
        }
    }

    /// Where the SDK is looked for, in order: an explicit override, the copy
    /// build-app.sh puts inside the app, the copy vendored in this repository
    /// (for fuji-cli run from .build), then the unpacked download.
    public static var searchPaths: [String] {
        var paths: [String] = []
        if let env = ProcessInfo.processInfo.environment["FUJI_XSDK_DIR"], !env.isEmpty { paths.append(env) }
        if let frameworks = Bundle.main.privateFrameworksPath { paths.append(frameworks + "/XSDK") }
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        paths.append(repo.appendingPathComponent("Vendor/FujiXSDK/macOS").path)
        #if os(macOS)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        paths.append(home + "/Library/Application Support/FujiWireless/XSDK")
        paths.append(home + "/Downloads/SDK13410/REDISTRIBUTABLES/macOS/SDK_13400")
        #else
        paths.append(Bundle.main.bundlePath + "/sdk-ios")   // the retagged copy an iOS app carries
        #endif
        return paths
    }

    public private(set) static var loadedFrom: String?

    /// Opens and initialises the SDK. Returns the folder it came from.
    @discardableResult
    public static func load(dir: String? = nil) throws -> String {
        if let d = loadedFrom { return d }
        var tried: [String: String] = [:]
        for candidate in dir.map({ [$0] }) ?? searchPaths {
            guard FileManager.default.fileExists(atPath: candidate + "/XAPI.bundle") else {
                tried[candidate] = "no XAPI.bundle"; continue
            }
            var err = [CChar](repeating: 0, count: 512)
            if fx_load(candidate, &err, Int32(err.count)) != 0 {
                tried[candidate] = String(cString: err); continue
            }
            let r = fx_init()
            guard r == 0 else { throw lastError("XSDK_Init", handle: nil) }
            loadedFrom = candidate
            return candidate
        }
        throw LoadFailure(tried: tried)
    }

    public static func shutdown() {
        guard loadedFrom != nil else { return }
        _ = fx_exit()
        loadedFrom = nil
    }

    /// Number of cameras found on the interface.
    public static func detect(_ interface: Interface) throws -> Int {
        var count = 0
        let r = interface.address.map { fx_detect(interface.code, $0, &count) } ?? fx_detect(interface.code, nil, &count)
        guard r == 0 else { throw lastError("XSDK_Detect", handle: nil) }
        return count
    }

    static func lastError(_ what: String, handle: UnsafeMutableRawPointer?) -> Failure {
        var api = 0, code = 0
        _ = fx_get_error(handle, &api, &code)
        var busy: String?
        if code == 0x1017, let handle {
            var detail = 0
            if fx_error_details(handle, &detail) == 0 { busy = XSDKValues.busyReason(detail) }
        }
        return Failure(what: what, apiCode: api, errCode: code, busyWith: busy)
    }
}

/// One open camera session.
public final class XSDKCamera: @unchecked Sendable {
    public struct Info {
        public let product: String
        public let firmware: String
        public let serial: String
        public let framework: String
        public let deviceName: String
    }

    public enum ImageKind: Equatable, Sendable {
        case live, jpeg, raw, heif, other(Int)
        init(format: Int) {
            switch format & 0xFF {
            case 4: self = .live
            case 7: self = .jpeg
            case 1: self = .raw
            case 0x12: self = .heif
            default: self = .other(format)
            }
        }
        public var fileExtension: String {
            switch self {
            case .jpeg, .live: return "JPG"
            case .raw: return "RAF"
            case .heif: return "HEIC"
            case .other: return "BIN"
            }
        }
    }

    private var handle: UnsafeMutableRawPointer?
    private let lock = NSLock()
    public private(set) var info: Info?

    public init() {}
    deinit { close() }

    private func call(_ what: String, _ body: (UnsafeMutableRawPointer?) -> Int) throws {
        lock.lock(); defer { lock.unlock() }
        guard handle != nil else { throw FujiXSDK.Failure(what: what, apiCode: 0, errCode: 0x1001) }
        let start = DispatchTime.now().uptimeNanoseconds
        let result = body(handle)
        callCount += 1
        callNanos += DispatchTime.now().uptimeNanoseconds - start
        guard result == 0 else { throw FujiXSDK.lastError(what, handle: handle) }
    }

    private var callCount = 0
    private var callNanos: UInt64 = 0
    /// Calls made and time spent in them since the last look, for the session log.
    public func takeCallStats() -> (calls: Int, seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        defer { callCount = 0; callNanos = 0 }
        return (callCount, Double(callNanos) / 1e9)
    }

    /// Opens the `index`-th camera from the last detect.
    public func open(index: Int = 0) throws -> Info {
        lock.lock(); defer { lock.unlock() }
        var h: UnsafeMutableRawPointer?
        var mode = 0
        if fx_open_ex("ENUM:\(index)", &h, &mode) != 0 {
            let failure = FujiXSDK.lastError("XSDK_OpenEx", handle: h)
            // In a menu or playback the body answers FORCEMODE_BUSY; the SDK
            // says SetForceMode recovers it, which takes it to shooting.
            guard failure.errCode == 0x1016, let h, fx_force_shoot(h) == 0 else { throw failure }
            usleep(500_000)
        }
        guard let h else { throw FujiXSDK.lastError("XSDK_OpenEx", handle: nil) }
        handle = h
        var d = FXDeviceInformation()
        _ = fx_get_device_info(h, &d)
        func s<T>(_ t: T) -> String {
            withUnsafeBytes(of: t) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        let i = Info(product: s(d.strProduct), firmware: s(d.strFirmware), serial: s(d.strSerialNo),
                     framework: s(d.strFramework), deviceName: s(d.strDeviceName))
        info = i
        return i
    }

    /// SetForceMode to shooting, for a body left in a menu or playback.
    public func forceShoot() -> Int {
        lock.lock(); defer { lock.unlock() }
        guard let h = handle else { return -1 }
        return fx_force_shoot(h)
    }

    public func close() {
        lock.lock(); defer { lock.unlock() }
        if let h = handle { _ = fx_close(h) }
        handle = nil
    }

    public var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return handle != nil }

    // MARK: Modes

    /// 1 = camera priority (default; recent bodies need nothing else), 2 = PC priority.
    /// 1 camera, 2 PC.
    public func priority() throws -> Int { try get("GetPriorityMode") { fx_get_priority_mode($0, $1) } }
    public func setPriority(_ mode: Int) throws { try call("SetPriorityMode") { fx_set_priority_mode($0, mode) } }
    /// 1 RAW+JPEG, 2 RAW, 3 JPEG, 4 off (card only).
    public func setMediaRecord(_ mode: Int) throws { try call("SetMediaRecord") { fx_set_media_record($0, mode) } }

    // MARK: Exposure — cap lists are what the camera accepts right now

    private func list(_ what: String, _ fill: (UnsafeMutableRawPointer?, UnsafeMutablePointer<Int>, UnsafeMutablePointer<Int>?) -> Int) throws -> [Int] {
        var n = 0
        try call(what) { fill($0, &n, nil) }
        guard n > 0 else { return [] }
        var values = [Int](repeating: 0, count: n)
        try call(what) { h in values.withUnsafeMutableBufferPointer { fill(h, &n, $0.baseAddress) } }
        return Array(values.prefix(n))
    }
    private func get(_ what: String, _ read: (UnsafeMutableRawPointer?, UnsafeMutablePointer<Int>) -> Int) throws -> Int {
        var v = 0
        try call(what) { read($0, &v) }
        return v
    }

    public func capAEMode() throws -> [Int] { try list("CapAEMode") { fx_cap_ae_mode($0, $1, $2) } }
    public func aeMode() throws -> Int { try get("GetAEMode") { fx_get_ae_mode($0, $1) } }
    public func setAEMode(_ v: Int) throws { try call("SetAEMode") { fx_set_ae_mode($0, v) } }

    public func capShutter() throws -> [Int] {
        var bulb = 0
        return try list("CapShutterSpeed") { fx_cap_shutter($0, $1, $2, &bulb) }
    }
    public func shutter() throws -> Int {
        var bulb = 0
        return try get("GetShutterSpeed") { fx_get_shutter($0, $1, &bulb) }
    }
    public func setShutter(_ v: Int) throws { try call("SetShutterSpeed") { fx_set_shutter($0, v, v == -1 ? 1 : 0) } }

    public func capISO() throws -> [Int] { try list("CapSensitivity") { fx_cap_sensitivity($0, $1, $2) } }
    public func iso() throws -> Int { try get("GetSensitivity") { fx_get_sensitivity($0, $1) } }
    public func setISO(_ v: Int) throws { try call("SetSensitivity") { fx_set_sensitivity($0, v) } }

    /// The SDK wants a zoom position even for a fixed lens. When it will not
    /// give a list, the lens's own third stops from f/4 stand in for it.
    public func capAperture() throws -> [Int] {
        var count = 0, position = 0
        var positions = [Int](repeating: 0, count: 64)
        // Under the session lock like every other call: the pump thread reads
        // the buffer at the same time, and the SDK is not safe for two at once.
        let zoom = (try? call("CapZoomPos") { h in
            guard fx_cap_zoom_pos(h, &count, nil) == 0, (1...64).contains(count) else { return -1 }
            return positions.withUnsafeMutableBufferPointer { fx_cap_zoom_pos(h, &count, $0.baseAddress) }
        }) != nil
        if zoom { position = positions[0] }
        if let list = try? list("CapAperture", { fx_cap_aperture($0, position, $1, $2) }), list.count > 1 { return list }
        return [400, 450, 500, 560, 630, 710, 800, 900, 1000, 1100, 1300, 1400, 1600, 1800, 2000, 2200]
    }
    public func aperture() throws -> Int { try get("GetAperture") { fx_get_aperture($0, $1) } }
    public func setAperture(_ v: Int) throws { try call("SetAperture") { fx_set_aperture($0, v) } }

    public func capEV() throws -> [Int] { try list("CapExposureBias") { fx_cap_exposure_bias($0, $1, $2) } }
    public func ev() throws -> Int { try get("GetExposureBias") { fx_get_exposure_bias($0, $1) } }
    public func setEV(_ v: Int) throws { try call("SetExposureBias") { fx_set_exposure_bias($0, v) } }

    public func capWB() throws -> [Int] { try list("CapWBMode") { fx_cap_wb($0, $1, $2) } }
    public func wb() throws -> Int { try get("GetWBMode") { fx_get_wb($0, $1) } }
    public func setWB(_ v: Int) throws { try call("SetWBMode") { fx_set_wb($0, v) } }

    public func capDynamicRange() throws -> [Int] { try list("CapDynamicRange") { fx_cap_dynamic_range($0, $1, $2) } }
    public func dynamicRange() throws -> Int { try get("GetDynamicRange") { fx_get_dynamic_range($0, $1) } }
    public func setDynamicRange(_ v: Int) throws { try call("SetDynamicRange") { fx_set_dynamic_range($0, v) } }

    /// Moves the AF frame: h and v in -3…3 (right and up are positive), size 1…5.
    /// How far the AF frame can go, which depends on the crop in force.
    public func focusAreaLimits() -> (h: ClosedRange<Int>, v: ClosedRange<Int>, size: ClosedRange<Int>)? {
        var lo = [0, 0, 0], hi = [0, 0, 0]
        guard (try? call("CapFocusArea") { fx_cap_focus_area($0, 1, &lo, &hi) }) != nil,
              lo[0] <= hi[0], lo[1] <= hi[1], lo[2] <= hi[2] else { return nil }
        return (lo[0]...hi[0], lo[1]...hi[1], lo[2]...hi[2])
    }

    public func setFocusArea(h: Int, v: Int, size: Int) throws {
        try call("SetFocusArea") { fx_set_focus_area($0, 1, h, v, size) }   // 1 = camera level
    }

    // MARK: Generic API codes (model-dependent functions, e.g. film simulation)

    public func setProp(_ apiCode: Int) throws { try call(String(format: "SetProp 0x%04X", apiCode)) { fx_set_prop0($0, apiCode) } }
    public func setProp(_ apiCode: Int, _ value: Int) throws { try call(String(format: "SetProp 0x%04X", apiCode)) { fx_set_prop1($0, apiCode, value) } }
    public func getProp(_ apiCode: Int) throws -> Int { try get(String(format: "GetProp 0x%04X", apiCode)) { fx_get_prop1($0, apiCode, $1) } }
    public func capProp(_ apiCode: Int) throws -> [Int] { try list(String(format: "CapProp 0x%04X", apiCode)) { fx_cap_prop2($0, apiCode, $1, $2) } }

    // MARK: Liveview and images

    /// Quality fine, size L (1280), mode 1, then start.
    public func startLiveView() throws {
        try? setProp(0x332F, 1)
        try setProp(0x3301)
    }
    public func stopLiveView() throws { try setProp(0x3302) }

    public struct ImageInfo: Sendable {
        public let kind: ImageKind
        public let name: String
        public let size: Int
        public let previewSize: Int
        public let width: Int
        public let height: Int
    }

    /// What is at the top of the camera's buffer, without reading it.
    public func peekImage() throws -> ImageInfo? {
        var i = FXImageInformation()
        try call("ReadImageInfo") { fx_read_image_info($0, &i) }
        guard i.lFormat & 0xFF != 5, i.lDataSize > 0 else { return nil }   // 5 = none
        let name = withUnsafeBytes(of: i.strInternalName) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return ImageInfo(kind: ImageKind(format: i.lFormat), name: name, size: i.lDataSize,
                         previewSize: i.lPreviewSize, width: i.lImagePixWidth, height: i.lImagePixHeight)
    }

    /// Reads the image at the top of the buffer and removes it. Blocks every
    /// other SDK call until the whole file has arrived.
    public func readImage(size: Int) throws -> Data {
        var data = Data(count: size)
        try call("ReadImage") { h in
            data.withUnsafeMutableBytes { fx_read_image(h, $0.bindMemory(to: UInt8.self).baseAddress, UInt(size)) }
        }
        return data
    }

    /// Low-resolution JPEG of the top image; the image stays in the buffer.
    public func readPreview(size: Int) throws -> Data {
        var data = Data(count: size)
        try call("ReadPreview") { h in
            data.withUnsafeMutableBytes { fx_read_preview(h, $0.bindMemory(to: UInt8.self).baseAddress, UInt(size)) }
        }
        return data
    }

    /// Next image waiting in the camera's buffer — a liveview frame or a shot.
    /// Reading consumes it; nil when the buffer is empty.
    public func nextImage() throws -> (kind: ImageKind, name: String, data: Data)? {
        guard let info = try peekImage() else { return nil }
        return (info.kind, info.name, try readImage(size: info.size))
    }

    /// Frames waiting in the camera's in-memory buffer.
    public func bufferedFrames() throws -> Int {
        var shot = 0, total = 0
        try call("GetBufferCapacity") { fx_get_buffer_capacity($0, &shot, &total) }
        return shot
    }

    public func mediaRecord() throws -> Int { try get("GetMediaRecord") { fx_get_media_record($0, $1) } }

    /// Body battery as 0-100, nil when the camera reports something else.
    /// The body battery's level code (SDK manual p. 483, SDK_POWERCAPACITY_*):
    /// 0xFF on DC power, 0x0D charging, 0x0E charged, 0x0F charging error.
    public func batteryLevel() -> Int? {
        var out = [Int](repeating: -1, count: 8)
        guard (try? call("CheckBatteryInfo") { h in out.withUnsafeMutableBufferPointer { fx_get_battery(h, $0.baseAddress) } }) != nil else { return nil }
        return out[0] >= 0 ? out[0] : nil
    }

    public func batteryPercent() -> Int? {
        var out = [Int](repeating: -1, count: 8)
        guard (try? call("CheckBatteryInfo") { h in out.withUnsafeMutableBufferPointer { fx_get_battery(h, $0.baseAddress) } }) != nil else { return nil }
        // Levels first, then ratios: index 3 is the body battery's percentage.
        return (0...100).contains(out[3]) ? out[3] : nil
    }

    /// Everything the status bar and focus control are built from, unprocessed.
    public func rawStatus() -> String {
        var battery = [Int](repeating: -1, count: 8)
        let b = battery.withUnsafeMutableBufferPointer { p in handle.map { fx_get_battery($0, p.baseAddress) } ?? -9 }
        var lines = ["battery rc \(b) \(battery)"]
        for slot in 1...3 {
            var blank = -1, sectors = -1, size = -1, card = -1
            let r = handle.map { fx_get_media_capacity($0, slot, &blank, &sectors, &size, &card) } ?? -9
            lines.append("slot \(slot) rc \(r) blank \(blank) sectors \(sectors) size \(size) card \(card) status \(mediaStatus(slot: slot).map(String.init) ?? "-")")
        }
        var cap = FXFocusPosCap()
        let c = handle.map { fx_get_focus_cap($0, &cap) } ?? -9
        lines.append("focus cap rc \(c) \(cap)")
        lines.append("focus position \((try? focusPosition()).map(String.init) ?? "-")")
        return lines.joined(separator: "\n")
    }

    public func mediaStatus(slot: Int) -> Int? {
        var v = 0
        return (try? call("GetMediaStatus") { fx_get_prop2($0, 0x4070, slot, &v) }) != nil ? v : nil
    }

    /// Space left on the card. In tether mode the frame count reads 0, so the
    /// free sectors are what tells.
    public func cardSpace() -> String? {
        var blank = 0, sectors = 0, size = 0, card = 0
        guard (try? call("GetMediaCapacity") { fx_get_media_capacity($0, 1, &blank, &sectors, &size, &card) }) != nil else { return nil }
        if blank > 0 { return "\(blank) shots" }
        guard sectors > 0, size > 0 else { return nil }
        return String(format: "%.1f GB", Double(sectors) * Double(size) / 1_000_000_000)
    }

    /// 1 searching, 2 focused, 3 failed, 4 idle.
    public func afStatus() -> Int? { try? getProp(0x220A) }
    /// One face or eye the camera sees, as fractions of the picture.
    public struct Face: Equatable, Sendable {
        public let x, y, width, height: Double
        public let isEye: Bool
        public let isSelected: Bool
        public init(x: Double, y: Double, width: Double, height: Double, isEye: Bool, isSelected: Bool) {
            self.x = x; self.y = y; self.width = width; self.height = height
            self.isEye = isEye; self.isSelected = isSelected
        }
    }

    public func faces() -> [Face] {
        var frames = [FXFaceFrame](repeating: FXFaceFrame(), count: 64)
        var count = 16
        guard (try? call("GetDetectedFaceFrame") { h in
            frames.withUnsafeMutableBufferPointer { fx_get_face_frames(h, &count, $0.baseAddress) }
        }) != nil else { return [] }
        return frames.prefix(max(0, min(count, 64))).filter { $0.lDisp != 0 }.map {
            Face(x: Double($0.lX) / 1024, y: Double($0.lY) / 1024,
                 width: Double($0.lLength_H) / 1024, height: Double($0.lLength_V) / 1024,
                 isEye: $0.lType == 2 || $0.lType == 3, isSelected: $0.lSelected != 0)
        }
    }

    /// Focus lens travel: infinity end, near end, and the smallest move.
    public func focusRange() -> (infinity: Int, near: Int, step: Int)? {
        var cap = FXFocusPosCap()
        guard (try? call("CapFocusPos") { fx_get_focus_cap($0, &cap) }) != nil,
              cap.lPlsINF != cap.lPlsMOD else { return nil }     // all zero outside manual focus
        return (cap.lPlsINF, cap.lPlsMOD, max(1, cap.lMinStep))
    }
    /// Where focus sits and what is sharp, on a scale from the nearest focus
    /// (0) to infinity (1). The SDK gives no distance in metres for this.
    public struct FocusScale: Equatable, Sendable {
        public let current, near, far: Double
        public init(current: Double, near: Double, far: Double) {
            self.current = current; self.near = near; self.far = far
        }
    }
    public func focusScale() -> FocusScale? {
        var out = [Int](repeating: 0, count: 6)
        guard (try? call("GetFocusLimiterIndicator") { h in out.withUnsafeMutableBufferPointer { fx_get_focus_indicator(h, $0.baseAddress) } }) != nil else { return nil }
        guard (0...1024).contains(out[0]) else { return nil }
        return FocusScale(current: Double(out[0]) / 1024, near: Double(out[1]) / 1024, far: Double(out[2]) / 1024)
    }

    /// The model module's own pulse-to-distance conversion (SDK_FocusPosToDistance,
    /// exported but in no API table, no camera handle). Returns the numerator and
    /// denominator it reports for a focus pulse, or nil when unavailable.
    public static func focusDistance(pulse: Int, zoom: Int = 0) -> (num: Int, den: Int, rc: Int)? {
        var num = 0, den = 0
        let rc = fx_focus_distance(pulse, zoom, &num, &den)
        return rc == -2 ? nil : (num, den, rc)
    }

    /// Where custom white balance measures (CUSTOM 1-3, WB codes 0x8008...):
    /// x, y, size and mode (1 liveview, 2 playback). Undocumented ranges.
    public func customWBArea(wbMode: Int) -> [Int]? {
        var out = [0, 0, 0, 0]
        guard (try? call("GetCustomWBArea") { h in out.withUnsafeMutableBufferPointer { fx_custom_wb_area_get(h, wbMode, $0.baseAddress) } }) != nil else { return nil }
        return out
    }
    public func setCustomWBArea(wbMode: Int, x: Int, y: Int, size: Int, mode: Int) throws {
        try whenReady { try call("SetCustomWBArea") { fx_custom_wb_area_set($0, wbMode, x, y, size, mode) } }
    }

    /// SELECT FOLDER: the current folder's suffix and number for a category.
    public func folderName(category: Int) -> (name: String, number: Int)? {
        var name = [CChar](repeating: 0, count: 64); var number = 0
        guard (try? call("GetFoldernameSuffix") { fx_folder_name_get($0, category, &name, &number) }) != nil else { return nil }
        return (String(cString: name), number)
    }
    public func setFolderName(category: Int, name: String, number: Int) throws {
        try whenReady { try call("SetFoldernameSuffix") { fx_folder_name_set($0, category, String(name.prefix(5)), number) } }
    }
    public struct Folder: Sendable { public let suffix: String; public let number, maxFrame, status: Int }
    /// The folders on the card (SDK_FOLDER_INFO, packed 30 bytes each).
    public func folders(priority: Int = 0) -> (current: Int, list: [Folder])? {
        var count = 0, current = 0
        var raw = [UInt8](repeating: 0, count: 1 << 20)
        guard (try? call("GetFoldernameList") { h in raw.withUnsafeMutableBufferPointer { fx_folder_list(h, &count, &current, priority, $0.baseAddress, $0.count) } }) != nil else { return nil }
        let n = max(0, min(count, (1 << 20) / 30))
        let list: [Folder] = (0..<n).map { i in
            let o = i * 30
            let suffix = String(decoding: raw[o..<o + 6].prefix { $0 != 0 }, as: UTF8.self)
            func long(_ at: Int) -> Int { raw[at..<at + 8].enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) } }
            return Folder(suffix: suffix, number: long(o + 6), maxFrame: long(o + 14), status: long(o + 22))
        }
        return (current, list)
    }

    public func focusPosition() throws -> Int { try getProp(0x2208) }
    public func setFocusPosition(_ v: Int) throws { try setProp(0x2207, v) }

    /// The AF frame as SetFocusArea takes it: -3..3 each way.
    /// The camera's own histogram (GetHistogramData 0x3555): luminance, red,
    /// green and blue, as many bins as the camera gives. Nil when it refuses.
    public func histogram() -> (lum: [Int], r: [Int], g: [Int], b: [Int])? {
        let cap = 1024
        var n = 0
        var lum = [Int](repeating: 0, count: cap), r = lum, g = lum, b = lum
        guard (try? call("GetHistogramData") { h in
            lum.withUnsafeMutableBufferPointer { l in r.withUnsafeMutableBufferPointer { rr in
                g.withUnsafeMutableBufferPointer { gg in b.withUnsafeMutableBufferPointer { bb in
                    fx_histogram(h, &n, l.baseAddress, rr.baseAddress, gg.baseAddress, bb.baseAddress, cap)
                } } } }
        }) != nil, n > 0 else { return nil }
        let k = min(n, cap)
        return (Array(lum.prefix(k)), Array(r.prefix(k)), Array(g.prefix(k)), Array(b.prefix(k)))
    }

    /// The camera's metered exposure (SDK_GetPhotometryLevel, module only, no
    /// API code) for a metering mode: what the indicator in M shows.
    public func photometryLevel(mode: Int) -> Int? {
        var v = 0
        guard (try? call("GetPhotometryLevel") { h in fx_photometry_level(h, mode, &v) }) != nil else { return nil }
        return v
    }

    public func focusArea() -> (h: Int, v: Int)? { focusAreaWithSize().map { ($0.h, $0.v) } }
    /// The size field means different things by AF mode (SDK manual pp. 241-245,
    /// tables printed as images): single 1 to 6, zone 17 to 20 (3x3, 5x3, 5x5,
    /// 7x7), wide 0, tracking 3. A move keeps whatever the camera has.
    public func focusAreaWithSize() -> (h: Int, v: Int, size: Int)? {
        var out = [0, 0, 0]
        guard (try? call("GetFocusArea") { h in out.withUnsafeMutableBufferPointer { fx_get_focus_area(h, 1, $0.baseAddress) } }) != nil else { return nil }
        return (out[0], out[1], out[2])
    }

    public func shutterCount() -> Int? {
        var front = 0, total = 0, exchange = 0
        guard (try? call("GetShutterCountEx") { fx_get_shutter_count($0, &front, &total, &exchange) }) != nil else { return nil }
        return total > 0 ? total : front
    }

    /// Card in slot 1, as SDK_MEDIASTATUS.
    public func mediaStatus() -> Int? {
        var v = 0
        return (try? call("GetMediaStatus") { fx_get_prop2($0, 0x4070, 1, &v) }) != nil ? v : nil
    }

    /// Turns auto power off off, so the camera cannot sleep out of a session.
    /// Returns the value it had, nil when the camera has no such setting.
    public func holdAwake() -> Int? {
        guard let current = try? getProp(0x411C), (try? capProp(0x411A))?.contains(3) == true else { return nil }
        if current != 3 { try? setProp(0x411B, 3) }
        return current
    }
    public func restoreAutoPowerOff(_ value: Int) throws { try whenReady { try setProp(0x411B, value) } }

    public func capMetering() throws -> [Int] { try list("CapMeteringMode") { fx_cap_metering($0, $1, $2) } }
    public func metering() throws -> Int { try get("GetMeteringMode") { fx_get_metering($0, $1) } }
    public func setMetering(_ v: Int) throws { try call("SetMeteringMode") { fx_set_metering($0, v) } }
    public func capDrive() throws -> [Int] { try list("CapDriveMode") { fx_cap_drive($0, $1, $2) } }
    public func drive() throws -> Int { try get("GetDriveMode") { fx_get_drive($0, $1) } }
    public func setDrive(_ v: Int) throws { try call("SetDriveMode") { fx_set_drive($0, v) } }
    public func capKelvin() throws -> [Int] { try list("CapWBColorTemp") { fx_cap_kelvin($0, $1, $2) } }
    public func kelvin() throws -> Int { try get("GetWBColorTemp") { fx_get_kelvin($0, $1) } }
    public func setKelvin(_ v: Int) throws { try call("SetWBColorTemp") { fx_set_kelvin($0, v) } }

    public func setComment(_ text: String) throws { try call("SetComment") { fx_set_comment($0, text) } }
    public func powerOff() throws { try call("PowerOFF") { fx_power_off($0) } }
    /// Erases the card in slot 1.
    public func formatCard() throws { try setProp2Public(0x4064, 1) }
    /// Restores a menu's defaults: 1 shooting, 2 setup.
    public func resetSettings(menu: Int) throws { try setProp(0x4020, menu) }
    private func setProp2Public(_ code: Int, _ value: Int) throws { try setProp(code, value) }

    public func isLiveViewOn() -> Bool? { (try? getProp(0x332D)).map { $0 == 1 } }

    public func setClock(to date: Date) throws {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        try call("SetDateTime") { fx_set_date_time($0, c.year ?? 2026, c.month ?? 1, c.day ?? 1, c.hour ?? 0, c.minute ?? 0, c.second ?? 0) }
    }
    public func setArtist(_ text: String) throws { try call("SetArtist") { fx_set_artist($0, text) } }
    public func setCopyright(_ text: String) throws { try call("SetCopyright") { fx_set_copyright($0, text, "") } }
    /// The four letters that start sRGB file names on the card.
    public func setFilenamePrefix(_ text: String) throws { try call("SetFilenamePrefix") { fx_set_filename_prefix($0, 1, text) } }

    /// White balance shift for the current mode: red and blue.
    fileprivate func wbTuneRange() throws -> (r: [Int], b: [Int]) {
        let mode = try wb()
        var rMin = 0, bMin = 0, rMax = 0, bMax = 0
        try call("CapWhiteBalanceTune") { fx_cap_wb_tune($0, mode, &rMin, &bMin, &rMax, &bMax) }
        guard rMin <= rMax, bMin <= bMax else { return ([], []) }
        return (Array(rMin...rMax), Array(bMin...bMax))
    }
    fileprivate func wbTune() throws -> (r: Int, b: Int) {
        let mode = try wb()
        var r = 0, b = 0
        try call("GetWhiteBalanceTune") { fx_get_wb_tune($0, mode, &r, &b) }
        return (r, b)
    }
    fileprivate func setWBTune(r: Int, b: Int) throws {
        let mode = try wb()
        try call("SetWhiteBalanceTune") { fx_set_wb_tune($0, mode, r, b) }
    }

    /// Monochrome tint, only meaningful on a black and white film simulation.
    fileprivate func monoRange() throws -> (warm: [Int], green: [Int]) {
        var a = 0, b = 0
        try call("CapMonochromaticColor") { fx_cap_mono($0, &a, nil, &b, nil) }
        var warm = [Int](repeating: 0, count: max(a, 0)), green = [Int](repeating: 0, count: max(b, 0))
        try call("CapMonochromaticColor") { h in
            warm.withUnsafeMutableBufferPointer { w in
                green.withUnsafeMutableBufferPointer { g in fx_cap_mono(h, &a, w.baseAddress, &b, g.baseAddress) }
            }
        }
        return (warm, green)
    }
    fileprivate func mono() throws -> (warm: Int, green: Int) {
        var w = 0, g = 0
        try call("GetMonochromaticColor") { fx_get_mono($0, &w, &g) }
        return (w, g)
    }
    fileprivate func setMono(warm: Int, green: Int) throws {
        try call("SetMonochromaticColor") { fx_set_mono($0, warm, green) }
    }

    /// A camera finishing a shot or an AF cycle refuses writes for a moment
    /// (0x2019 and 0xA002 on the wire). Only a refusal that outlasts that counts.
    public func whenReady(_ body: () throws -> Void) throws {
        var last: Error?
        for attempt in 0..<8 {
            do { return try body() } catch {
                last = error
                if let failure = error as? FujiXSDK.Failure, failure.isCommunication { throw error }
                if attempt < 7 { usleep(250_000) }
            }
        }
        if let last { throw last }
    }

    public func whenReadyValue<T>(_ body: () throws -> T) throws -> T {
        var result: T?
        try whenReady { result = try body() }
        return result!
    }

    fileprivate func capProp3(_ code: Int, _ first: Int) throws -> [Int] {
        var count = 0
        try call("CapProp") { fx_cap_prop3($0, code, first, &count, nil) }
        guard count > 0 else { return [] }
        var values = [Int](repeating: 0, count: count)
        try call("CapProp") { h in values.withUnsafeMutableBufferPointer { fx_cap_prop3(h, code, first, &count, $0.baseAddress) } }
        return values
    }
    public func getProp2(_ code: Int, _ first: Int) throws -> Int {
        var v = 0
        try call("GetProp") { fx_get_prop2($0, code, first, &v) }
        return v
    }
    public func setProp2(_ code: Int, _ first: Int, _ v: Int) throws {
        try call("SetProp") { fx_set_prop2($0, code, first, v) }
    }

    /// Drops the next waiting image without reading it.
    public func discardImage() throws { try call("DeleteImage") { fx_delete_image($0) } }

    /// Half press (S1) on or off. Returns the AF status the SDK reports.
    @discardableResult
    public func halfPress(_ on: Bool) throws -> Int {
        var opt = 0, af = 0
        try call("ReleaseEx S1") { fx_release_ex($0, on ? 0x0001_0000 : 0x1, &opt, &af) }
        return af
    }

    /// Full press: S1 on, S2 on, S2 off, S1 off. Returns the AF status the SDK reports.
    @discardableResult
    public func release() throws -> Int {
        var opt = 0, af = 0
        try call("ReleaseEx") { fx_release_ex($0, 0x0001_0000 | 0x0002_0000 | 0x2 | 0x1, &opt, &af) }
        return af
    }

    // MARK: Movie

    /// XSDK_MODE: below 0x100 still, 0x100 and up movie.
    /// The GFX100RF answers GetMode and SetMode with UNSUPPORTED: there movie
    /// is a drive mode (MOVIE, 8), offered only in camera priority, and PC
    /// priority is refused (COMBINATION) while it is set. Read from the drive
    /// then, 0x101 for movie and 0x1 for still.
    public func mode() -> Int? {
        var v = 0
        if (try? call("GetMode") { fx_get_mode($0, &v) }) != nil { return v }
        guard let d = try? drive() else { return nil }
        return d == XSDKCamera.movieDrive ? 0x101 : 0x1
    }
    public static let movieDrive = 8
    /// The priority to return to after movie: the app's choice, 2 by default.
    public var preferredPriority = 2
    /// The still drive mode to go back to after movie.
    private var stillDrive = 4
    public func readMode() throws -> Int {
        var v = 0
        try call("GetMode") { fx_get_mode($0, &v) }
        return v
    }
    public func modes() -> [Int] { (try? list("CapMode") { fx_cap_mode($0, $1, $2) }) ?? [] }
    public func setMode(_ mode: Int) throws {
        try whenReady {
            do { try call("SetMode") { fx_set_mode($0, mode) } }
            catch let f as FujiXSDK.Failure where f.errCode == 0x1005 || f.errCode == 0x1013 {
                if mode >= 0x100 {
                    if let d = try? drive(), d != XSDKCamera.movieDrive { stillDrive = d }
                    try setPriority(1)
                    try setDrive(XSDKCamera.movieDrive)
                } else {
                    try setDrive(stillDrive)
                    try setPriority(preferredPriority)
                }
            }
        }
    }

    public enum Recording: Sendable { case unavailable, standby, recording, storing }
    public func recording() -> Recording? {
        var v = 0
        guard (try? call("GetRecordingStatus") { fx_rec_status($0, &v) }) != nil else { return nil }
        if v & 0x4 != 0 { return .recording }
        if v & 0x8 != 0 { return .storing }
        if v & 0x2 != 0 { return .standby }
        return .unavailable
    }
    /// The names of custom banks C1 to C7 (EDIT/SAVE CUSTOM SETTING). In no
    /// SDK header; the movie twins are in the manual (4.2.17.115).
    public func customName(_ slot: Int) -> String? {
        // The SDK clears far more than the 254-character name before reading it
        // (getDevicePropValue memsets its full property buffer): 256 bytes here
        // overran the heap and crashed the app later. Give it 64 KB.
        var text = [CChar](repeating: 0, count: 65536)
        guard (try? call("GetCustomName") { fx_custom_name_get($0, slot, &text) }) != nil else { return nil }
        return String(cString: text)
    }
    public func setCustomName(_ slot: Int, _ name: String) throws {
        try whenReady { try call("SetCustomName") { fx_custom_name_set($0, slot, String(name.prefix(254))) } }
    }

    /// ISO AUTO 1 to 3: base sensitivity, ceiling, slowest shutter. The struct
    /// is in GFX100RF.h; the codes are not.
    public func isoAuto(_ n: Int) -> (base: Int, max: Int, minShutter: Int)? {
        var out = [0, 0, 0]
        guard (try? call("GetISOAutoSetting") { h in out.withUnsafeMutableBufferPointer { fx_isoauto_get(h, n, $0.baseAddress) } }) != nil else { return nil }
        return (out[0], out[1], out[2])
    }
    public func setISOAuto(_ n: Int, base: Int, max: Int, minShutter: Int) throws {
        try whenReady { try call("SetISOAutoSetting") { fx_isoauto_set($0, n, base, max, minShutter) } }
    }

    /// LOCK > FUNCTION SELECTION: which controls SELECTED FUNCTION locks, as
    /// three bitmaps. The options are every bit the body offers in each.
    public func lockCategoryOptions() -> [[Int]] {
        var n = [0, 0, 0]
        guard (try? call("CapFunctionLockCategory") { h in n.withUnsafeMutableBufferPointer { fx_lockcat_cap(h, $0.baseAddress, nil, nil, nil) } }) != nil,
              n.allSatisfy({ (0...64).contains($0) }) else { return [[], [], []] }
        // Room well past the counts: the SDK fills fixed-size lists, as it overran
        // the custom-name buffer.
        var a = [Int](repeating: 0, count: 4096), b = [Int](repeating: 0, count: 4096), c = [Int](repeating: 0, count: 4096)
        _ = try? call("CapFunctionLockCategory") { h in
            n.withUnsafeMutableBufferPointer { np in a.withUnsafeMutableBufferPointer { ap in b.withUnsafeMutableBufferPointer { bp in
                c.withUnsafeMutableBufferPointer { cp in fx_lockcat_cap(h, np.baseAddress, ap.baseAddress, bp.baseAddress, cp.baseAddress) } } } }
        }
        return [Array(a.prefix(n[0])), Array(b.prefix(n[1])), Array(c.prefix(n[2]))]
    }
    public func lockCategories() throws -> [Int] {
        var out = [0, 0, 0]
        try call("GetFunctionLockCategory") { h in out.withUnsafeMutableBufferPointer { fx_lockcat_get(h, $0.baseAddress) } }
        return out
    }
    public func setLockCategories(_ v: [Int]) throws {
        try whenReady { try call("SetFunctionLockCategory") { fx_lockcat_set($0, v[0], v[1], v[2]) } }
    }

    /// Reads any code of the model's API table, shaped by its parameter string
    /// from `XSDK_APICode2APIInfo` (G or C, then l in, p out, s text, * block).
    /// Reading only: S and A codes are refused here. `inputs` fill the l slots.
    public func probe(code: Int, sig: String, inputs: [Int] = []) throws -> [String] {
        guard let kind = sig.first, kind == "G" || kind == "C" else {
            throw FujiXSDK.Failure(what: "probe: reading only", apiCode: code, errCode: 0)
        }
        let slots = Array(sig.dropFirst())
        var buffers: [UnsafeMutableRawPointer] = []
        defer { buffers.forEach { $0.deallocate() } }
        var args: [Int] = []
        var nextInput = 0
        for c in slots {
            if c == "l" {
                args.append(nextInput < inputs.count ? inputs[nextInput] : 1)
                nextInput += 1
            } else {
                let size = c == "p" ? 8 : 4096
                let b = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
                b.initializeMemory(as: UInt8.self, repeating: 0, count: size)
                buffers.append(b)
                args.append(Int(bitPattern: b))
            }
        }
        try call(String(format: "probe 0x%04X", code)) { h in
            args.withUnsafeMutableBufferPointer { a in fx_prop_any(kind == "C" ? 2 : 1, h, code, slots.count, a.baseAddress) }
        }
        var out: [String] = []
        var b = 0
        for c in slots where c != "l" {
            let p = buffers[b]; b += 1
            switch c {
            case "p": out.append("\(p.load(as: Int.self))")
            case "s": out.append("\"" + String(cString: p.assumingMemoryBound(to: CChar.self)) + "\"")
            default:
                let longs = (0..<32).map { p.load(fromByteOffset: $0 * 8, as: Int.self) }
                let used = (longs.lastIndex { $0 != 0 } ?? -1) + 1
                out.append("[" + longs.prefix(max(used, 1)).map { String($0) }.joined(separator: ",") + "]")
            }
        }
        return out
    }

    /// The camera's own PTP property: its type, the values it offers, and the
    /// value now. Nil where the camera does not have it.
    public func ptpProperty(_ code: Int) -> (type: Int, form: Int, options: [Int], value: Int?)? {
        guard let p = ptpPropertyFull(code) else { return nil }
        return (p.type, p.form, p.options, p.value)
    }

    /// The same, with a string where the camera answers one (the SDK's trace
    /// prints `*pValue=%s` for those). Read into 1 KB, not into one integer.
    /// The type is the SDK's eDataType; 0xFFFF as PTP's string is a guess.
    public func ptpPropertyFull(_ code: Int) -> (type: Int, form: Int, options: [Int], value: Int?, text: String?)? {
        var type = 0, form = 0, count = 0
        guard (try? call("GetPropertyCaps") { fx_ptp_caps($0, code, &type, &form, &count, nil) }) != nil else { return nil }
        var options = [Int](repeating: 0, count: max(4096, min(count, 65536)))
        if !options.isEmpty {
            _ = try? call("GetPropertyCaps") { h in options.withUnsafeMutableBufferPointer { fx_ptp_caps(h, code, &type, &form, &count, $0.baseAddress) } }
        }
        var buffer = [UInt8](repeating: 0, count: 65536)  // getDevicePropValue memsets past small buffers
        let got = (try? call("GetPropertyValue") { h in buffer.withUnsafeMutableBytes { fx_ptp_get(h, code, type, $0.baseAddress) } }) != nil
        guard got else { return (type, form, Array(options.prefix(max(0, min(count, options.count)))), nil, nil) }
        let value = buffer.withUnsafeBytes { $0.load(as: Int.self) }
        var text: String? = nil
        if type == 0xFFFF {
            text = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        }
        return (type, form, Array(options.prefix(max(0, min(count, options.count)))), value, text)
    }

    /// The raw bytes a PTP property reads as (up to 1 KB), for lists such as
    /// D212, the properties that changed: u16 count, then (u16 code, u32 value).
    public func ptpBytes(_ code: Int, type: Int) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: 65536)  // getDevicePropValue memsets past small buffers
        let got = (try? call("GetPropertyValue") { h in buffer.withUnsafeMutableBytes { fx_ptp_get(h, code, type, $0.baseAddress) } }) != nil
        return got ? buffer : nil
    }

    /// D212 read as a change list, where the camera answers it that way.
    public static func changeList(_ bytes: [UInt8]) -> [(code: Int, value: Int)]? {
        guard bytes.count >= 2 else { return nil }
        let count = Int(bytes[0]) | Int(bytes[1]) << 8
        guard count <= (bytes.count - 2) / 6 else { return nil }
        return (0..<count).map { i in
            let o = 2 + i * 6
            let code = Int(bytes[o]) | Int(bytes[o + 1]) << 8
            let value = Int(bytes[o + 2]) | Int(bytes[o + 3]) << 8 | Int(bytes[o + 4]) << 16 | Int(bytes[o + 5]) << 24
            return (code, value)
        }
    }

    /// Writes a camera PTP property by code. Integers only. Followed at once by
    /// a read of the same property: libfuji's notes say a GetDevicePropValue
    /// must come after each SetDevicePropValue (and that with a menu open the
    /// set answers DeviceBusy). Returns what the camera reads back.
    @discardableResult
    public func setPTPProperty(_ code: Int, type: Int, to value: Int) throws -> [UInt8]? {
        var v = value
        try call(String(format: "SetPropertyValue 0x%04X", code)) { fx_ptp_set($0, code, type, &v) }
        return ptpBytes(code, type: type)
    }

    /// Any ReleaseEx mode, for probing from the command line. Returns AF status.
    public func releaseRaw(_ mode: Int) throws -> Int {
        var opt = 0, af = 2
        try call(String(format: "ReleaseEx 0x%X", mode)) { fx_release_ex($0, mode, &opt, &af) }
        return af
    }
    /// REC through ReleaseEx 0x40000 / 0x4. The GFX100RF in its MOVIE drive
    /// mode lists neither and answers COMBINATION; there a full shutter press
    /// (S1 and S2 on, then off) starts recording and the next one stops it,
    /// as the button on the body does.
    public func startRecording() throws { try recordPress(start: true) }
    public func stopRecording() throws { try recordPress(start: false) }
    private func recordPress(start: Bool) throws {
        var opt = 0, af = 2
        do {
            try call(start ? "ReleaseEx REC start" : "ReleaseEx REC stop") { fx_release_ex($0, start ? 0x0004_0000 : 0x4, &opt, &af) }
        } catch let f as FujiXSDK.Failure where f.errCode == 0x2003 || f.errCode == 0x1005 {
            try call("ReleaseEx S1 S2 on") { fx_release_ex($0, 0x0001_0000 | 0x0002_0000, &opt, &af) }
            usleep(300_000)
            try call("ReleaseEx S2 S1 off") { fx_release_ex($0, 0x3, &opt, &af) }
        }
    }
    /// GetMovieRecordingTime 0x3639 or GetMovieRemainingTime 0x363A, in seconds.
    public func movieTime(_ code: Int) -> Int? {
        var h = 0, m = 0, sec = 0
        guard (try? call("GetMovieTime") { fx_get_hms($0, code, &h, &m, &sec) }) != nil else { return nil }
        return h * 3600 + m * 60 + sec
    }

    fileprivate func movieGet(_ name: String) throws -> Int {
        var v = 0
        try call("Get" + name) { fx_movie_get_l("XSDK_Get" + name, $0, &v) }
        return v
    }
    fileprivate func movieSet(_ name: String, _ v: Int) throws { try call("Set" + name) { fx_movie_set_l("XSDK_Set" + name, $0, v) } }
    fileprivate func movieCap(_ name: String) throws -> [Int] {
        try list("Cap" + name) { h, n, l in fx_movie_cap_l("XSDK_Cap" + name, h, n, l) }
    }
    fileprivate func movieShutter() throws -> Int {
        var v: Int64 = 0
        try call("GetMovieShutterSpeed") { fx_movie_get_shutter($0, &v) }
        return Int(v)
    }
    fileprivate func setMovieShutter(_ v: Int) throws { try call("SetMovieShutterSpeed") { fx_movie_set_shutter($0, Int64(v)) } }
    fileprivate func capMovieShutter() throws -> [Int] {
        var n = 0
        try call("CapMovieShutterSpeed") { fx_movie_cap_shutter($0, &n, nil) }
        var values = [Int64](repeating: 0, count: max(0, n))
        try call("CapMovieShutterSpeed") { fx_movie_cap_shutter($0, &n, &values) }
        return values.prefix(n).map(Int.init)
    }

    // MARK: Documented extras

    /// The lens driven continuously until `stopFocusDrive`; speed 1 (slowest) to 8.
    public func startFocusDrive(nearer: Bool, speed: Int) throws {
        try call("SetFocusOperation") { fx_focus_drive($0, 1, nearer ? 0 : 1, min(8, max(1, speed)) * 10) }
    }
    public func stopFocusDrive() throws {
        try call("SetFocusOperation stop") { fx_focus_drive($0, 2, 0, 10) }
    }

    /// The lens's current position becomes end A or B of the custom focus limiter.
    public func setLimiterEnd(_ a: Bool) throws {
        try whenReady { try call("SetFocusLimiterPos") { fx_limiter_end($0, a ? 1 : 2, 2) } }
    }

    public func writeDeviceName(_ name: String) throws {
        try call("WriteDeviceName") { fx_write_name($0, String(name.prefix(31))) }
    }

    /// Lines on the camera's own screen, in 1024ths across and down; colour
    /// 0 black, 1 blue, 2 green, 3 cyan, 4 red, 5 violet, 6 yellow, 7 white.
    public func setFrameGrid(horizontal: [Int], vertical: [Int], width: Int, color: Int, alpha: Int) throws {
        var info = [Int](repeating: 0, count: 14)
        for (i, v) in horizontal.prefix(4).enumerated() { info[i] = v }
        for (i, v) in vertical.prefix(4).enumerated() { info[5 + i] = v }
        info[10] = width; info[11] = width; info[12] = color; info[13] = alpha
        // Direction 1 is the camera level (180 follows by itself), 2 the camera
        // turned 90 (270 follows); SDK manual pp. 432-433. The app's grids are
        // symmetric, so the same lines serve both.
        try whenReady { try call("SetFrameGuideGridInfo") { h in info.withUnsafeMutableBufferPointer { fx_frame_grid(h, 1, $0.baseAddress) } } }
        try whenReady { try call("SetFrameGuideGridInfo 90") { h in info.withUnsafeMutableBufferPointer { fx_frame_grid(h, 2, $0.baseAddress) } } }
    }

    /// The see-through frame the body draws: x, y, width, height in 1024ths, and alpha.
    public func transparentFrame() -> [Int]? {
        var out = [Int](repeating: 0, count: 5)
        guard (try? call("GetTransparentFrameInfo") { h in out.withUnsafeMutableBufferPointer { fx_transparent_frame(h, $0.baseAddress) } }) != nil else { return nil }
        return out
    }

    /// Movie mode only: peak and hold blocks 0 to 20 (-1 hidden) for camera L
    /// and R, XLR 1 and 2, then the two warning blocks and mic (0) or line (1).
    public func micLevels() -> [Int]? {
        var out = [Int](repeating: -1, count: 11)
        guard (try? call("GetMicLevelIndicator") { h in out.withUnsafeMutableBufferPointer { fx_mic_level(h, $0.baseAddress) } }) != nil else { return nil }
        return out
    }

    /// Movie mode only: the current time code, HH:MM:SS:FF.
    public func timecode() -> String? {
        var h = 0, m = 0, s = 0, f = 0
        guard (try? call("GetTimeCodeCurrentValue") { fx_get_hmsf($0, 0x3810, &h, &m, &s, &f) }) != nil else { return nil }
        return String(format: "%02d:%02d:%02d:%02d", h, m, s, f)
    }

    /// Movie mode only: 1 none, 2 caution (yellow), 3 warning (red).
    public func temperatureWarning() -> Int? { try? getProp(0x4278) }

    // MARK: Undocumented, for experiments

    /// XSDK_GetChangedProperty: a count, then (apiCode, ten longs) entries.
    public func changedProperties() -> [(code: Int, values: [Int])]? {
        var buffer = [UInt8](repeating: 0, count: 2 + 200 * 48)
        guard (try? call("GetChangedProperty") { h in buffer.withUnsafeMutableBytes { fx_changed_properties(h, $0.baseAddress) } }) != nil else { return nil }
        let count = min(200, Int(buffer[0]) | Int(buffer[1]) << 8)
        return (0..<count).map { i in
            let base = 2 + i * 48
            func long(_ at: Int) -> Int {
                Int(Int64(littleEndian: buffer[at..<(at + 8)].withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }))
            }
            return (long(base), (0..<5).map { long(base + 8 + $0 * 8) })
        }
    }

    public func sendRAW(_ data: Data) throws {
        var bytes = [UInt8](data)
        try call("SendRAWFromPC") { h in fx_send_raw(h, &bytes, UInt(bytes.count)) }
    }

    public func convertRAW(quality: Int) throws { try call("ConvertRAWImage") { fx_convert_raw($0, quality) } }

    /// What the buttons can do here; the list goes to controls.log.
    public func releaseModes() -> [Int] {
        (try? list("CapReleaseEx") { fx_cap_release_ex($0, $1, $2) }) ?? []
    }

    public struct Locks: Equatable, Sendable {
        public let exposure, focus, whiteBalance, bulb: Bool
        public init(exposure: Bool, focus: Bool, whiteBalance: Bool, bulb: Bool) {
            self.exposure = exposure; self.focus = focus; self.whiteBalance = whiteBalance; self.bulb = bulb
        }
    }

    /// XSDK_RELEASE_STATUS bits.
    public func locks() -> Locks? {
        var v = 0
        guard (try? call("GetReleaseStatus") { fx_release_status($0, &v) }) != nil else { return nil }
        return Locks(exposure: v & 0x4000 != 0, focus: v & 0x8000 != 0, whiteBalance: v & 0x2000 != 0, bulb: v & 0x0400 != 0)
    }

    public enum Lock: Sendable {
        case exposure, focus, whiteBalance
        var on: Int { switch self { case .exposure: return 0x0200_0000; case .focus: return 0x0400_0000; case .whiteBalance: return 0x1000_0000 } }
        var off: Int { switch self { case .exposure: return 0x200; case .focus: return 0x400; case .whiteBalance: return 0x1000 } }
        func isSet(in locks: Locks) -> Bool {
            switch self { case .exposure: return locks.exposure; case .focus: return locks.focus; case .whiteBalance: return locks.whiteBalance }
        }
    }

    /// The buttons behave like buttons. With LOCK BUTTON on Switch, AE-L stays
    /// on after its release and only a second press clears it; AF-L clears on
    /// release. Clearing presses again if the release alone was not enough.
    public func setLock(_ lock: Lock, on: Bool) throws {
        var opt = 0, af = 0
        func send(_ mode: Int) throws { try call("ReleaseEx lock") { fx_release_ex($0, mode, &opt, &af) } }
        if on { return try send(lock.on) }
        try send(lock.off)
        usleep(150_000)
        guard let now = locks(), lock.isSet(in: now) else { return }
        try send(lock.on)
        usleep(150_000)
        try send(lock.off)
    }

    /// Shutter held down until `endBulb`; the exposure runs on the Mac's clock.
    /// Opens the shutter on Bulb. With AF and focus priority, an AF that does
    /// not lock leaves it shut (seen on the GFX100RF): S1 is let go again and
    /// this throws, rather than wait for a frame that will not come.
    public func beginBulb() throws {
        var opt = 0, af = 2    // XSDK_RELEASE_AF_UNCHECK unless the SDK says otherwise
        try call("ReleaseEx bulb") { fx_release_ex($0, 0x0001_0000 | 0x0002_0000, &opt, &af) }
        if af == 0 {
            try? endBulb()
            throw BulbRefused()
        }
    }
    public struct BulbRefused: LocalizedError {
        public var errorDescription: String? { "AF did not lock, so the shutter did not open. Use MF for bulb frames" }
    }

    public func endBulb() throws {
        var opt = 0, af = 0
        try call("ReleaseEx bulb end") { fx_release_ex($0, 0x2 | 0x1, &opt, &af) }
    }

    /// Stops a long exposure in progress.
    public func cancelExposure() throws {
        var opt = 0, af = 0
        try call("ReleaseEx cancel") { fx_release_ex($0, 0x10, &opt, &af) }
    }

    /// Custom white balance from what the lens sees now. 1 worked, 2 too
    /// bright, 3 too dark.
    public func measureWhiteBalance() throws -> Int {
        var opt = 0, status = 0
        try call("ReleaseEx custom WB") { fx_release_ex($0, 0x0008_0000, &opt, &status) }
        defer { var ignored = 0; try? call("ReleaseEx custom WB end") { fx_release_ex($0, 0x8, &opt, &ignored) } }
        try call("ReleaseEx custom WB shot") { fx_release_ex($0, 0x0001_0000 | 0x0002_0000 | 0x2 | 0x1, &opt, &status) }
        return status
    }

    /// The crop frame the body draws, if any: x, y, width, height and colour.
    /// Undocumented; read for the log until a camera shows what it holds.
    public func cropFrame() -> [Int]? {
        var out = [Int](repeating: 0, count: 8)
        guard (try? call("GetCropAreaFrameInfo") { h in out.withUnsafeMutableBufferPointer { fx_crop_frame(h, $0.baseAddress) } }) != nil else { return nil }
        return out
    }

    public func lensName() -> String? {
        var text = [CChar](repeating: 0, count: 101)
        guard (try? call("GetLensInfo") { fx_lens_name($0, &text, 101) }) != nil else { return nil }
        let name = String(cString: text).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    public func firmwareVersion() -> String? {
        var text = [CChar](repeating: 0, count: 512)
        guard (try? call("GetFirmwareVersion") { fx_firmware($0, &text) }) != nil else { return nil }
        return String(cString: text)
    }

    /// Every setting in the camera, as the camera's own opaque blob. Only the
    /// same model and firmware can take it back.
    public func backupSettings() throws -> Data {
        var size = 0
        try whenReady { try call("GetBackupSettings size") { fx_backup_size($0, &size) } }
        guard size > 0 else { throw FujiXSDK.Failure(what: "GetBackupSettings", apiCode: 0x1376, errCode: 0) }
        var bytes = [UInt8](repeating: 0, count: size)
        try whenReady { try call("GetBackupSettings") { fx_backup_read($0, &size, &bytes) } }
        return Data(bytes.prefix(size))
    }

    public func restoreSettings(_ data: Data) throws {
        var bytes = [UInt8](data)
        try whenReady { try call("SetBackupSettings") { fx_backup_write($0, bytes.count, &bytes) } }
    }

    /// The limiter's endpoints in the camera's distance unit: the only
    /// absolute distances the SDK gives. For the log, until a real camera
    /// shows what they mean on this lens.
    public func limiterRange() -> [Int] {
        var n = 0
        guard (try? call("GetFocusLimiterRange") { fx_limiter_range($0, &n, nil) }) != nil, n > 0, n < 16 else { return [] }
        var pairs = [Int](repeating: 0, count: n * 2)
        guard (try? call("GetFocusLimiterRange") { fx_limiter_range($0, &n, &pairs) }) != nil else { return [] }
        return pairs
    }

    /// ZONE CUSTOM 1 to 3: each slot's allowed (h, v), from CapAFZoneCustom.
    public func zoneCustomLimits() -> [Int: (h: ClosedRange<Int>, v: ClosedRange<Int>)] {
        var n = 0
        guard (try? call("CapAFZoneCustom") { fx_zone_custom_cap($0, &n, nil) }) != nil, n > 0, n < 16 else { return [:] }
        var raw = [Int](repeating: 0, count: n * 5)
        guard (try? call("CapAFZoneCustom") { h in raw.withUnsafeMutableBufferPointer { fx_zone_custom_cap(h, &n, $0.baseAddress) } }) != nil else { return [:] }
        var out: [Int: (h: ClosedRange<Int>, v: ClosedRange<Int>)] = [:]
        for i in 0..<min(n, raw.count / 5) {
            let r = Array(raw[i * 5 ..< i * 5 + 5])
            if r[1] <= r[3], r[2] <= r[4] { out[r[0]] = (r[1]...r[3], r[2]...r[4]) }
        }
        return out
    }
    public func zoneCustom(_ slot: Int) throws -> (h: Int, v: Int) {
        var hv = [0, 0]
        try call("GetAFZoneCustom") { h in hv.withUnsafeMutableBufferPointer { fx_zone_custom_get(h, slot, $0.baseAddress) } }
        return (hv[0], hv[1])
    }
    public func setZoneCustom(_ slot: Int, h: Int, v: Int) throws {
        try call("SetAFZoneCustom") { fx_zone_custom_set($0, slot, h, v) }
    }

    /// The camera's DATE/TIME as it reads it, no time zone attached.
    public func clock() throws -> DateComponents {
        var o = [Int](repeating: 0, count: 6)
        try call("GetDateTime") { h in o.withUnsafeMutableBufferPointer { fx_get_datetime(h, $0.baseAddress) } }
        return DateComponents(year: o[0], month: o[1], day: o[2], hour: o[3], minute: o[4], second: o[5])
    }
    /// TIME DIFFERENCE in minutes, as hour * 60 plus the minutes on the hour's side.
    public func timeDifference() throws -> Int {
        var hh = 0, mm = 0
        try call("GetTimeDifference") { fx_get_time_diff($0, &hh, &mm) }
        return XSDKValues.minutesOffset(hour: hh, minute: mm)
    }
    public func setTimeDifference(_ minutes: Int) throws {
        let (hh, mm) = XSDKValues.hourMinute(minutes)
        try call("SetTimeDifference") { fx_set_time_diff($0, hh, mm) }
    }
    fileprivate func timeDifferenceOptions() -> [Int] {
        var nh = 0, nm = 0
        guard (try? call("CapTimeDifference") { fx_time_diff_cap($0, &nh, &nm, nil, nil) }) != nil,
              (1...64).contains(nh), (1...8).contains(nm) else { return [] }
        var hours = [Int](repeating: 0, count: nh), minutes = [Int](repeating: 0, count: nm)
        guard (try? call("CapTimeDifference") { h in
            hours.withUnsafeMutableBufferPointer { hp in minutes.withUnsafeMutableBufferPointer { mp in
                fx_time_diff_cap(h, &nh, &nm, hp.baseAddress, mp.baseAddress) } } }) != nil else { return [] }
        return Array(Set(hours.flatMap { hh in minutes.map { XSDKValues.minutesOffset(hour: hh, minute: $0) } })).sorted()
    }
    /// The custom "2 MIN" slot of AUTO POWER OFF, 1 to 255.
    fileprivate func customAutoPowerOffOptions() -> [Int] {
        var lo = 0, hi = 0
        guard (try? call("CapCustomAutoPowerOff") { fx_custom_apo_range($0, &lo, &hi) }) != nil, lo >= 1, lo <= hi, hi <= 255 else { return [] }
        return XSDKValues.customAutoPowerOffSteps.filter { (lo...hi).contains($0) }
    }
}

/// One adjustable camera setting: how to ask what is allowed right now, read
/// it, write it, and show it. The tether screen is built from this table.
public struct XSDKControl: Identifiable, @unchecked Sendable {
    public enum Group { case exposure, shooting, look, focus, view, camera, recording, audio, monitor, output, timecode }
    public let id: String
    public let title: String
    public let group: Group
    public let cap: (XSDKCamera) throws -> [Int]
    public let read: (XSDKCamera) throws -> Int
    public let write: (XSDKCamera, Int) throws -> Void
    public let label: (Int) -> String
    /// Only offered in movie mode, where most still settings are refused.
    public var movie = false

    public init(id: String, title: String, group: Group, cap: @escaping (XSDKCamera) throws -> [Int],
                read: @escaping (XSDKCamera) throws -> Int, write: @escaping (XSDKCamera, Int) throws -> Void,
                label: @escaping (Int) -> String, movie: Bool = false) {
        self.id = id; self.title = title; self.group = group
        self.cap = cap; self.read = read; self.write = write; self.label = label; self.movie = movie
    }

    private static func prop(_ id: String, _ title: String, cap: Int, set: Int, get: Int,
                             group: Group = .look, label: @escaping (Int) -> String) -> XSDKControl {
        XSDKControl(id: id, title: title, group: group,
                    cap: { try $0.capProp(cap) }, read: { try $0.getProp(get) },
                    write: { try $0.setProp(set, $1) }, label: label)
    }

    /// The camera refuses these while liveview runs, so it stops for the write.
    private static func liveProp(_ id: String, _ title: String, cap: Int, set: Int, get: Int,
                                 label: @escaping (Int) -> String) -> XSDKControl {
        XSDKControl(id: id, title: title, group: .view,
                    cap: { try $0.capProp(cap) }, read: { try $0.getProp(get) },
                    write: { cam, value in
                        try? cam.stopLiveView()
                        defer { try? cam.startLiveView() }
                        try cam.setProp(set, value)
                    }, label: label)
    }

    /// A setting that also names the camera's orientation or focus mode.
    private static func prop2(_ id: String, _ title: String, cap: Int, set: Int, get: Int, group: Group,
                              first: @escaping @Sendable (XSDKCamera) -> Int, label: @escaping (Int) -> String) -> XSDKControl {
        XSDKControl(id: id, title: title, group: group,
                    cap: { try $0.capProp3(cap, first($0)) }, read: { try $0.getProp2(get, first($0)) },
                    write: { try $0.setProp2(set, first($0), $1) }, label: label)
    }

    /// 1 for AF-S and manual, 2 for AF-C.
    private static let afItem: @Sendable (XSDKCamera) -> Int = { (try? $0.getProp(0x2202)) == 0x8002 ? 2 : 1 }

    public static let all: [XSDKControl] = [
        XSDKControl(id: "ae", title: "MODE", group: .exposure, cap: { try $0.capAEMode() }, read: { try $0.aeMode() },
                    write: { try $0.setAEMode($1) }, label: XSDKValues.aeModeLabel),
        XSDKControl(id: "shutter", title: "SHUTTER", group: .exposure, cap: { try $0.capShutter() }, read: { try $0.shutter() },
                    write: { try $0.setShutter($1) }, label: XSDKValues.shutterLabel),
        XSDKControl(id: "aperture", title: "APERTURE", group: .exposure, cap: { try $0.capAperture() }, read: { try $0.aperture() },
                    write: { try $0.setAperture($1) }, label: XSDKValues.apertureLabel),
        XSDKControl(id: "iso", title: "ISO", group: .exposure, cap: { try $0.capISO() }, read: { try $0.iso() },
                    write: { try $0.setISO($1) }, label: XSDKValues.isoLabel),
        XSDKControl(id: "ev", title: "EV", group: .exposure, cap: { try $0.capEV() }, read: { try $0.ev() },
                    write: { try $0.setEV($1) }, label: XSDKValues.evLabel),
        XSDKControl(id: "wb", title: "WB", group: .exposure, cap: { try $0.capWB() }, read: { try $0.wb() },
                    write: { try $0.setWB($1) }, label: XSDKValues.wbLabel),
        XSDKControl(id: "dr", title: "DR", group: .exposure, cap: { try $0.capDynamicRange() }, read: { try $0.dynamicRange() },
                    write: { try $0.setDynamicRange($1) }, label: XSDKValues.dynamicRangeLabel),
        prop("focus", "FOCUS", cap: 0x2209, set: 0x2201, get: 0x2202, group: .exposure, label: XSDKValues.focusModeLabel),
        prop2("afmode", "AF MODE", cap: 0x2234, set: 0x2203, get: 0x2204, group: .focus, first: { _ in 0 }, label: XSDKValues.afModeLabel),
        prop2("afpriority", "AF PRIORITY", cap: 0x2237, set: 0x2217, get: 0x2218, group: .focus, first: afItem, label: XSDKValues.afPriorityLabel),
        prop("focuspoints", "FOCUS POINTS", cap: 0x223E, set: 0x2257, get: 0x2258, group: .focus) { "\($0)" },
        prop("focusspeed", "FOCUS SPEED", cap: 0x227C, set: 0x227D, get: 0x227E, group: .focus) { "\($0)" },
        prop("face", "FACE", cap: 0x2187, set: 0x2135, get: 0x2136, group: .focus, label: XSDKValues.onOffLabel),
        prop("eyeaf", "EYE AF", cap: 0x223D, set: 0x2255, get: 0x2256, group: .focus, label: XSDKValues.eyeAFLabel),
        prop("subject", "SUBJECT", cap: 0x2245, set: 0x2246, get: 0x2247, group: .focus, label: XSDKValues.subjectLabel),
        liveProp("livesize", "LIVE SIZE", cap: 0x332A, set: 0x3325, get: 0x3326, label: XSDKValues.liveSizeLabel),
        liveProp("livequality", "LIVE QUALITY", cap: 0x3329, set: 0x3323, get: 0x3324, label: XSDKValues.liveQualityLabel),
        prop("livezoom", "LIVE ZOOM", cap: 0x332B, set: 0x3327, get: 0x3328, group: .view, label: XSDKValues.liveZoomLabel),
        prop("expreview", "EXPOSURE PREVIEW", cap: 0x4233, set: 0x4205, get: 0x4206, group: .view, label: XSDKValues.exposurePreviewLabel),
        prop("afilluminator", "AF ILLUMINATOR", cap: 0x223A, set: 0x2223, get: 0x2224, group: .focus, label: XSDKValues.onOffLabel),
        prop("preaf", "PRE-AF", cap: 0x2239, set: 0x2221, get: 0x2222, group: .focus, label: XSDKValues.onOffLabel),
        prop("instantaf", "INSTANT AF", cap: 0x2238, set: 0x2219, get: 0x2220, group: .focus, label: XSDKValues.instantAFLabel),
        prop("focuslimiter", "FOCUS LIMITER", cap: 0x2244, set: 0x226D, get: 0x226E, group: .focus, label: XSDKValues.focusLimiterLabel),
        prop("mfassist", "MF ASSIST", cap: 0x223F, set: 0x2261, get: 0x2262, group: .focus, label: XSDKValues.mfAssistLabel),
        prop("focuscheck", "FOCUS CHECK", cap: 0x2240, set: 0x2263, get: 0x2264, group: .focus, label: XSDKValues.onOffLabel),
        prop("autopower", "AUTO POWER OFF", cap: 0x411A, set: 0x411B, get: 0x411C, group: .camera, label: XSDKValues.autoPowerOffLabel),
        prop("level", "ELECTRONIC LEVEL", cap: 0x426E, set: 0x426F, get: 0x4270, group: .camera, label: XSDKValues.levelLabel),
        XSDKControl(id: "wbred", title: "WB SHIFT R", group: .look, cap: { try $0.wbTuneRange().r }, read: { try $0.wbTune().r },
                    write: { cam, v in try cam.setWBTune(r: v, b: try cam.wbTune().b) }, label: XSDKValues.signedLabel),
        XSDKControl(id: "wbblue", title: "WB SHIFT B", group: .look, cap: { try $0.wbTuneRange().b }, read: { try $0.wbTune().b },
                    write: { cam, v in try cam.setWBTune(r: try cam.wbTune().r, b: v) }, label: XSDKValues.signedLabel),
        XSDKControl(id: "monowarm", title: "MONO WARM", group: .look, cap: { try $0.monoRange().warm }, read: { try $0.mono().warm },
                    write: { cam, v in try cam.setMono(warm: v, green: try cam.mono().green) }, label: { XSDKValues.signedLabel($0 / 10) }),
        XSDKControl(id: "monogreen", title: "MONO GREEN", group: .look, cap: { try $0.monoRange().green }, read: { try $0.mono().green },
                    write: { cam, v in try cam.setMono(warm: try cam.mono().warm, green: v) }, label: { XSDKValues.signedLabel($0 / 10) }),
        prop("colorspace", "COLOR SPACE", cap: 0x2184, set: 0x2127, get: 0x2128, label: XSDKValues.colorSpaceLabel),
        prop("imageformat", "IMAGE FORMAT", cap: 0x219D, set: 0x219E, get: 0x219F, label: XSDKValues.imageFormatLabel),
        prop("rawdepth", "RAW DEPTH", cap: 0x2193, set: 0x2160, get: 0x2161, label: XSDKValues.rawDepthLabel),
        prop("longnr", "LONG EXPOSURE NR", cap: 0x218A, set: 0x2145, get: 0x2146, label: XSDKValues.onOffLabel),
        prop("widedr", "D RANGE PRIORITY", cap: 0x2192, set: 0x2156, get: 0x2157, label: XSDKValues.wideDRLabel),
        prop("liveratio", "LIVE RATIO", cap: 0x3331, set: 0x3332, get: 0x3333, group: .view, label: XSDKValues.liveRatioLabel),
        prop("frameguide", "FRAME GUIDE", cap: 0x4234, set: 0x4209, get: 0x4210, group: .view, label: XSDKValues.frameGuideLabel),
        prop("fulltimemf", "FULL TIME MF", cap: 0x218E, set: 0x2148, get: 0x2149, group: .focus, label: XSDKValues.onOffLabel),
        prop("performance", "PERFORMANCE", cap: 0x4266, set: 0x4262, get: 0x4263, group: .camera, label: XSDKValues.performanceLabel),
        prop("lockbutton", "LOCK BUTTON", cap: 0x4239, set: 0x4245, get: 0x4246, group: .camera, label: XSDKValues.lockButtonLabel),
        prop("framenumber", "FRAME NUMBER", cap: 0x407F, set: 0x4058, get: 0x4059, group: .camera, label: XSDKValues.onOffLabel),
        prop("surround", "SURROUND VIEW", cap: 0x423B, set: 0x423C, get: 0x423D, group: .camera, label: XSDKValues.surroundLabel),
        prop("flicker", "FLICKERLESS", cap: 0x2063, set: 0x2064, get: 0x2065, group: .camera, label: XSDKValues.onOffLabel),
        prop("pixelshift", "PIXEL SHIFT INTERVAL", cap: 0x407A, set: 0x407B, get: 0x407C, group: .camera, label: XSDKValues.pixelShiftLabel),
        prop("interlock", "AE/AF INTERLOCK", cap: 0x2241, set: 0x2265, get: 0x2266, group: .camera, label: XSDKValues.onOffLabel),
        prop("functionlock", "BODY LOCK", cap: 0x4077, set: 0x4039, get: 0x4040, group: .camera, label: XSDKValues.functionLockLabel),
        prop2("viewmode", "VIEW MODE", cap: 0x4236, set: 0x4219, get: 0x4220, group: .camera, first: { _ in 1 }, label: XSDKValues.viewModeLabel),
        // DEPTH-OF-FIELD SCALE (AF/MF SETTING): the basis of the near and far
        // marks the camera reports, which the focus control draws. Codes in no
        // header; SDK_SetDOFScale writes PTP 0xD028 as it is.
        prop("dofscale", "DEPTH-OF-FIELD SCALE", cap: 0x2276, set: 0x2277, get: 0x2278, group: .focus, label: XSDKValues.dofScaleLabel),
        // MIC/LINE input (SDK_MICLINE_SETTING_*): in the headers, not in the manual.
        prop("micline", "MIC JACK INPUT", cap: 0x4267, set: 0x4264, get: 0x4265, group: .camera) { [1: "Mic", 2: "Line"][$0] ?? "\($0)" },
        prop("scaleunit", "DISTANCE UNIT", cap: 0x4235, set: 0x4215, get: 0x4216, group: .camera) { $0 == 2 ? "Feet" : $0 == 1 ? "Metres" : "\($0)" },
        XSDKControl(id: "autopowercustom", title: "AUTO POWER OFF 2 MIN SLOT", group: .camera, cap: { $0.customAutoPowerOffOptions() },
                    read: { try $0.getProp(0x4230) }, write: { try $0.setProp(0x4229, $1) }, label: XSDKValues.customAutoPowerOffLabel),
        prop("dateformat", "DATE FORMAT", cap: 0x4016, set: 0x4003, get: 0x4004, group: .camera, label: XSDKValues.dateFormatLabel),
        prop("worldclock", "WORLD CLOCK", cap: 0x4011, set: 0x4005, get: 0x4006, group: .camera) { [1: "Home", 2: "Local"][$0] ?? "\($0)" },
        prop("summertime", "DAYLIGHT SAVING", cap: 0x4013, set: 0x4014, get: 0x4015, group: .camera) { [1: "On", 2: "Off"][$0] ?? "\($0)" },
        XSDKControl(id: "timediff", title: "TIME DIFFERENCE", group: .camera, cap: { $0.timeDifferenceOptions() },
                    read: { try $0.timeDifference() }, write: { try $0.setTimeDifference($1) }, label: XSDKValues.timeDifferenceLabel),
        XSDKControl(id: "zone1h", title: "ZONE CUSTOM 1 H", group: .focus,
                    cap: { cam in cam.zoneCustomLimits()[1].map { Array($0.h) } ?? [] },
                    read: { try $0.zoneCustom(1).h },
                    write: { cam, x in let z = try cam.zoneCustom(1); try cam.setZoneCustom(1, h: x, v: z.v) },
                    label: { "\($0)" }),
        XSDKControl(id: "zone1v", title: "ZONE CUSTOM 1 V", group: .focus,
                    cap: { cam in cam.zoneCustomLimits()[1].map { Array($0.v) } ?? [] },
                    read: { try $0.zoneCustom(1).v },
                    write: { cam, x in let z = try cam.zoneCustom(1); try cam.setZoneCustom(1, h: z.h, v: x) },
                    label: { "\($0)" }),
        XSDKControl(id: "zone2h", title: "ZONE CUSTOM 2 H", group: .focus,
                    cap: { cam in cam.zoneCustomLimits()[2].map { Array($0.h) } ?? [] },
                    read: { try $0.zoneCustom(2).h },
                    write: { cam, x in let z = try cam.zoneCustom(2); try cam.setZoneCustom(2, h: x, v: z.v) },
                    label: { "\($0)" }),
        XSDKControl(id: "zone2v", title: "ZONE CUSTOM 2 V", group: .focus,
                    cap: { cam in cam.zoneCustomLimits()[2].map { Array($0.v) } ?? [] },
                    read: { try $0.zoneCustom(2).v },
                    write: { cam, x in let z = try cam.zoneCustom(2); try cam.setZoneCustom(2, h: z.h, v: x) },
                    label: { "\($0)" }),
        XSDKControl(id: "zone3h", title: "ZONE CUSTOM 3 H", group: .focus,
                    cap: { cam in cam.zoneCustomLimits()[3].map { Array($0.h) } ?? [] },
                    read: { try $0.zoneCustom(3).h },
                    write: { cam, x in let z = try cam.zoneCustom(3); try cam.setZoneCustom(3, h: x, v: z.v) },
                    label: { "\($0)" }),
        XSDKControl(id: "zone3v", title: "ZONE CUSTOM 3 V", group: .focus,
                    cap: { cam in cam.zoneCustomLimits()[3].map { Array($0.v) } ?? [] },
                    read: { try $0.zoneCustom(3).v },
                    write: { cam, x in let z = try cam.zoneCustom(3); try cam.setZoneCustom(3, h: z.h, v: x) },
                    label: { "\($0)" }),
        prop("apertureunit", "APERTURE UNIT", cap: 0x4271, set: 0x4272, get: 0x4273, group: .camera, label: XSDKValues.apertureUnitLabel),
        XSDKControl(id: "metering", title: "METERING", group: .shooting, cap: { try $0.capMetering() }, read: { try $0.metering() },
                    write: { try $0.setMetering($1) }, label: XSDKValues.meteringLabel),
        XSDKControl(id: "drive", title: "DRIVE", group: .shooting, cap: { try $0.capDrive() }, read: { try $0.drive() },
                    write: { try $0.setDrive($1) }, label: XSDKValues.driveLabel),
        XSDKControl(id: "kelvin", title: "COLOR TEMP", group: .shooting, cap: { try $0.capKelvin() }, read: { try $0.kelvin() },
                    write: { try $0.setKelvin($1) }, label: { "\($0) K" }),
        prop("delay", "SELF TIMER", cap: 0x3025, set: 0x3021, get: 0x3022, label: XSDKValues.captureDelayLabel),
        prop("imagesize", "IMAGE SIZE", cap: 0x2180, set: 0x2101, get: 0x2102, label: XSDKValues.imageSizeLabel),
        prop("rawcomp", "RAW COMPRESSION", cap: 0x218F, set: 0x2150, get: 0x2151, label: XSDKValues.rawCompressionLabel),
        prop("film", "FILM SIM", cap: 0x2183, set: 0x2121, get: 0x2122, label: XSDKValues.filmLabel),
        prop("quality", "QUALITY", cap: 0x2185, set: 0x2129, get: 0x2130, label: XSDKValues.qualityLabel),
        prop("highlight", "HIGHLIGHT", cap: 0x2188, set: 0x2141, get: 0x2142, label: XSDKValues.toneLabel),
        prop("shadow", "SHADOW", cap: 0x2189, set: 0x2143, get: 0x2144, label: XSDKValues.toneLabel),
        prop("color", "COLOR", cap: 0x2182, set: 0x2105, get: 0x2106, label: XSDKValues.tensLabel),
        prop("sharpness", "SHARP", cap: 0x2181, set: 0x2103, get: 0x2104, label: XSDKValues.tensLabel),
        prop("clarity", "CLARITY", cap: 0x2197, set: 0x216C, get: 0x216D, label: XSDKValues.tensLabel),
        prop("nr", "NR", cap: 0x2186, set: 0x2131, get: 0x2132, label: XSDKValues.noiseReductionLabel),
        prop("grain", "GRAIN", cap: 0x2190, set: 0x2152, get: 0x2153, label: XSDKValues.grainLabel),
        prop("chrome", "CHROME", cap: 0x2191, set: 0x2154, get: 0x2155, label: XSDKValues.effectLabel),
        prop("chromeblue", "CHROME BLUE", cap: 0x2195, set: 0x2168, get: 0x2169, label: XSDKValues.effectLabel),
        prop("skin", "SKIN", cap: 0x2194, set: 0x2162, get: 0x2163, label: XSDKValues.effectLabel),
    ]
}

extension XSDKControl {
    private static func movieCall(_ id: String, _ title: String, _ name: String, group: Group, label: @escaping (Int) -> String) -> XSDKControl {
        XSDKControl(id: id, title: title, group: group, cap: { try $0.movieCap(name) }, read: { try $0.movieGet(name) },
                    write: { try $0.movieSet(name, $1) }, label: label, movie: true)
    }

    /// Where a movie setting goes in the panel, from its SDK name.
    private static func movieGroup(_ name: String) -> Group {
        let n = name.lowercased()
        if ["mic", "wind", "lowcut", "headphone", "xlr", "recvolume"].contains(where: n.contains) { return .audio }
        if n.contains("timecode") { return .timecode }
        if ["hdmi", "atomos"].contains(where: n.contains) { return .output }
        if ["zebra", "waveform", "parade", "vectorscope", "recframe", "tally", "datalevel", "anamorphicdesqueeze"].contains(where: n.contains) { return .monitor }
        if ["af", "focus", "eye", "subject", "face", "fulltimemanual", "mfassist"].contains(where: n.contains) { return .focus }
        if ["film", "tone", "noise", "nr", "sharp", "color", "peripheral", "flicker"].contains(where: n.contains) { return .look }
        return .recording
    }

    /// Names the generated table could not give, from the still equivalents.
    private static func movieLabel(_ name: String, _ table: [Int: String]) -> (Int) -> String {
        let n = name.lowercased()
        let fallback: (Int) -> String
        if n.contains("film") { fallback = XSDKValues.filmLabel }
        else if n.contains("noise") || n == "interframenr" { fallback = XSDKValues.noiseReductionLabel }
        else if n.contains("tone") { fallback = XSDKValues.toneLabel }
        else if n.contains("sharp") || n.contains("color") { fallback = XSDKValues.tensLabel }
        else if n.contains("mfassist") { fallback = XSDKValues.mfAssistLabel }
        else if n.contains("facedetection") || n.contains("peripheral") || n.contains("fulltime") { fallback = XSDKValues.onOffLabel }
        else { fallback = { "\($0)" } }
        return { table[$0] ?? fallback($0) }
    }

    private static func readable(_ name: String) -> String {
        var t = name.hasPrefix("Movie") ? String(name.dropFirst(5)) : name
        t = t.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
        return t.uppercased()
    }

    /// Movie mode: its own exposure calls, and every one-value movie setting
    /// the SDK lists for this camera.
    public static let movieAll: [XSDKControl] = {
        var list: [XSDKControl] = [
            XSDKControl(id: "mshutter", title: "SHUTTER", group: .exposure, cap: { try $0.capMovieShutter() },
                        read: { try $0.movieShutter() }, write: { try $0.setMovieShutter($1) }, label: XSDKValues.shutterLabel, movie: true),
            movieCall("maperture", "APERTURE", "MovieAperture", group: .exposure, label: XSDKValues.apertureLabel),
            movieCall("miso", "ISO", "MovieSensitivity", group: .exposure, label: XSDKValues.isoLabel),
            movieCall("mev", "EV", "MovieExposureBias", group: .exposure, label: XSDKValues.evLabel),
            movieCall("mwb", "WB", "MovieWBMode", group: .exposure, label: XSDKValues.wbLabel),
            movieCall("mkelvin", "COLOR TEMP", "MovieWBColorTemp", group: .exposure) { "\($0) K" },
            movieCall("mdr", "DR", "MovieDynamicRange", group: .exposure, label: XSDKValues.dynamicRangeLabel),
            movieCall("mmetering", "METERING", "MovieMeteringMode", group: .exposure, label: XSDKValues.meteringLabel),
        ]
        for row in FujiMovieTable.rows {
            list.append(XSDKControl(id: "m." + row.name, title: readable(row.name), group: movieGroup(row.name),
                                    cap: { try $0.capProp(row.cap) }, read: { try $0.getProp(row.get) },
                                    write: { try $0.setProp(row.set, $1) }, label: movieLabel(row.name, row.labels), movie: true))
        }
        return list
    }()
}
