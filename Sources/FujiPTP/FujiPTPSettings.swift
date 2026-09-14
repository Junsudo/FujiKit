import Foundation
import ImageCaptureCore

/// PTP device-property access layered on ImageCaptureCore's raw command pipe.
///
/// The camera exposes shooting settings as PTP device properties. There is no
/// higher-level API for them, so we build the PTP command containers by hand and
/// send them through `requestSendPTPCommand`. Property semantics were confirmed
/// on a GFX100RF: the exposure trio (ISO, shutter, aperture) is writable only
/// when the body's physical dials release it, which the camera signals by
/// shrinking a property's allowed-value list to the single current value.
/// Official SDK naming wins over the reverse-engineered table: it is the
/// manufacturer's own label for the property.
public func fujiName(_ code: UInt16) -> String? {
    fujiSDKPropertyNames[code] ?? fujiPropertyNames[code]
}

public extension FujiPTPClient {

    /// One device property as the camera currently reports it.
    struct PropertyValue: Sendable {
        public let code: UInt16
        public let name: String
        /// Current value as a signed integer (properties here are <= 32-bit).
        public let current: Int64
        /// Values the camera will accept right now. A single entry means the
        /// property is locked to a physical control.
        public let allowed: [Int64]
        public var isLocked: Bool { allowed.count <= 1 }
        public var dataType: UInt16
    }

    // MARK: - Public reads

    /// Reads a property's current value.
    ///
    /// The data phase carries no type tag, so sign has to come from elsewhere:
    /// the SDK's table, or the caller's descriptor. Without it a signed property
    /// reads back wrong — Clarity -20 arrives as 65516 and a set/verify compares
    /// unequal even though the write succeeded.
    func getProperty(_ code: UInt16, dataType: UInt16? = nil) async throws -> Int64 {
        let (data, response) = try await sendPTP(FujiPTPCode.getDevicePropValue, params: [UInt32(code)])
        try Self.check(response)
        return Self.decodeInt(data, dataType: dataType ?? fujiSDKPropertyTypes[code])
    }

    /// Reads a property's full descriptor: current value, data type, and the
    /// allowed-value list the UI should offer.
    func getPropertyDesc(_ code: UInt16, name: String) async throws -> PropertyValue {
        let (data, response) = try await sendPTP(FujiPTPCode.getDevicePropDesc, params: [UInt32(code)])
        try Self.check(response)
        return Self.parsePropDesc(data, code: code, name: name)
    }

    /// Writes a property. Verify with `getProperty` afterwards: the camera
    /// silently ignores a value outside its current allowed set.
    func setProperty(_ code: UInt16, value: Int64, dataType: UInt16) async throws {
        let payload = Self.encodeInt(value, dataType: dataType)
        // 0xA002 from a Fujifilm body is not a transient "busy": it means the
        // property cannot be written in the camera's present state (wrong mode,
        // a dial owning it, or a menu open). Retrying never clears it, so fail
        // fast and let the caller move on.
        let (_, response) = try await sendPTP(FujiPTPCode.setDevicePropValue,
                                              params: [UInt32(code)], outData: payload)
        try Self.check(response)
    }

    /// Writes an arbitrary byte blob to a property, for the ones that are not
    /// plain integers — chiefly the 0xD185 conversion profile, which is a
    /// several-hundred-byte record with its own field layout.
    func setRawProperty(_ code: UInt16, data: Data) async throws {
        let (_, response) = try await sendPTP(FujiPTPCode.setDevicePropValue,
                                              params: [UInt32(code)], outData: data)
        try Self.check(response)
    }

    /// The raw bytes of a property, for the ones that are not plain integers.
    func getRawProperty(_ code: UInt16) async throws -> Data {
        let (data, response) = try await sendPTP(FujiPTPCode.getDevicePropValue,
                                                 params: [UInt32(code)])
        try Self.check(response)
        return data
    }

    /// Reads a PTP string: a count of UTF-16 code units including the
    /// terminator, then the units little-endian.
    public static func decodePTPString(_ data: Data) -> String {
        guard let count = data.first, count > 1 else { return "" }
        var text = ""
        var index = data.index(after: data.startIndex)
        for _ in 0..<(Int(count) - 1) {
            guard data.index(index, offsetBy: 1) < data.endIndex else { break }
            let unit = UInt16(data[index]) | UInt16(data[data.index(after: index)]) << 8
            if unit == 0 { break }
            text.append(Character(UnicodeScalar(unit) ?? " "))
            index = data.index(index, offsetBy: 2)
        }
        return text
    }

    /// Writes a PTP string property, such as the name shown on a custom slot.
    ///
    /// PTP strings are a one-byte count of UTF-16 code units including the
    /// terminator, then the units themselves little-endian. An empty string is
    /// a single zero byte, which is how a name is cleared.
    func setStringProperty(_ code: UInt16, value: String) async throws {
        var payload = Data()
        if value.isEmpty {
            payload.append(0)
        } else {
            let units = Array(value.utf16)
            payload.append(UInt8(min(units.count + 1, 255)))
            for unit in units {
                payload.append(UInt8(unit & 0xFF))
                payload.append(UInt8(unit >> 8))
            }
            payload.append(0); payload.append(0)      // terminator
        }
        let (_, response) = try await sendPTP(FujiPTPCode.setDevicePropValue,
                                              params: [UInt32(code)], outData: payload)
        try Self.check(response)
    }

    // MARK: - Raw PTP

    /// Sends a PTP operation and returns (dataPhase, responseContainer).
    private func sendPTP(_ code: UInt16, params: [UInt32],
                         outData: Data? = nil, timeout: TimeInterval = 15)
        async throws -> (Data, Data) {
        guard let device = openedDevice else { throw FujiPTPError.notConnected }
        let command = Self.commandContainer(code: code, params: params)
        return try await withCheckedThrowingContinuation { cont in
            device.requestSendPTPCommand(command, outData: outData) { responseData, ptpResponse, error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: (responseData ?? Data(), ptpResponse ?? Data()))
                }
            }
        }
    }

    // MARK: - Container building

    /// Builds a PTP command block container.
    ///
    ///   uint32 length | uint16 type(=1) | uint16 opcode | uint32 txid | params…
    ///
    /// The transaction id is left at 0; ImageCaptureCore owns the real sequence.
    public static func commandContainer(code: UInt16, params: [UInt32]) -> Data {
        var data = Data()
        let length = UInt32(12 + params.count * 4)
        func put32(_ v: UInt32) { var le = v.littleEndian; data.append(Data(bytes: &le, count: 4)) }
        func put16(_ v: UInt16) { var le = v.littleEndian; data.append(Data(bytes: &le, count: 2)) }
        put32(length)
        put16(0x0001)      // command block
        put16(code)
        put32(0)           // transaction id
        params.forEach(put32)
        return data
    }

    // MARK: - Parsing

    public static func check(_ response: Data) throws {
        // Response container: uint32 len | uint16 type(=3) | uint16 code | …
        // A short container is a failure, not a pass: treating it as success
        // made every unverified write look like it had worked.
        // The response block is normally a full PTP container, but iOS can hand
        // back just the four-byte response code. Read the code from wherever it
        // actually is rather than treating the short form as a failure.
        if response.count == 4 {
            let code = response.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }.littleEndian
            if code != 0x2001 && code != 0x201E { throw FujiPTPError.ptpFailed(code) }
            return
        }
        guard response.count >= 8 else { throw FujiPTPError.ptpFailed(0) }
        let code = response.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 6, as: UInt16.self) }.littleEndian
        // 0x2001 OK; 0x201E SessionAlreadyOpened is benign on re-open.
        // 0x2019 Device_Busy is transient. 0xA002 is a Fujifilm vendor code
        // meaning the operation is not valid in the camera's current state —
        // it does not clear on its own, so never retry it.
        if code != 0x2001 && code != 0x201E {
            throw FujiPTPError.ptpFailed(code)
        }
    }

    /// Interprets the leading bytes of a data phase as a little-endian integer.
    /// Sign is taken from the PTP data type: odd codes are signed, even unsigned.
    /// One decoder for the event stream too: the 55741 blob carries every
    /// value as a u32, and the property's declared width decides the sign.
    /// Unknown width reads as UINT32, the same rule parse902B uses, so ISO
    /// AUTO (0x80003200) is one value in both caches.
    public static func decodeEventValue(_ raw: UInt32, dataType: UInt16?) -> Int64 {
        let dt = dataType ?? 6
        let bytes: Int
        switch dt {
        case 1, 2: bytes = 1
        case 3, 4: bytes = 2
        default: bytes = 4
        }
        var le = raw.littleEndian
        let data = withUnsafeBytes(of: &le) { Data($0.prefix(bytes)) }
        return decodeInt(data, dataType: dt)
    }

    public static func decodeInt(_ data: Data, dataType: UInt16?) -> Int64 {
        let signed = (dataType ?? 0) % 2 == 1  // 1,3,5,7,9 = INT; 2,4,6,8,10 = UINT
        switch data.count {
        case 0: return 0
        case 1:
            return signed ? Int64(Int8(bitPattern: data[data.startIndex])) : Int64(data[data.startIndex])
        case 2..<4:
            let v = data.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }.littleEndian
            return signed ? Int64(Int16(bitPattern: v)) : Int64(v)
        case 4..<8:
            let v = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
            return signed ? Int64(Int32(bitPattern: v)) : Int64(v)
        default:
            // 8+ bytes → INT64/UINT64. INT128/UINT128 (dt=9/10) get the low
            // 8 bytes only; Int64 can't hold >64 bits but nothing in Fuji's
            // published property tables uses 128-bit types anyway. Full
            // 16-byte parse could be added if a real prop turns up.
            let v = data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
            return Int64(bitPattern: v)
        }
    }

    public static func encodeInt(_ value: Int64, dataType: UInt16) -> Data {
        var data = Data()
        switch dataType {
        case 1, 2:  // INT8 / UINT8
            data.append(UInt8(truncatingIfNeeded: value))
        case 3, 4:  // INT16 / UINT16
            var le = UInt16(truncatingIfNeeded: value).littleEndian
            data.append(Data(bytes: &le, count: 2))
        case 5, 6:  // INT32 / UINT32
            var le = UInt32(truncatingIfNeeded: value).littleEndian
            data.append(Data(bytes: &le, count: 4))
        case 7, 8:  // INT64 / UINT64
            var le = UInt64(bitPattern: value).littleEndian
            data.append(Data(bytes: &le, count: 8))
        case 9, 10: // INT128 / UINT128 — hi 8 bytes = sign-extend/zero
            var lo = UInt64(bitPattern: value).littleEndian
            data.append(Data(bytes: &lo, count: 8))
            var hi: UInt64 = value < 0 ? UInt64.max : 0
            hi = hi.littleEndian
            data.append(Data(bytes: &hi, count: 8))
        default:    // fallback UINT32 for unknown types
            var le = UInt32(truncatingIfNeeded: value).littleEndian
            data.append(Data(bytes: &le, count: 4))
        }
        return data
    }

    /// Parses a GetDevicePropDesc data phase.
    ///
    ///   uint16 code | uint16 dataType | uint8 getSet | default | current |
    ///   uint8 formFlag | (enum: uint16 count + values) | (range: min/max/step)
    public static func parsePropDesc(_ data: Data, code: UInt16, name: String) -> PropertyValue {
        // The SDK's own type wins where we have it: the descriptor's type byte
        // has been seen to disagree on sign, and reading a signed property as
        // unsigned turns Clarity -5 into 65531.
        let sdkType = fujiSDKPropertyTypes[code]
        var offset = 0
        func u16() -> UInt16 {
            defer { offset += 2 }
            guard offset + 2 <= data.count else { return 0 }
            return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self) }.littleEndian
        }
        func u8() -> UInt8 {
            defer { offset += 1 }
            guard offset < data.count else { return 0 }
            return data[data.startIndex + offset]
        }

        _ = u16()                    // property code (echoed)
        let dataType = sdkType ?? u16()
        if sdkType != nil { offset += 2 }   // still consume the descriptor's byte
        guard Self.isScalar(dataType) else {
            // Arrays and strings: we cannot offer a value list, so report it as
            // read-only rather than inventing options the camera would reject.
            return PropertyValue(code: code, name: name, current: 0,
                                 allowed: [], dataType: dataType)
        }
        _ = u8()                     // get/set flag (unreliable on Fuji; ignore)
        let typeSize = Self.size(of: dataType)
        func readTyped() -> Int64 {
            // Clamp to what's left. Some vendor props return a short or
            // unexpected descriptor, and an unchecked subdata range crashes.
            let available = data.count - offset
            guard available > 0 else { offset += typeSize; return 0 }
            let n = min(typeSize, available)
            let lo = data.startIndex + offset
            let slice = data.subdata(in: lo..<(lo + n))
            offset += typeSize
            return Self.decodeInt(slice, dataType: dataType)
        }
        _ = readTyped()              // factory default
        let current = readTyped()    // current value
        let formFlag = u8()

        var allowed: [Int64] = [current]
        switch formFlag {
        case 0x02:                   // enumeration: uint16 count + values
            let count = Int(u16())
            var values: [Int64] = []
            for _ in 0..<count {
                guard offset < data.count else { break }
                values.append(readTyped())
            }
            if !values.isEmpty { allowed = values }
        case 0x01:                   // range: min, max, step
            let lo = readTyped()
            let hi = readTyped()
            let step = max(1, readTyped())
            // Materialise a bounded list so the UI has options; cap it so a
            // huge range does not blow up memory.
            if hi > lo, (hi - lo) / step < 4096 {
                allowed = stride(from: lo, through: hi, by: Int64.Stride(step)).map { $0 }
            } else {
                allowed = [current]
            }
        default:
            break                    // no form: get-only, allowed stays [current]
        }
        return PropertyValue(code: code, name: name, current: current,
                             allowed: allowed, dataType: dataType)
    }

    /// Byte width of a PTP scalar type. Non-scalars (arrays 0x4xxx, string
    /// 0xFFFF) have no fixed width; returning 4 for them desynchronised the
    /// descriptor parse and produced garbage allowed-lists.
    public static func isScalar(_ dataType: UInt16) -> Bool { (1...10).contains(dataType) }

    public static func size(of dataType: UInt16) -> Int {
        switch dataType {
        case 1, 2: return 1
        case 3, 4: return 2
        case 7, 8: return 8
        case 9, 10: return 16
        default: return 4
        }
    }
}

// MARK: - Full property survey

public extension FujiPTPClient {
    /// Reads GetDeviceInfo and returns every device-property code the camera
    /// claims to support, so a survey never depends on a hardcoded list.
    func supportedPropertyCodes() async throws -> [UInt16] {
        // GetDeviceInfo has no parameters; the info blob comes in the data phase.
        let (data, response) = try await sendPTPInfo()
        try Self.check(response)
        return Self.parseSupportedProps(data)
    }

    private func sendPTPInfo() async throws -> (Data, Data) {
        guard let device = openedDevice else { throw FujiPTPError.notConnected }
        let command = Self.commandContainer(code: 0x1001, params: [])  // GetDeviceInfo
        return try await withCheckedThrowingContinuation { cont in
            device.requestSendPTPCommand(command, outData: nil) { d, r, e in
                if let e { cont.resume(throwing: e) }
                else { cont.resume(returning: (d ?? Data(), r ?? Data())) }
            }
        }
    }

    /// Walks a GetDeviceInfo blob to its devicePropertiesSupported array.
    ///
    ///   u16 stdVer | u32 vendorExtID | u16 vendorExtVer | str vendorDesc |
    ///   u16 funcMode | AU16 ops | AU16 events | AU16 deviceProps | …
    public static func parseSupportedProps(_ data: Data) -> [UInt16] {
        var o = data.startIndex
        func u16() -> UInt16 {
            guard o + 2 <= data.endIndex else { return 0 }
            defer { o += 2 }
            return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o - data.startIndex, as: UInt16.self) }.littleEndian
        }
        func u32() -> UInt32 {
            guard o + 4 <= data.endIndex else { return 0 }
            defer { o += 4 }
            return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o - data.startIndex, as: UInt32.self) }.littleEndian
        }
        func skipString() {           // PTP string: u8 count (chars) then UTF-16
            guard o < data.endIndex else { return }
            let count = Int(data[o]); o += 1
            o += count * 2
        }
        func skipU16Array() {
            let count = Int(u32())
            o += count * 2
        }
        _ = u16()                     // standard version
        _ = u32()                     // vendor extension id
        _ = u16()                     // vendor extension version
        skipString()                  // vendor extension description
        _ = u16()                     // functional mode
        skipU16Array()                // operations supported
        skipU16Array()                // events supported
        // devicePropertiesSupported
        let count = Int(u32())
        var codes: [UInt16] = []
        for _ in 0..<count where o + 2 <= data.endIndex { codes.append(u16()) }
        return codes
    }
}
