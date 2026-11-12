import Foundation

/// Labels for the values the FUJIFILM Camera Control SDK uses for exposure.
/// These are the SDK's own encodings, not PTP property values:
///   shutter   — microseconds on a power-of-two ladder (1/60 = 15625, 1/4000 = 244), -1 = BULB
///   ISO       — plain numbers; negative = AUTO (-10 AUTO, -400 AUTO 400, -1…-4 AUTO slots)
///   aperture  — F number × 100 (280 = f/2.8); 0 = no lens contact, 0xFFFF = AUTO
///   EV bias   — thirds of a stop × 10 (30 = +1, -20 = -2/3)
///   AE mode   — 1 M, 3 A, 4 S, 6 P
public enum XSDKValues {
    /// Nominal third-stop speeds faster than one second, index = thirds above 1".
    private static let fast: [String] = [
        "1\"", "1/1.3", "1/1.6", "1/2", "1/2.5", "1/3", "1/4", "1/5", "1/6", "1/8",
        "1/10", "1/13", "1/15", "1/20", "1/25", "1/30", "1/40", "1/50", "1/60", "1/80",
        "1/100", "1/125", "1/160", "1/200", "1/250", "1/320", "1/400", "1/500", "1/640", "1/800",
        "1/1000", "1/1250", "1/1600", "1/2000", "1/2500", "1/3200", "1/4000", "1/5000", "1/6400", "1/8000",
        "1/10000", "1/12800", "1/16000", "1/20000", "1/25600", "1/32000", "1/40000", "1/51200", "1/64000", "1/80000",
        "1/102400", "1/128000", "1/160000", "1/180000",
    ]
    /// Nominal third-stop speeds of one second and longer, index = thirds below 1".
    private static let slow: [String] = [
        "1\"", "1.3\"", "1.6\"", "2\"", "2.5\"", "3\"", "4\"", "5\"", "6.5\"", "8\"",
        "10\"", "13\"", "15\"", "20\"", "25\"", "30\"", "40\"", "50\"", "60\"",
    ]

    public static func shutterLabel(_ v: Int) -> String {
        if v == -1 { return "BULB" }
        guard v > 0 else { return "—" }
        let thirds = Int((3 * log2(1_000_000.0 / Double(v))).rounded())
        if thirds >= 0 { return thirds < fast.count ? fast[thirds] : "1/\(Int((1_000_000.0 / Double(v)).rounded()))" }
        if -thirds < slow.count { return slow[-thirds] }
        let seconds = Int((Double(v) / 1_000_000).rounded())
        return seconds % 60 == 0 ? "\(seconds / 60)'" : "\(seconds)\""
    }

    public static func isoLabel(_ v: Int) -> String {
        if v > 0 { return "\(v)" }
        if v == -10 { return "AUTO" }
        if (-4)...(-1) ~= v { return "AUTO \(-v)" }
        if v <= -100 { return "AUTO \(-v)" }
        return "\(v)"
    }

    public static func apertureLabel(_ v: Int) -> String {
        if v == 0xFFFF { return "AUTO" }
        if v <= 0 { return "f/--" }
        if v % 100 == 0 { return "f/\(v / 100)" }
        return String(format: "f/%.1f", Double(v) / 100)
    }

    public static func evLabel(_ v: Int) -> String {
        let thirds = v / 10
        if thirds == 0 { return "0" }
        let sign = thirds > 0 ? "+" : "-"
        let whole = abs(thirds) / 3, rest = abs(thirds) % 3
        switch (whole, rest) {
        case (_, 0): return "\(sign)\(whole)"
        case (0, _): return "\(sign)\(rest)/3"
        default: return "\(sign)\(whole) \(rest)/3"
        }
    }

    public static func aeModeLabel(_ v: Int) -> String {
        switch v {
        case 1: return "M"
        case 3: return "A"
        case 4: return "S"
        case 6: return "P"
        default: return "\(v)"
        }
    }

    public static func filmLabel(_ v: Int) -> String {
        let names: [Int: String] = [
            1: "PROVIA", 2: "Velvia", 3: "ASTIA", 4: "PRO Neg. Hi", 5: "PRO Neg. Std",
            6: "Monochrome", 7: "Mono + Ye", 8: "Mono + R", 9: "Mono + G", 10: "Sepia",
            11: "Classic Chrome", 12: "ACROS", 13: "ACROS + Ye", 14: "ACROS + R", 15: "ACROS + G",
            16: "ETERNA", 17: "Classic Neg.", 18: "Bleach Bypass", 19: "Nostalgic Neg.", 20: "REALA ACE",
            0x8000: "Auto",
        ]
        return names[v] ?? "\(v)"
    }

    public static func wbLabel(_ v: Int) -> String {
        let names: [Int: String] = [
            0x0002: "Auto", 0x8020: "Auto White", 0x8021: "Auto Ambience", 0x0004: "Daylight",
            0x0006: "Incandescent", 0x0008: "Underwater", 0x8001: "Fluorescent 1", 0x8002: "Fluorescent 2",
            0x8003: "Fluorescent 3", 0x8006: "Shade", 0x8007: "Kelvin", 0x8008: "Custom 1",
            0x8009: "Custom 2", 0x800A: "Custom 3", 0x800B: "Custom 4", 0x800C: "Custom 5",
        ]
        return names[v] ?? String(format: "0x%04X", v)
    }

    public static func dynamicRangeLabel(_ v: Int) -> String { v == 0xFFFF ? "AUTO" : "DR\(v)" }

    public static func liveSizeLabel(_ v: Int) -> String { [1: "Large", 2: "Medium", 3: "Small"][v] ?? "\(v)" }
    public static func liveQualityLabel(_ v: Int) -> String { [1: "Fine", 2: "Normal", 3: "Basic"][v] ?? "\(v)" }

    /// Named in the SDK by ten times the ratio, numbered out of order.
    public static func liveZoomLabel(_ v: Int) -> String {
        let tenths = [1: 10, 2: 25, 3: 60, 4: 40, 5: 80, 6: 160, 7: 20, 8: 33, 9: 66, 10: 131, 11: 240, 12: 197,
                      13: 83, 14: 170, 15: 68, 16: 140, 17: 120]
        guard let t = tenths[v] else { return "\(v)" }
        return t % 10 == 0 ? "×\(t / 10)" : "×\(t / 10).\(t % 10)"
    }

    /// The liveview zoom codes as magnification, to compare them.
    public static func zoomFactor(_ v: Int) -> Double {
        let tenths = [1: 10, 2: 25, 3: 60, 4: 40, 5: 80, 6: 160, 7: 20, 8: 33, 9: 66, 10: 131, 11: 240, 12: 197,
                      13: 83, 14: 170, 15: 68, 16: 140, 17: 120]
        return Double(tenths[v] ?? 10) / 10
    }

    public static func onOffLabel(_ v: Int) -> String { [1: "On", 2: "Off"][v] ?? "\(v)" }
    public static func eyeAFLabel(_ v: Int) -> String {
        [1: "Off", 2: "Auto", 3: "Right eye first", 4: "Left eye first"][v] ?? "\(v)"
    }
    public static func subjectLabel(_ v: Int) -> String {
        [1: "Off", 2: "Animal", 3: "Bird", 4: "Car", 5: "Motorcycle", 6: "Airplane", 7: "Train"][v] ?? "\(v)"
    }
    public static func exposurePreviewLabel(_ v: Int) -> String {
        [1: "Exposure and WB", 2: "WB only", 3: "Off"][v] ?? "\(v)"
    }
    public static func afModeLabel(_ v: Int) -> String {
        [0x0002: "Multi", 0x8001: "Single point", 0x8002: "Zone", 0x8003: "Wide/Tracking", 0x8004: "All"][v] ?? "\(v)"
    }
    public static func afPriorityLabel(_ v: Int) -> String { [1: "Release", 2: "Focus"][v] ?? "\(v)" }
    public static func captureDelayLabel(_ v: Int) -> String { v == 0 ? "Off" : "\(v / 1000) s" }
    public static func rawCompressionLabel(_ v: Int) -> String {
        [1: "Uncompressed", 2: "Lossless", 3: "Lossy"][v] ?? "\(v)"
    }
    public static func imageSizeLabel(_ v: Int) -> String {
        let names = [1: "S 3:2", 2: "S 16:9", 3: "S 1:1", 4: "M 3:2", 5: "M 16:9", 6: "M 1:1", 7: "L 3:2", 8: "L 16:9", 9: "L 1:1", 10: "S 4:3", 11: "S 65:24", 12: "S 5:4", 13: "S 7:6", 14: "L 4:3", 15: "L 65:24", 16: "L 5:4", 17: "L 7:6", 18: "M 4:3", 19: "M 65:24", 20: "M 5:4", 21: "M 7:6", 22: "L 3:4", 23: "L 17:6", 24: "M 3:4", 25: "M 17:6", 26: "S 3:4", 27: "S 17:6"]
        return names[v] ?? "\(v)"
    }
    /// What the card in a slot is doing, when it is not simply fine.
    public static func mediaProblem(_ v: Int) -> String? {
        [2: "Card is write protected", 3: "No card", 4: "Card needs formatting", 5: "Card error",
         6: "Card folder is full", 7: "Card is full", 9: "Card is not compatible"][v]
    }

    /// What the battery is doing beyond its percentage; nil for a plain level.
    public static func batteryPowerLabel(_ level: Int) -> String? {
        [0xFF: "on USB power", 0x0D: "charging", 0x0E: "charged", 0x0F: "charging error"][level]
    }
    public static func autoPowerOffLabel(_ v: Int) -> String {
        [1: "5 min", 2: "2 min", 3: "Off", 4: "1 min", 5: "30 s", 6: "15 s"][v] ?? "\(v)"
    }
    public static func levelLabel(_ v: Int) -> String { [1: "Off", 2: "2D", 3: "3D"][v] ?? "\(v)" }
    public static func colorSpaceLabel(_ v: Int) -> String { [1: "sRGB", 2: "Adobe RGB"][v] ?? "\(v)" }
    /// SDK_FOCUS_LIMITER: 1 off, 2 the custom one set from the lens position,
    /// 3 and 4 the body's presets.
    public static func focusLimiterLabel(_ v: Int) -> String { [1: "Off", 2: "Custom", 3: "Preset 1", 4: "Preset 2"][v] ?? "\(v)" }

    /// XSDK_GetErrorDetails, XSDK_ERROR_DETAIL_* in XAPI.H (S1 is the half
    /// press). Each is its own bit; the manual says only "the function currently
    /// running". The GFX100RF sets 0x80 (RECORDING in the header) for stills
    /// liveview and never 0x100: 0x80 alone with liveview on, 0x82 with AE-L too.
    public static func busyReason(_ bits: Int) -> String {
        let names: [(Int, String)] = [(0x1, "half-pressed"), (0x2, "AE lock is on"), (0x4, "AF lock is on"), (0x8, "instant AF is running"),
                                      (0x10, "AF-ON is running"), (0x20, "a picture is being taken"), (0x40, "the self-timer is counting"),
                                      (0x80, "liveview or recording is running"), (0x100, "liveview is running"), (0x200, "pictures are still in its memory")]
        let found = names.filter { bits & $0.0 != 0 }.map(\.1)
        return (found.isEmpty ? "another operation" : found.joined(separator: ", ")) + String(format: " (0x%X)", bits)
    }

    /// SetCustomAutoPowerOff: 1 to 254 stand for 10 to 263 seconds by the
    /// manual's words, 255 for never. Steps offered in the menu.
    public static let customAutoPowerOffSteps = [1, 6, 21, 51, 81, 111, 171, 231, 254, 255]
    public static func customAutoPowerOffLabel(_ v: Int) -> String {
        if v == 255 { return "Never" }
        guard (1...254).contains(v) else { return "\(v)" }
        let s = v + 9
        return s % 60 == 0 ? "\(s / 60) min" : s > 60 ? "\(s / 60) min \(s % 60) s" : "\(s) s"
    }
    /// DEPTH-OF-FIELD SCALE, in the order of the camera manual's options
    /// (AF/MF SETTING): 1 pixel basis, 2 film format basis. The SDK writes the
    /// number straight to PTP 0xD028 with no table between.
    public static func dofScaleLabel(_ v: Int) -> String { [1: "Pixel basis", 2: "Film format basis"][v] ?? "\(v)" }
    public static func dateFormatLabel(_ v: Int) -> String { [1: "YY.MM.DD", 2: "DD.MM.YY", 3: "MM/DD/YY"][v] ?? "\(v)" }
    /// TIME DIFFERENCE as one number of minutes. The SDK gives an hour of
    /// -23 to +23 and minutes 0, 15, 30 or 45; the minutes take the hour's side.
    /// How the camera writes -0:30 is not documented; it reads here as hour 0.
    public static func minutesOffset(hour: Int, minute: Int) -> Int { hour * 60 + (hour < 0 ? -minute : minute) }
    public static func hourMinute(_ minutes: Int) -> (hour: Int, minute: Int) { (minutes / 60, abs(minutes % 60)) }
    public static func timeDifferenceLabel(_ v: Int) -> String {
        let (h, m) = hourMinute(v)
        return (v < 0 ? "-" : "+") + "\(abs(h)):" + String(format: "%02d", m)
    }

    /// LOCK > FUNCTION SELECTION, by category and bit, in the SDK manual's
    /// words (4.2.10.40). Only what a body offers is shown.
    public static func lockItemLabel(category: Int, bit: Int) -> String {
        let names: [[Int: String]] = [
            [0x1: "Focus mode", 0x2: "Aperture", 0x4: "Shutter speed", 0x8: "ISO", 0x10: "Exposure compensation",
             0x20: "Drive button", 0x40: "Metering mode", 0x80: "Q button", 0x100: "OIS switch", 0x200: "Program shift",
             0x400: "View mode button", 0x800: "DISP", 0x1000: "AE-L button", 0x2000: "AF-L button", 0x4000: "MF assist",
             0x8000: "Movie record button", 0x10000: "Selector up", 0x20000: "Selector right", 0x40000: "Selector left",
             0x80000: "Selector down", 0x100000: "Fn1", 0x200000: "Fn2", 0x400000: "AF mode", 0x800000: "Face/eye detection",
             0x2000000: "Other shooting menu", 0x4000000: "Format", 0x8000000: "Erase", 0x10000000: "Area, date and time",
             0x20000000: "Reset", 0x40000000: "Silent mode", 0x80000000: "Sound"],
            [0x1: "Screen set-up", 0x2: "Movie record", 0x4: "Color space", 0x10: "White balance", 0x20: "Film simulation",
             0x40: "Focus stick", 0x80: "Focus range selector", 0x100: "Fn3", 0x200: "Fn4", 0x400: "Fn5", 0x800: "Fn10",
             0x1000: "AF-ON", 0x2000: "Touch screen mode", 0x4000: "T-Fn1", 0x8000: "T-Fn2", 0x10000: "T-Fn3", 0x20000: "T-Fn4",
             0x40000: "Sub monitor button", 0x4000000: "Viewfinder selector", 0x8000000: "Image switching lever",
             0x10000000: "Mode dial", 0x20000000: "F dial", 0x40000000: "Fn dial", 0x80000000: "Sub monitor backlight"],
            [0x1: "ISO button", 0x2: "Movie focus mode", 0x4: "Movie AF mode", 0x8: "Other movie menu", 0x10: "Exposure mode",
             0x20: "WB button", 0x40: "Bluetooth pairing", 0x80: "Bluetooth", 0x100: "Subject detection",
             0x200: "Other connection settings", 0x400: "Fm1", 0x800: "Fm2", 0x1000: "Fm3", 0x2000: "Communication set",
             0x4000: "Information display", 0x8000: "Fn6"],
        ]
        guard (1...3).contains(category) else { return "\(bit)" }
        return names[category - 1][bit] ?? String(format: "Item 0x%X", bit)
    }

    public static func functionLockLabel(_ v: Int) -> String { [1: "Unlocked", 2: "All locked", 3: "Selected"][v] ?? "\(v)" }
    public static func viewModeLabel(_ v: Int) -> String {
        [1: "Eye sensor", 2: "EVF only", 3: "LCD only", 4: "EVF + eye sensor", 7: "ERF", 8: "Eye sensor on", 9: "Eye sensor off"][v] ?? "\(v)"
    }
    public static func instantAFLabel(_ v: Int) -> String { [1: "AF-S", 2: "AF-C"][v] ?? "\(v)" }
    public static func signedLabel(_ v: Int) -> String { v > 0 ? "+\(v)" : "\(v)" }
    public static func mfAssistLabel(_ v: Int) -> String {
        let peak = [4: "White low", 5: "White high", 6: "Red low", 7: "Red high",
                    8: "Blue low", 9: "Blue high", 10: "Yellow low", 11: "Yellow high"]
        if v >= 0x1000 {
            if v == 0x1000 { return "Focus meter" }
            return peak[v - 0x1000].map { "Meter + peak \($0.lowercased())" } ?? "Focus map"
        }
        if let p = peak[v] { return "Peaking \(p.lowercased())" }
        return [1: "Standard", 2: "Split image B&W", 3: "Split image color", 12: "Microprism"][v] ?? "\(v)"
    }

    /// The camera's MF assist peaking as colour and level: 0 white, 1 red,
    /// 2 blue, 3 yellow. Nil when the assist is not peaking. The meter
    /// combinations (0x1000 and up) carry the same peaking underneath.
    public static func peaking(_ v: Int) -> (color: Int, high: Bool)? {
        let p = v >= 0x1000 ? v - 0x1000 : v
        guard (4...11).contains(p) else { return nil }
        return ((p - 4) / 2, p % 2 == 1)
    }

    public static func imageFormatLabel(_ v: Int) -> String { [7: "JPEG", 18: "HEIF"][v] ?? "\(v)" }
    public static func rawDepthLabel(_ v: Int) -> String { [1: "14-bit", 2: "16-bit"][v] ?? "\(v)" }
    public static func wideDRLabel(_ v: Int) -> String {
        [0: "Off", 1: "+1", 2: "+2", 3: "+3", 0x8000: "Auto"][v] ?? "\(v)"
    }
    public static func liveRatioLabel(_ v: Int) -> String { [1: "Fixed", 2: "Follows image"][v] ?? "\(v)" }
    public static func frameGuideLabel(_ v: Int) -> String { [1: "Grid 9", 2: "Grid 24"][v] ?? "\(v)" }
    public static func performanceLabel(_ v: Int) -> String {
        [1: "Normal", 2: "Economy", 3: "Boost: low light", 4: "Boost: resolution", 5: "Boost: frame rate",
         6: "Boost: AF", 7: "Boost: afterimage"][v] ?? "\(v)"
    }
    public static func lockButtonLabel(_ v: Int) -> String { [1: "Press to lock", 2: "Switch"][v] ?? "\(v)" }
    public static func surroundLabel(_ v: Int) -> String { [1: "Black", 2: "Semi-transparent", 3: "Line"][v] ?? "\(v)" }
    public static func pixelShiftLabel(_ v: Int) -> String { v == 0 ? "Shortest" : "\(v / 10) s" }
    public static func apertureUnitLabel(_ v: Int) -> String { [1: "T-number", 2: "F-number"][v] ?? "\(v)" }
    public static func meteringLabel(_ v: Int) -> String { [1: "Average", 2: "Center weighted", 3: "Multi", 4: "Center"][v] ?? "\(v)" }
    public static func driveLabel(_ v: Int) -> String {
        [2: "Continuous high", 3: "Continuous low", 4: "Single", 5: "Multiple exposure", 6: "Advanced filter",
         7: "Panorama", 8: "Movie", 9: "HDR", 10: "Bracket AE", 11: "Bracket ISO", 12: "Bracket film",
         13: "Bracket WB", 14: "Bracket DR", 15: "Bracket focus", 16: "Pixel shift",
         17: "Continuous crop", 18: "Pixel shift, fewer frames"][v] ?? "\(v)"
    }

    public static func qualityLabel(_ v: Int) -> String {
        let names = [1: "RAW", 2: "FINE", 3: "NORMAL", 4: "RAW + FINE", 5: "RAW + NORMAL",
                     6: "SUPER FINE", 7: "RAW + SUPER FINE"]
        return names[v] ?? "\(v)"
    }

    /// Settings the SDK counts in tens (sharpness, colour, clarity): 20 → +2.
    public static func tensLabel(_ v: Int) -> String {
        v == 0 ? "0" : (v > 0 ? "+" : "") + "\(v / 10)"
    }

    /// Highlight and shadow tone also have half steps: 15 → +1.5.
    public static func toneLabel(_ v: Int) -> String {
        if v % 10 == 0 { return tensLabel(v) }
        return String(format: "%+.1f", Double(v) / 10)
    }

    public static func noiseReductionLabel(_ v: Int) -> String {
        let names: [Int: String] = [0x5000: "+4", 0x6000: "+3", 0x0000: "+2", 0x1000: "+1", 0x2000: "0",
                                    0x3000: "-1", 0x4000: "-2", 0x7000: "-3", 0x8000: "-4"]
        return names[v] ?? "\(v)"
    }

    public static func grainLabel(_ v: Int) -> String {
        let names: [Int: String] = [1: "Off", 2: "Weak small", 3: "Strong small", 4: "Weak large", 5: "Strong large", 7: "Off"]
        return names[v] ?? "\(v)"
    }

    /// Off / Weak / Strong settings: colour chrome, chrome blue, smooth skin.
    public static func effectLabel(_ v: Int) -> String {
        [1: "Off", 2: "Weak", 3: "Strong"][v] ?? "\(v)"
    }

    public static func focusModeLabel(_ v: Int) -> String {
        [0x0001: "MF", 0x8001: "AF-S", 0x8002: "AF-C"][v] ?? "\(v)"
    }

    public static func errorName(_ code: Int) -> String {
        let names: [Int: String] = [
            0x0000: "NOERR", 0x1001: "SEQUENCE", 0x1002: "PARAM", 0x1003: "INVALID_CAMERA",
            0x1004: "LOADLIB", 0x1005: "UNSUPPORTED", 0x1006: "BUSY", 0x1007: "AF_TIMEOUT",
            0x1008: "SHOOT_ERROR", 0x1009: "FRAME_FULL", 0x1010: "STANDBY", 0x1011: "NODRIVER",
            0x1012: "NO_MODEL_MODULE", 0x1013: "API_NOTFOUND", 0x1014: "API_MISMATCH",
            0x1015: "INVALID_USBMODE", 0x1016: "FORCEMODE_BUSY", 0x1017: "RUNNING_OTHER_FUNCTION",
            0x2001: "COMMUNICATION", 0x2002: "TIMEOUT", 0x2003: "COMBINATION", 0x2004: "WRITEERROR",
            0x2005: "CARDFULL", 0x3001: "HARDWARE", 0x9001: "INTERNAL", 0x9002: "MEMFULL", 0x9100: "UNKNOWN",
        ]
        return names[code] ?? String(format: "0x%04X", code)
    }
}
