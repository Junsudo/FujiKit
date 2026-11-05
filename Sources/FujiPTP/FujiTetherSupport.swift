import Darwin
import Foundation

/// How a banner reads: its colour, not its wording.
public enum NoticeTone: Equatable { case ok, info, warn, error }

public enum FujiNetwork {
    /// Every IPv4 address of one interface. en0 can hold an old address
    /// beside the access point's, so the first is not always the one wanted.
    public static func addresses(of interface: String) -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var found: [String] = []
        var cursor = list
        while let entry = cursor {
            let item = entry.pointee
            cursor = item.ifa_next
            guard String(cString: item.ifa_name) == interface, let address = item.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                found.append(String(cString: host))
            }
        }
        return found
    }
}

public enum FujiHelpers {
    /// A tap on the picture, 0..1 from the top left, as the camera's focus
    /// area: -3..3 each way, with v counting upward.
    public static func tapToFujiGrid(xf: Double, yf: Double) -> (h: Int32, v: Int32) {
        func cell(_ f: Double) -> Int32 {
            let k = Int((max(0.0, min(0.9999, f)) * 7).rounded(.down))
            return Int32(max(-3, min(3, k - 3)))
        }
        return (cell(xf), cell(1 - yf))
    }
}
