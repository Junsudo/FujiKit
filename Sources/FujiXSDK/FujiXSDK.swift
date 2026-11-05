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
    }

    public struct Failure: LocalizedError {
        public let what: String
        public let apiCode: Int
        public let errCode: Int
        public var errorDescription: String? {
            "\(what) failed: \(XSDKValues.errorName(errCode)) (api 0x\(String(apiCode, radix: 16)), err 0x\(String(errCode, radix: 16)))"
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
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        paths.append(home + "/Library/Application Support/FujiWireless/XSDK")
        paths.append(home + "/Downloads/SDK13410/REDISTRIBUTABLES/macOS/SDK_13400")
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
        return Failure(what: what, apiCode: api, errCode: code)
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
        guard body(handle) == 0 else { throw FujiXSDK.lastError(what, handle: handle) }
    }

    /// Opens the `index`-th camera from the last detect.
    public func open(index: Int = 0) throws -> Info {
        lock.lock(); defer { lock.unlock() }
        var h: UnsafeMutableRawPointer?
        var mode = 0
        guard fx_open_ex("ENUM:\(index)", &h, &mode) == 0, let h else {
            throw FujiXSDK.lastError("XSDK_OpenEx", handle: nil)
        }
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

    public func close() {
        lock.lock(); defer { lock.unlock() }
        if let h = handle { _ = fx_close(h) }
        handle = nil
    }

    public var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return handle != nil }

    // MARK: Modes

    /// 1 = camera priority (default; recent bodies need nothing else), 2 = PC priority.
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

    public func capAperture() throws -> [Int] { try list("CapAperture") { fx_cap_aperture($0, 0, $1, $2) } }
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
        try? setProp(0x3323, 1)
        try? setProp(0x3325, 1)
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
    public func batteryPercent() -> Int? {
        var out = [Int](repeating: -1, count: 8)
        guard (try? call("CheckBatteryInfo") { h in out.withUnsafeMutableBufferPointer { fx_get_battery(h, $0.baseAddress) } }) != nil else { return nil }
        return (0...100).contains(out[4]) ? out[4] : nil
    }

    /// Frames that still fit on the card in slot 1.
    public func cardFramesLeft() -> Int? {
        var blank = 0, sectors = 0, size = 0, card = 0
        guard (try? call("GetMediaCapacity") { fx_get_media_capacity($0, 1, &blank, &sectors, &size, &card) }) != nil else { return nil }
        return blank
    }

    /// 1 searching, 2 focused, 3 failed, 4 idle.
    public func afStatus() -> Int? { try? getProp(0x220A) }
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
}


/// One adjustable camera setting: how to ask what is allowed right now, read
/// it, write it, and show it. The tether screen is built from this table.
public struct XSDKControl: Identifiable, @unchecked Sendable {
    public enum Group { case exposure, look }
    public let id: String
    public let title: String
    public let group: Group
    public let cap: (XSDKCamera) throws -> [Int]
    public let read: (XSDKCamera) throws -> Int
    public let write: (XSDKCamera, Int) throws -> Void
    public let label: (Int) -> String

    private static func prop(_ id: String, _ title: String, cap: Int, set: Int, get: Int,
                             group: Group = .look, label: @escaping (Int) -> String) -> XSDKControl {
        XSDKControl(id: id, title: title, group: group,
                    cap: { try $0.capProp(cap) }, read: { try $0.getProp(get) },
                    write: { try $0.setProp(set, $1) }, label: label)
    }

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
