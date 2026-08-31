import Foundation

/// Reading and writing camera settings over Wi-Fi rather than the cable.
///
/// Worth having for one reason: over USB on an iPhone, Apple's imaging stack
/// refuses any property the camera did not advertise, which puts the custom
/// setting slots out of reach unless the body is switched to RAW conversion
/// mode. Wireless has no framework in the path at all — the packets are built
/// here — so nothing is in a position to refuse them.
///
/// The camera must be in `WIRELESS TETHER SHOOTING FIXED`, which sits in the
/// same CONNECTION MODE list as the USB modes and replaces whichever one was
/// selected. libfuji describes that mode as carrying the same command set as
/// USB tethered shooting with only the transport differing, which is the
/// reason to expect the slot registers to behave as they do over the cable.
///
/// Untested against the slot block. No public capture of those registers over
/// Wi-Fi exists for any Fujifilm body, so treat a first success here as the
/// measurement rather than a confirmation.
public final class FujiWirelessTether {

    public enum Failure: LocalizedError {
        case notConnected
        case handshakeRefused(String)
        case ptp(UInt16)

        public var errorDescription: String? {
            switch self {
            case .notConnected:
                return "not connected to the camera"
            case .handshakeRefused(let why):
                return why
            case .ptp(let code):
                return String(format: "the camera refused it (0x%04X)", code)
            }
        }
    }

    public private(set) var cameraName = ""
    public var onLog: ((String) -> Void)?

    private let session = FujiXAppSession()
    private var open = false

    public init() {}
    deinit { disconnect() }

    // MARK: - Connecting

    /// Joins the camera and opens a session.
    ///
    /// `interface` matters more than it looks: the camera's own network is
    /// 192.168.0.x, which is also a common home LAN, so on a machine with both
    /// up the routing table will send the camera's address to the house router
    /// instead. Pinning the socket to the Wi-Fi interface sidesteps it.
    public func connect(host: String = "192.168.0.1",
                        clientName: String = "FujiRecipe",
                        interface: String = "en0") throws {
        session.onLog = onLog
        try session.connect(host: host, port: 55740, interface: interface)
        do {
            cameraName = try session.initHandshake(deviceName: clientName)
        } catch {
            session.close()
            // The camera shows the client's name and waits for someone to press
            // OK. A refusal here is usually that, not a broken implementation.
            throw Failure.handshakeRefused(
                "the camera did not accept the connection — check its screen for a "
                + "prompt asking to allow \"\(clientName)\", and that CONNECTION MODE "
                + "is WIRELESS TETHER SHOOTING FIXED")
        }
        try session.openSession()
        open = true
    }

    public func disconnect() {
        session.close()
        open = false
    }

    public var isConnected: Bool { open }

    // MARK: - Settings

    /// Reads a property, decoding it with the sign the camera meant.
    public func getProperty(_ code: UInt16, dataType: UInt16? = nil) throws -> Int64 {
        guard open else { throw Failure.notConnected }
        let data = try session.getProp(code)
        return FujiPTPClient.decodeInt(data, dataType: dataType ?? fujiSDKPropertyTypes[code])
    }

    public func getRawProperty(_ code: UInt16) throws -> Data {
        guard open else { throw Failure.notConnected }
        return try session.getProp(code)
    }

    /// Writes a property. Read it back afterwards: a value the camera will not
    /// take in its present state is refused rather than clamped.
    public func setProperty(_ code: UInt16, value: Int64, dataType: UInt16) throws {
        guard open else { throw Failure.notConnected }
        try session.setProp(code, payload: FujiPTPClient.encodeInt(value, dataType: dataType))
    }

    /// Writes a PTP string, such as a custom slot's name: a one-byte count of
    /// UTF-16 code units including the terminator, then the units themselves.
    public func setStringProperty(_ code: UInt16, value: String) throws {
        guard open else { throw Failure.notConnected }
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
            payload.append(0); payload.append(0)
        }
        try session.setProp(code, payload: payload)
    }

    // MARK: - Custom setting slots

    /// Points the slot cursor at one of C1–C7.
    ///
    /// Everything in the block at 0xD18E–0xD1A5 is read and written through
    /// this cursor, and the camera holds whatever was last written to it — so
    /// it says where the app pointed, not where the body is.
    public func selectSlot(_ slot: Int64) throws {
        try setProperty(0xD18C, value: slot, dataType: 4)
    }

    /// Reads a whole stored slot.
    public func readSlot(_ slot: Int64) throws -> [(code: UInt16, value: Int64?)] {
        try selectSlot(slot)
        return (UInt16(0xD18E)...UInt16(0xD1A5)).map { code in
            (code, try? getProperty(code))
        }
    }

    /// Whether the slot registers answer over this transport at all.
    ///
    /// The question this whole file exists to settle. Reading the cursor back
    /// is not enough — that register is advertised over USB too — so this
    /// reads one register from the block itself.
    public func slotBlockReachable() -> Bool {
        (try? getProperty(0xD192)) != nil
    }
}
