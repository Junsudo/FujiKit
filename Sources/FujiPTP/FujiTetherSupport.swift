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
    /// One cell of the 117-point grid; the 425-point grid's cells are half as
    /// wide (SDK manual p. 242: h -6 to +6 against -12 to +12 at 4:3).
    public static let pitch117 = 812.0
    private static let sensorWidth = 11648.0, sensorHeight = 8736.0
    /// The cell pitch for the range CapFocusArea gives: past 6 across, 425 points.
    public static func pitch(forH h: ClosedRange<Int>?) -> Double { (h?.upperBound ?? 6) > 6 ? pitch117 / 2 : pitch117 }

    private static func picture(aspect: Double) -> (width: Double, height: Double) {
        aspect >= sensorWidth / sensorHeight ? (sensorWidth, sensorWidth / aspect) : (sensorHeight * aspect, sensorHeight)
    }

    /// The cell under a point given as fractions of the picture.
    public static func cell(x: Double, y: Double, aspect: Double,
                            h: ClosedRange<Int> = -6...6, v: ClosedRange<Int> = -4...4) -> (h: Int, v: Int) {
        let size = picture(aspect: aspect), pitch = pitch(forH: h)
        let column = Int(((x - 0.5) * size.width / pitch).rounded())
        let row = Int(((0.5 - y) * size.height / pitch).rounded())
        return (min(h.upperBound, max(h.lowerBound, column)), min(v.upperBound, max(v.lowerBound, row)))
    }

    /// Where a cell sits, as fractions of the picture.
    public static func point(h: Int, v: Int, aspect: Double, pitch: Double = pitch117) -> (x: Double, y: Double) {
        let size = picture(aspect: aspect)
        return (0.5 + Double(h) * pitch / size.width, 0.5 - Double(v) * pitch / size.height)
    }

    /// One cell as fractions of the picture's width and height.
    public static func cellSize(aspect: Double, pitch: Double = pitch117) -> (w: Double, h: Double) {
        let size = picture(aspect: aspect)
        return (pitch / size.width, pitch / size.height)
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

/// A 286-code PTP device-property array read out of the GFX100RF 1.13 update
/// file's code stream (static analysis, no camera). The count matches our
/// measured "advertises 286 properties in wireless tether", but it is not
/// confirmed that this array is the tether-mode GetDeviceInfo set rather than
/// one of several property arrays in the firmware. Used by fuji-cli ptpscan as
/// a diff lead, not a verdict. Source list: Tools/sdk/gfx100rf_firmware_ptp.txt.
public enum FujiTetherSupport {
    public static let gfx100rfFirmwareProps: Set<Int> = [
        0x5005, 0x5007, 0x500A, 0x500B, 0x500D, 0x500E, 0x500F, 0x5010, 0x5011, 0x5012, 0x5015, 0x501C,
        0xD001, 0xD007, 0xD008, 0xD00A, 0xD00B, 0xD00C, 0xD017, 0xD018, 0xD01B, 0xD01C, 0xD020, 0xD022,
        0xD023, 0xD024, 0xD025, 0xD026, 0xD027, 0xD028, 0xD029, 0xD02A, 0xD02B, 0xD02D, 0xD02E, 0xD030,
        0xD031, 0xD032, 0xD033, 0xD034, 0xD035, 0xD036, 0xD038, 0xD039, 0xD03A, 0xD03B, 0xD03C, 0xD03D,
        0xD03E, 0xD040, 0xD041, 0xD042, 0xD043, 0xD044, 0xD045, 0xD046, 0xD047, 0xD048, 0xD049, 0xD04A,
        0xD04B, 0xD04C, 0xD04D, 0xD04E, 0xD04F, 0xD100, 0xD104, 0xD106, 0xD10A, 0xD10B, 0xD112, 0xD136,
        0xD145, 0xD153, 0xD154, 0xD155, 0xD156, 0xD157, 0xD158, 0xD159, 0xD15A, 0xD15B, 0xD16D, 0xD16E,
        0xD170, 0xD171, 0xD173, 0xD174, 0xD17B, 0xD17E, 0xD17F, 0xD180, 0xD181, 0xD182, 0xD188, 0xD189,
        0xD18A, 0xD18B, 0xD18C, 0xD18D, 0xD1B0, 0xD1B1, 0xD1B2, 0xD1B4, 0xD1B5, 0xD1B6, 0xD1BC, 0xD1BD,
        0xD1BE, 0xD1C2, 0xD1C3, 0xD1C4, 0xD1C5, 0xD1C6, 0xD1C8, 0xD1C9, 0xD201, 0xD207, 0xD208, 0xD209,
        0xD20A, 0xD20B, 0xD20C, 0xD20D, 0xD20E, 0xD211, 0xD212, 0xD215, 0xD216, 0xD21C, 0xD21D, 0xD222,
        0xD223, 0xD224, 0xD225, 0xD226, 0xD227, 0xD228, 0xD229, 0xD22A, 0xD22B, 0xD22C, 0xD22D, 0xD22E,
        0xD22F, 0xD230, 0xD232, 0xD233, 0xD234, 0xD235, 0xD236, 0xD237, 0xD238, 0xD23A, 0xD23B, 0xD23C,
        0xD23E, 0xD23F, 0xD240, 0xD241, 0xD242, 0xD243, 0xD246, 0xD247, 0xD248, 0xD249, 0xD24E, 0xD250,
        0xD254, 0xD255, 0xD257, 0xD258, 0xD259, 0xD25A, 0xD25B, 0xD25C, 0xD25D, 0xD25E, 0xD260, 0xD261,
        0xD262, 0xD263, 0xD264, 0xD265, 0xD266, 0xD267, 0xD268, 0xD269, 0xD26A, 0xD26B, 0xD26C, 0xD26D,
        0xD26E, 0xD26F, 0xD270, 0xD271, 0xD272, 0xD273, 0xD274, 0xD275, 0xD276, 0xD277, 0xD278, 0xD279,
        0xD27A, 0xD27B, 0xD27C, 0xD27D, 0xD27E, 0xD27F, 0xD280, 0xD281, 0xD282, 0xD283, 0xD284, 0xD285,
        0xD286, 0xD287, 0xD288, 0xD289, 0xD28A, 0xD28B, 0xD28C, 0xD28D, 0xD28E, 0xD28F, 0xD290, 0xD291,
        0xD292, 0xD293, 0xD294, 0xD297, 0xD2A0, 0xD2A1, 0xD2A2, 0xD2A3, 0xD2A4, 0xD2A5, 0xD2A8, 0xD2A9,
        0xD2AA, 0xD2AB, 0xD2AC, 0xD2B2, 0xD2B3, 0xD2B6, 0xD304, 0xD305, 0xD306, 0xD307, 0xD310, 0xD320,
        0xD321, 0xD322, 0xD323, 0xD33F, 0xD347, 0xD34A, 0xD34B, 0xD34E, 0xD352, 0xD359, 0xD35E, 0xD35F,
        0xD364, 0xD365, 0xD366, 0xD368, 0xD369, 0xD36A, 0xD36B, 0xD36D, 0xD36E, 0xD36F, 0xD370, 0xD372,
        0xD374, 0xD375, 0xD376, 0xD381, 0xD38A, 0xD38B, 0xD38C, 0xD38D, 0xD38E, 0xD395,
    ]
}

/// Metres from the camera's focus indicator (GetFocusLimiterIndicator, 0 = MOD,
/// 1 = infinity). An estimate, from a model the camera's own numbers support:
/// the indicator is linear in 1/distance, so distance = MOD / (1 - scale). Checked
/// on the GFX100RF 2026-11-13: the depth-of-field width the camera reports is the
/// same (21/1024 at f/4) at every focus position and grows with the f-number (72
/// at f/16), as it does on a dioptre scale; with a 35 mm lens and the 15 um circle
/// of its pixel-basis DOF scale that width puts MOD at 0.21 m, the spec's 0.2 m.
public enum FujiFocusDistance {
    public static let closest = 0.2   // metres, GFX100RF minimum focus distance

    /// Metres for a scale position, or nil for infinity.
    public static func metres(_ scale: Double) -> Double? {
        let rest = 1 - min(1, max(0, scale))
        return rest < 0.004 ? nil : closest / rest
    }

    /// "0.85 m", "2.3 m", "15 m", "∞".
    public static func label(_ scale: Double) -> String {
        guard let m = metres(scale) else { return "∞" }
        if m < 1 { return String(format: "%.2f m", m) }
        if m < 10 { return String(format: "%.1f m", m) }
        return String(format: "%.0f m", m)
    }
}
