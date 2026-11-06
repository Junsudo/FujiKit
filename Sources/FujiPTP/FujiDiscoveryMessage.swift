import Foundation

/// The invitation that makes a camera in wireless tether mode call back.
public enum FujiDiscoveryMessage {
    public static func beacon(host: String) -> [UInt8] {
        Array("DISCOVERY * HTTP/1.1\r\nHOST: \(host)\r\nMX: 5\r\nSERVICE: PCSS/1.0\r\n".utf8) + [0]
    }
}
