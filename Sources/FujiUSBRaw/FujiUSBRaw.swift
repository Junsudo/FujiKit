import Foundation
import CLibUSB

/// Talks to a Fujifilm camera over raw USB, bypassing ImageCaptureCore.
///
/// ImageCaptureCore only sees the camera when its USB personality identifies as
/// a still image / PTP device — chiefly the USB TETHER SHOOTING mode. In USB
/// RAW CONV. the camera exposes a different, vendor-specific personality that
/// ICDeviceBrowser never lists, so writes to the slot block or to the D185
/// conversion profile are unreachable through Apple's framework.
///
/// libusb sits below that. It opens the device by VID/PID regardless of class,
/// so this transport works in whatever CONNECTION MODE the camera happens to
/// be in, at the cost of implementing PTP framing ourselves.
public final class FujiUSBRaw {

    public enum Failure: LocalizedError {
        case libusb(String, Int32)
        case notFound
        case noBulkEndpoints
        case shortRead(Int)
        case ptp(UInt16)

        public var errorDescription: String? {
            switch self {
            case .libusb(let what, let code): return "\(what): \(code)"
            case .notFound: return "no Fujifilm device on the USB bus"
            case .noBulkEndpoints: return "the camera has no bulk endpoints in any interface"
            case .shortRead(let got): return "short PTP read (\(got) bytes)"
            case .ptp(let code): return String(format: "camera refused (0x%04X)", code)
            }
        }
    }

    /// Standard PTP container types.
    private static let cmdContainer: UInt16 = 1
    private static let dataContainer: UInt16 = 2
    private static let responseContainer: UInt16 = 3

    /// Standard PTP operation codes we drive.
    public struct Op {
        public static let openSession: UInt16 = 0x1002
        public static let closeSession: UInt16 = 0x1003
        public static let getPropValue: UInt16 = 0x1015
        public static let setPropValue: UInt16 = 0x1016
    }

    public let vendorID: UInt16
    public let productID: UInt16

    private var handle: OpaquePointer?
    private var interfaceNumber: Int32 = -1
    private var endpointIn: UInt8 = 0
    private var endpointOut: UInt8 = 0
    private var transactionID: UInt32 = 1
    private let timeout: UInt32 = 15_000

    public init(vendorID: UInt16 = 0x04CB, productID: UInt16 = 0) {
        self.vendorID = vendorID
        self.productID = productID
    }

    deinit { close() }

    // MARK: - Session lifecycle

    /// Finds the first Fujifilm device on the bus, claims its PTP interface,
    /// and opens a PTP session with the given id (session 1 by default).
    public func open(session: UInt32 = 1) throws {
        var rc = libusb_init(nil)
        guard rc >= 0 else { throw Failure.libusb("libusb_init", rc) }

        var listPointer: UnsafeMutablePointer<OpaquePointer?>?
        let count = libusb_get_device_list(nil, &listPointer)
        guard count >= 0, let list = listPointer else {
            throw Failure.libusb("libusb_get_device_list", Int32(count))
        }
        defer { libusb_free_device_list(list, 1) }

        var picked: OpaquePointer?
        for index in 0..<Int(count) {
            guard let device = list[index] else { continue }
            var descriptor = libusb_device_descriptor()
            libusb_get_device_descriptor(device, &descriptor)
            if descriptor.idVendor == vendorID,
               productID == 0 || descriptor.idProduct == productID {
                picked = device
                break
            }
        }
        guard let device = picked else { throw Failure.notFound }

        var opened: OpaquePointer?
        rc = libusb_open(device, &opened)
        guard rc >= 0, let handle = opened else {
            throw Failure.libusb("libusb_open", rc)
        }
        self.handle = handle

        try claimBulkInterface(on: device)

        libusb_set_auto_detach_kernel_driver(handle, 1)
        rc = libusb_claim_interface(handle, interfaceNumber)
        guard rc >= 0 else { throw Failure.libusb("libusb_claim_interface", rc) }

        try openSession(id: session)
    }

    public func close() {
        if let handle {
            if interfaceNumber >= 0 { libusb_release_interface(handle, interfaceNumber) }
            libusb_close(handle)
            self.handle = nil
        }
        interfaceNumber = -1
        endpointIn = 0
        endpointOut = 0
    }

    // MARK: - Property I/O

    /// Reads the raw data phase of a property. No decoding.
    public func getProperty(_ code: UInt16) throws -> Data {
        try send(op: Op.getPropValue, params: [UInt32(code)], dataOut: nil) ?? Data()
    }

    /// Writes a property with an arbitrary byte payload.
    public func setProperty(_ code: UInt16, _ data: Data) throws {
        _ = try send(op: Op.setPropValue, params: [UInt32(code)], dataOut: data)
    }

    public func setProperty(_ code: UInt16, uint16 value: UInt16) throws {
        var v = value.littleEndian
        try setProperty(code, Data(bytes: &v, count: 2))
    }

    public func setProperty(_ code: UInt16, uint32 value: UInt32) throws {
        var v = value.littleEndian
        try setProperty(code, Data(bytes: &v, count: 4))
    }

    /// Sends an arbitrary PTP operation. The container plumbing below
    /// already accepts any opcode, so this exposes it for vendor calls —
    /// 0x100E InitiateCapture, 0x9022 GetCapturePreview, the 0x902C/D/E
    /// step family, 0x9020/0x9021 movie, and property writes to codes the
    /// wireless session refuses. That is the point: USB is a known-good
    /// reference environment, so a sequence that works here and fails over
    /// SoftAP isolates the difference to the transport rather than to our
    /// encoding.
    @discardableResult
    public func operation(_ op: UInt16, params: [UInt32] = [],
                          dataOut: Data? = nil) throws -> Data? {
        try send(op: op, params: params, dataOut: dataOut)
    }

    // MARK: - Container plumbing

    private func openSession(id: UInt32) throws {
        _ = try send(op: Op.openSession, params: [id], dataOut: nil)
    }

    /// One PTP transaction: command → optional data-out → optional data-in →
    /// response. Returns the data-in phase's bytes when the camera provides
    /// one; otherwise nil. libusb bulk I/O is synchronous here because these
    /// transactions are short and there is nothing to interleave.
    @discardableResult
    private func send(op: UInt16, params: [UInt32],
                      dataOut: Data?) throws -> Data? {
        let id = transactionID
        transactionID &+= 1

        var command = Data(count: 12 + params.count * 4)
        let length = UInt32(command.count).littleEndian
        withUnsafeBytes(of: length) { command.replaceSubrange(0..<4, with: $0) }
        withUnsafeBytes(of: Self.cmdContainer.littleEndian) { command.replaceSubrange(4..<6, with: $0) }
        withUnsafeBytes(of: op.littleEndian) { command.replaceSubrange(6..<8, with: $0) }
        withUnsafeBytes(of: id.littleEndian) { command.replaceSubrange(8..<12, with: $0) }
        for (index, param) in params.enumerated() {
            withUnsafeBytes(of: param.littleEndian) {
                command.replaceSubrange(12 + index * 4 ..< 12 + index * 4 + 4, with: $0)
            }
        }
        try bulkOut(command)

        if let dataOut {
            var envelope = Data(count: 12 + dataOut.count)
            let dlen = UInt32(envelope.count).littleEndian
            withUnsafeBytes(of: dlen) { envelope.replaceSubrange(0..<4, with: $0) }
            withUnsafeBytes(of: Self.dataContainer.littleEndian) { envelope.replaceSubrange(4..<6, with: $0) }
            withUnsafeBytes(of: op.littleEndian) { envelope.replaceSubrange(6..<8, with: $0) }
            withUnsafeBytes(of: id.littleEndian) { envelope.replaceSubrange(8..<12, with: $0) }
            envelope.replaceSubrange(12..<envelope.count, with: dataOut)
            try bulkOut(envelope)
        }

        var dataIn: Data? = nil
        for _ in 0..<2 {
            let chunk = try bulkIn()
            guard chunk.count >= 12 else { throw Failure.shortRead(chunk.count) }
            let containerType: UInt16 = chunk.withUnsafeBytes {
                $0.load(fromByteOffset: 4, as: UInt16.self).littleEndian
            }
            if containerType == Self.dataContainer {
                // Some cameras split large data phases; keep reading until the
                // declared total length has arrived.
                let totalLength: UInt32 = chunk.withUnsafeBytes {
                    $0.load(as: UInt32.self).littleEndian
                }
                var payload = Data(chunk.dropFirst(12))
                var remaining = Int(totalLength) - chunk.count
                while remaining > 0 {
                    let more = try bulkIn(maxLength: remaining)
                    payload.append(more)
                    remaining -= more.count
                }
                dataIn = payload
                continue
            }
            if containerType == Self.responseContainer {
                let code: UInt16 = chunk.withUnsafeBytes {
                    $0.load(fromByteOffset: 6, as: UInt16.self).littleEndian
                }
                if code == 0x2001 { return dataIn }
                throw Failure.ptp(code)
            }
        }
        throw Failure.libusb("no response container after two reads", -1)
    }

    private func bulkOut(_ data: Data) throws {
        guard let handle else { throw Failure.libusb("no handle", -1) }
        var transferred: Int32 = 0
        let rc: Int32 = data.withUnsafeBytes { raw in
            let mutable = UnsafeMutablePointer<UInt8>(mutating: raw.bindMemory(to: UInt8.self).baseAddress)
            return libusb_bulk_transfer(handle, endpointOut, mutable, Int32(data.count),
                                        &transferred, timeout)
        }
        guard rc >= 0 else { throw Failure.libusb("bulk out", rc) }
    }

    private func bulkIn(maxLength: Int = 16384) throws -> Data {
        guard let handle else { throw Failure.libusb("no handle", -1) }
        var buffer = [UInt8](repeating: 0, count: maxLength)
        var transferred: Int32 = 0
        let rc = libusb_bulk_transfer(handle, endpointIn, &buffer, Int32(maxLength),
                                      &transferred, timeout)
        guard rc >= 0 else { throw Failure.libusb("bulk in", rc) }
        return Data(buffer.prefix(Int(transferred)))
    }

    /// Picks the interface with class 6 (still image) if one exists; otherwise
    /// falls back to the first interface with a bulk in/out pair. Fuji in
    /// vendor-specific mode does not advertise class 6.
    private func claimBulkInterface(on device: OpaquePointer) throws {
        var cfgPtr: UnsafeMutablePointer<libusb_config_descriptor>?
        let rc = libusb_get_active_config_descriptor(device, &cfgPtr)
        guard rc >= 0, let config = cfgPtr else {
            throw Failure.libusb("libusb_get_active_config_descriptor", rc)
        }
        defer { libusb_free_config_descriptor(config) }

        func scan(preferClass6: Bool) -> Bool {
            let interfaceCount = Int(config.pointee.bNumInterfaces)
            let interfaceArray = UnsafeBufferPointer(
                start: config.pointee.interface, count: interfaceCount)
            for interface in interfaceArray {
                let alt = interface.altsetting[0]
                if preferClass6, alt.bInterfaceClass != 6 { continue }
                var epIn: UInt8 = 0, epOut: UInt8 = 0
                let endpoints = UnsafeBufferPointer(
                    start: alt.endpoint, count: Int(alt.bNumEndpoints))
                for endpoint in endpoints {
                    if endpoint.bmAttributes & 0x03 != LIBUSB_TRANSFER_TYPE_BULK.rawValue { continue }
                    if endpoint.bEndpointAddress & 0x80 != 0 { epIn = endpoint.bEndpointAddress }
                    else { epOut = endpoint.bEndpointAddress }
                }
                if epIn != 0, epOut != 0 {
                    self.interfaceNumber = Int32(alt.bInterfaceNumber)
                    self.endpointIn = epIn
                    self.endpointOut = epOut
                    return true
                }
            }
            return false
        }
        if scan(preferClass6: true) { return }
        if scan(preferClass6: false) { return }
        throw Failure.noBulkEndpoints
    }
}
