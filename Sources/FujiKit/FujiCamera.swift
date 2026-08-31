import CoreBluetooth
import Foundation

/// Which pairing protocol a camera speaks.
public enum FujiVariant: String, Sendable {
    /// Firmware from roughly July 2025 onward. Identified by serial, requires
    /// an encrypted (bonded) link. GFX100RF is this one.
    case secure
    /// Older firmware. The pairing token rides in the advertisement and is
    /// echoed back; no link encryption needed.
    case basic
    case unknown
}

/// A Fujifilm camera seen in a BLE scan.
public struct FujiCamera: Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let variant: FujiVariant
    /// 5-byte serial fragment advertised by secure cameras.
    public let serial: Data?
    /// 4-byte pairing token advertised by basic cameras.
    public let token: Data?
    /// True while the camera sits in pairing-registration mode, which is the
    /// only time a first-time bond can be established.
    public let pairingReady: Bool

    /// Parses an advertisement, returning nil if it isn't a Fujifilm camera.
    ///
    /// CoreBluetooth hands us manufacturer data with the company identifier as
    /// the first two little-endian bytes, so the protocol payload starts at
    /// offset 2.
    public init?(peripheral: CBPeripheral, advertisementData: [String: Any]) {
        guard let raw = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              raw.count >= 2 else { return nil }
        let company = UInt16(raw[0]) | (UInt16(raw[1]) << 8)
        guard company == FujiUUID.companyID else { return nil }

        let payload = Data(raw.dropFirst(2))
        let advertised = Set((advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? [])

        // Payload layout after the type byte:
        //   secure = [type][serial(5)]  -> 6 bytes
        //   basic  = [0x02][token(4)]   -> 5 bytes
        // The advertised service UUID only appears in pairing mode, so length
        // is the more reliable discriminator.
        if payload.count == 6 {
            self.variant = .secure
            self.serial = Data(payload[1..<6])
            self.token = nil
        } else if payload.count == 5, payload.first == 0x02 {
            self.variant = .basic
            self.token = Data(payload[1..<5])
            self.serial = nil
        } else if advertised.contains(FujiUUID.advSecure) {
            self.variant = .secure
            self.serial = payload.count >= 6 ? Data(payload[1..<6]) : nil
            self.token = nil
        } else if advertised.contains(FujiUUID.advBasicCR) || advertised.contains(FujiUUID.advBasicXApp) {
            self.variant = .basic
            self.token = payload.count >= 5 ? Data(payload[1..<5]) : nil
            self.serial = nil
        } else {
            self.variant = .unknown
            self.serial = payload.count >= 6 ? Data(payload[1..<6]) : nil
            self.token = payload.count >= 5 ? Data(payload[1..<5]) : nil
        }

        self.id = peripheral.identifier
        self.name = peripheral.name ?? "(unnamed)"
        self.pairingReady = !advertised.isDisjoint(with: [
            FujiUUID.advSecure, FujiUUID.pairService,
            FujiUUID.advBasicCR, FujiUUID.advBasicXApp,
        ])
    }

    /// Builds an entry for a peripheral obtained from CoreBluetooth's retrieval
    /// APIs rather than a scan. A camera that is already bonded and connected
    /// stops advertising, so it never shows up in a scan and there is no
    /// advertisement to parse — only secure-variant cameras persist a bond, so
    /// that is the safe assumption here.
    public init(retrieved peripheral: CBPeripheral) {
        self.id = peripheral.identifier
        self.name = peripheral.name ?? "(unnamed)"
        self.variant = .secure
        self.serial = nil
        self.token = nil
        self.pairingReady = false
    }

    /// Human-readable serial fragment, e.g. "141E2".
    public var serialText: String? {
        guard let serial else { return nil }
        return String(decoding: serial, as: UTF8.self)
    }

    public var describeLine: String {
        var parts = ["\(name) [\(id.uuidString.prefix(8))] variant=\(variant.rawValue)"]
        if let serialText { parts.append("serial=\(serialText)") }
        if let token { parts.append("token=\(token.map { String(format: "%02x", $0) }.joined())") }
        parts.append(pairingReady ? "PAIRING-READY" : "(not in pairing mode)")
        return parts.joined(separator: "  ")
    }
}

public enum FujiError: LocalizedError {
    case bluetoothUnavailable(String)
    case notConnected
    case cameraNotFound
    case serviceMissing(CBUUID)
    case characteristicMissing(CBUUID)
    case bondingFailed
    case timeout(String)
    case busy(String)

    public var errorDescription: String? {
        switch self {
        case .bluetoothUnavailable(let s): return "Bluetooth unavailable: \(s)"
        case .notConnected: return "Not connected to a camera"
        case .cameraNotFound: return "No Fujifilm camera found"
        case .serviceMissing(let u): return "Service missing: \(u)"
        case .characteristicMissing(let u): return "Characteristic missing: \(u)"
        case .bondingFailed:
            return "Bonding did not complete. Put the camera in PAIRING REGISTRATION "
                 + "and confirm the passkey on both devices."
        case .timeout(let what): return "Timed out: \(what)"
        case .busy(let what): return "Busy: \(what)"
        }
    }
}
