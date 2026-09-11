import Foundation
import ImageCaptureCore

/// A camera visible over USB.
public struct FujiUSBCamera: Identifiable, Sendable {
    public let id: Int
    public let name: String
    /// The framework object. Not `Sendable`, so it is deliberately not exposed
    /// beyond the client that owns it.
    let device: ICCameraDevice

    init(index: Int, device: ICCameraDevice) {
        self.id = index
        self.name = device.name ?? "Camera"
        self.device = device
    }

    public var describeLine: String { "\(name)" }
}

/// One file on the card.
public struct FujiPTPFile: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let size: Int64
    public let created: Date?
    /// True for Fujifilm's raw format, which is what makes the file large.
    public var isRaw: Bool { name.lowercased().hasSuffix(".raf") }

    let file: ICCameraFile

    init(_ file: ICCameraFile) {
        self.file = file
        self.name = file.name ?? "unnamed"
        self.id = file.name ?? UUID().uuidString
        self.size = Int64(file.fileSize)
        self.created = file.creationDate
    }

    public var sizeText: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

public enum FujiPTPError: LocalizedError {
    case notConnected
    case noCamera
    case timeout(String)
    case ptpFailed(UInt16)
    /// The caller's `shouldContinue` said stop: the transfer unwound between
    /// chunks with the stream still in sync. Not a camera failure.
    case cancelled
    /// The command channel is held by an object transfer and the requested
    /// operation (liveview entry) refuses to queue behind it.
    case busy(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected: return "No open camera session"
        case .noCamera:
            return "No camera found. Connect it by USB and set CONNECTION MODE "
                 + "to USB CARD READER."
        case .timeout(let what): return "Timed out: \(what)"
        case .ptpFailed(let code): return String(format: "Camera refused the command (0x%04X)", code)
        case .cancelled: return "Cancelled"
        case .busy(let what): return "Camera channel busy: \(what)"
        }
    }
}

/// PTP operation and property codes confirmed against a GFX100RF over USB.
public enum FujiPTPCode {
    // Standard operations.
    public static let getDevicePropDesc: UInt16 = 0x1014
    public static let getDevicePropValue: UInt16 = 0x1015
    public static let setDevicePropValue: UInt16 = 0x1016
    public static let initiateCapture: UInt16 = 0x100E

    // Properties worth surfacing. The exposure trio is read-only whenever the
    // body's physical dials own it — the camera advertises that by shrinking
    // the property's allowed-value list to the single current value.
    public static let whiteBalance: UInt16 = 0x5005
    public static let fNumber: UInt16 = 0x5007
    public static let focusMode: UInt16 = 0x500A
    public static let exposureMeteringMode: UInt16 = 0x500B
    public static let exposureTime: UInt16 = 0x500D
    public static let exposureProgramMode: UInt16 = 0x500E
    public static let exposureIndex: UInt16 = 0x500F      // ISO
    public static let exposureBiasCompensation: UInt16 = 0x5010

    // Fujifilm vendor properties.
    public static let filmSimulation: UInt16 = 0xD001
    public static let dRangeMode: UInt16 = 0xD007
    public static let colorMode: UInt16 = 0xD008
    public static let noiseReduction: UInt16 = 0xD01C
    public static let grainEffect: UInt16 = 0xD023
    public static let highlightTone: UInt16 = 0xD320
    public static let shadowTone: UInt16 = 0xD321
}
