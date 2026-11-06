import Foundation

/// The camera's call to tethering software. Its first line names the address
/// it was invited from, which the SDK checks against its own.
public enum FujiDiscoveryMessage {
    public static func beacon(host: String) -> [UInt8] {
        Array("DISCOVERY * HTTP/1.1\r\nHOST: \(host)\r\nMX: 5\r\nSERVICE: PCSS/1.0\r\n".utf8) + [0]
    }

    /// Swaps one address for another wherever the message names it as a host,
    /// leaving the camera's own address alone.
    public static func retarget(_ message: Data, from old: String, to new: String) -> Data {
        guard var text = String(data: message, encoding: .isoLatin1) else { return message }
        text = text.replacingOccurrences(of: "NOTIFY \(old)", with: "NOTIFY \(new)")
        text = text.replacingOccurrences(of: "HOST: \(old)", with: "HOST: \(new)")
        return text.data(using: .isoLatin1) ?? message
    }
}
