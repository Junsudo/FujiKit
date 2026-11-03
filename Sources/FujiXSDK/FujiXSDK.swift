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
public final class XSDKCamera {
    public struct Info {
        public let product: String
        public let firmware: String
        public let serial: String
        public let framework: String
        public let deviceName: String
    }

    public enum ImageKind: Equatable {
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

    /// Next image waiting in the camera's buffer — a liveview frame or a shot.
    /// Reading consumes it; nil when the buffer is empty.
    public func nextImage() throws -> (kind: ImageKind, name: String, data: Data)? {
        var i = FXImageInformation()
        try call("ReadImageInfo") { fx_read_image_info($0, &i) }
        let format = i.lFormat & 0xFF
        guard format != 5, i.lDataSize > 0 else { return nil }   // 5 = none
        var data = Data(count: i.lDataSize)
        let size = UInt(i.lDataSize)
        try call("ReadImage") { h in
            data.withUnsafeMutableBytes { fx_read_image(h, $0.bindMemory(to: UInt8.self).baseAddress, size) }
        }
        let name = withUnsafeBytes(of: i.strInternalName) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return (ImageKind(format: i.lFormat), name, data)
    }
    /// Drops the next waiting image without reading it.
    public func discardImage() throws { try call("DeleteImage") { fx_delete_image($0) } }

    /// Full press: S1 on, S2 on, S2 off, S1 off. Returns the AF status the SDK reports.
    @discardableResult
    public func release() throws -> Int {
        var opt = 0, af = 0
        try call("ReleaseEx") { fx_release_ex($0, 0x0001_0000 | 0x0002_0000 | 0x2 | 0x1, &opt, &af) }
        return af
    }
}
