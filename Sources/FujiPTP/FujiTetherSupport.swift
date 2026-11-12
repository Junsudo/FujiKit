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

/// The AF frame's grid on the GFX100RF, measured from FocusPixel in real shots:
/// one cell is 812 of the sensor's 11648 by 8736 pixels, centred, v positive
/// upwards. A crop keeps the pitch and shortens the range, so a position on
/// screen needs the shape of the picture and the camera's own limits.
public enum FujiAFGrid {
    private static let pitch = 812.0, sensorWidth = 11648.0, sensorHeight = 8736.0

    private static func picture(aspect: Double) -> (width: Double, height: Double) {
        aspect >= sensorWidth / sensorHeight ? (sensorWidth, sensorWidth / aspect) : (sensorHeight * aspect, sensorHeight)
    }

    /// The cell under a point given as fractions of the picture.
    public static func cell(x: Double, y: Double, aspect: Double,
                            h: ClosedRange<Int> = -6...6, v: ClosedRange<Int> = -4...4) -> (h: Int, v: Int) {
        let size = picture(aspect: aspect)
        let column = Int(((x - 0.5) * size.width / pitch).rounded())
        let row = Int(((0.5 - y) * size.height / pitch).rounded())
        return (min(h.upperBound, max(h.lowerBound, column)), min(v.upperBound, max(v.lowerBound, row)))
    }

    /// Where a cell sits, as fractions of the picture.
    public static func point(h: Int, v: Int, aspect: Double) -> (x: Double, y: Double) {
        let size = picture(aspect: aspect)
        return (0.5 + Double(h) * pitch / size.width, 0.5 - Double(v) * pitch / size.height)
    }
}

/// The liveview turned by quarter turns clockwise for a camera on its side.
/// Clicks land on the turned picture; the AF grid and face frames live on the
/// sensor's. Points are fractions, (0, 0) at the top left.
public struct FujiTurn: Equatable, Sendable {
    public let quarters: Int
    public init(_ quarters: Int) { self.quarters = ((quarters % 4) + 4) % 4 }
    public var isSideways: Bool { quarters % 2 == 1 }

    /// A point on the turned picture, as the sensor sees it.
    public func toSensor(x: Double, y: Double) -> (x: Double, y: Double) {
        switch quarters {
        case 1: return (y, 1 - x)
        case 2: return (1 - x, 1 - y)
        case 3: return (1 - y, x)
        default: return (x, y)
        }
    }

    /// A point on the sensor's picture, where it shows after the turn.
    public func toDisplay(x: Double, y: Double) -> (x: Double, y: Double) {
        switch quarters {
        case 1: return (1 - y, x)
        case 2: return (1 - x, 1 - y)
        case 3: return (y, 1 - x)
        default: return (x, y)
        }
    }

    /// The sensor picture's width over height, from the turned picture's.
    public func sensorAspect(display: Double) -> Double { isSideways && display > 0 ? 1 / display : display }
}
