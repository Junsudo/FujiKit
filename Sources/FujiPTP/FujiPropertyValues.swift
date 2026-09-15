import Foundation

/// Human-readable meanings for PTP property values on a GFX100RF.
///
/// Two kinds of evidence back these:
///
/// * **Correlated** — the camera's PTP value was read at the same moment a frame
///   was shot, and exiftool decoded that frame's maker notes. e.g. PTP
///   FilmSimulation 11 sat alongside "Classic Chrome", WhiteBalance 32800
///   alongside "Auto (white priority)", DriveMode 4 alongside "Single".
/// * **Structural** — the allowed-value list is self-describing. Clarity reports
///   -50…50 in tens, WB Shift -9…9 in ones; those are the numbers Fujifilm shows
///   in its own menus, so they need no lookup at all.
///
/// Anything not listed here should be shown as its raw number rather than
/// guessed at: a wrong label is worse than an honest integer.
public enum FujiPropertyValues {

    /// How a property's values should be presented.
    public enum Presentation {
        /// Discrete named options, e.g. film simulations.
        case named([Int64: String])
        /// A signed scale the camera already reports in display units.
        case scale(unit: String)
        /// Evenly-spaced internal steps around a centre that displays as zero,
        /// e.g. NoiseReduction counts 0…32768 in 4096s with 8192 meaning 0.
        case steps(centre: Int64, step: Int64)
        /// Camera counts in a multiple of the number its menu shows, e.g. colour
        /// runs -40…40 for a displayed -4…+4.
        case divided(by: Int64)
        /// PTP FNumber: uint16 in hundredths of an f-stop (400 → f/4.0).
        case fnumber
        /// PTP ExposureTime: uint32 in 100 μs units (10 = 1/1000 s, 2500 = 1/4 s).
        /// Under 1 s displays as `1/N`, otherwise as decimal seconds.
        case shutter
        /// PTP ExposureBiasCompensation: int16 in APEX/1000 (333 → +1/3 EV).
        case ev1000
        /// PTP FocalLength: uint32 in mm × 100 (2300 → 23 mm).
        case focalLength
        /// PTP ExposureIndex (ISO): uint32, but Fuji encodes Auto as
        /// 0x40000000 | value and extended ISO as 0x80000000 | value.
        case iso
        /// Fuji FocusMode enum on GFX100RF (0x500A): 32769=S, 32770=C, 1=M.
        case focusMode
        /// Battery icon index — small integer (0..n) rendered as N bars.
        case battery
        /// SD card remaining shot count (uint32) — displayed with thousands sep.
        case shotsRemaining
        /// Movie recording time remaining in seconds — displayed as m:ss.
        case secondsRemaining
        /// No mapping known — show the raw value.
        case raw
    }

    /// Film simulations. 11 = Classic Chrome is correlated against a real frame;
    /// the rest follow Fujifilm's menu order, so treat any single label as
    /// provisional until it too has been seen in a file's metadata.
    public static let filmSimulation: [Int64: String] = [
        1: "PROVIA / Standard",
        2: "Velvia / Vivid",
        3: "ASTIA / Soft",
        4: "Monochrome",
        5: "Sepia",
        6: "PRO Neg. Hi",
        7: "PRO Neg. Std",
        8: "Monochrome + Ye filter",
        9: "Monochrome + R filter",
        10: "Monochrome + G filter",
        11: "Classic Chrome",
        12: "ACROS",
        13: "ACROS + Ye filter",
        14: "ACROS + R filter",
        15: "ACROS + G filter",
        16: "ETERNA / Cinema",
        17: "Classic Neg.",
        18: "Bleach Bypass",
        19: "Nostalgic Neg.",
        20: "REALA ACE",
    ]

    /// Correlated: 32800 was reported while the frame recorded
    /// "Auto (white priority)".
    /// Correlated: 32800 was reported while the frame recorded
    /// "Auto (white priority)". That entry is measured; the rest follow the
    /// vendor list published for these bodies, which places the fluorescent
    /// group at 32769–32771 and colour temperature at 32775 — not the menu
    /// order an earlier guess here assumed. Anything unverified is worth
    /// checking against a frame before trusting a label over the raw number.
    /// GFX100RF XApp advertises exactly 12 WB modes in its 0x902B enum:
    /// [2, 4, 0x8006, 0x8001-0x8003, 6, 0x800A-0x800E]. Notably ABSENT:
    /// 0x8007 colour-temperature mode (Kelvin control impossible over
    /// wireless) and the old 0x8008/0x8009/0x8020/0x8021 codes (32776
    /// reverted, 32800/32801 refused 0x201C live). 0x800A-0x800E labels
    /// are positional (Custom 1-3 then the two AWB variants, matching the
    /// camera's menu order) — pick one and check the camera screen to
    /// confirm.
    public static let whiteBalance: [Int64: String] = [
        2: "Auto",
        4: "Daylight",
        6: "Incandescent",
        8: "Underwater",
        32769: "Fluorescent 1",
        32770: "Fluorescent 2",
        32771: "Fluorescent 3",
        32774: "Shade",
        32775: "Colour temperature",
        32778: "Custom 1",
        32779: "Custom 2",
        32780: "Custom 3",
        32781: "Auto (white priority)",
        32782: "Auto (ambience priority)",
    ]

    /// Image quality — official Fuji SDK enum (SDK 1.34.1.0 XAPIOpt.H:571-585,
    /// SDK_IMAGEQUALITY_*). Replaces an earlier empirically-guessed table
    /// that mislabelled several values.
    public static let imageQuality: [Int64: String] = [
        1: "RAW",
        2: "FINE",
        3: "NORMAL",
        4: "RAW + FINE",
        5: "RAW + NORMAL",
        6: "SUPER FINE",
        7: "RAW + SUPER FINE",
    ]

    /// Image size + aspect ratio — official SDK enum (XAPIOpt.H:542-568,
    /// SDK_IMAGESIZE_*), identical to the PTP 0xD241 wire values. Decodes
    /// every value observed live on the GFX100RF (current 9 = L 1:1;
    /// accepted 10/14/16/17 = S 4:3 / L 4:3 / L 5:4 / L 7:6).
    public static let imageSizeAspect: [Int64: String] = [
        1: "S 3:2",    2: "S 16:9",   3: "S 1:1",
        4: "M 3:2",    5: "M 16:9",   6: "M 1:1",
        7: "L 3:2",    8: "L 16:9",   9: "L 1:1",
        10: "S 4:3",   11: "S 65:24", 12: "S 5:4",  13: "S 7:6",
        14: "L 4:3",   15: "L 65:24", 16: "L 5:4",  17: "L 7:6",
        18: "M 4:3",   19: "M 65:24", 20: "M 5:4",  21: "M 7:6",
        22: "L 3:4",   23: "L 17:6",
        24: "M 3:4",   25: "M 17:6",
        26: "S 3:4",   27: "S 17:6",
    ]

    /// Battery capacity — official SDK enum (XAPIOpt.H:1263-1279,
    /// SDK_POWERCAPACITY_*). NOT a linear 0..N scale: wire 0xD242 = 10 is
    /// SDK_POWERCAPACITY_60 = 60 % — which is why "v/10 → 100%" was wrong.
    /// Interpreted as BANDS, not points: user measured 35% actual while the
    /// wire reported 8 — which fits SDK_POWERCAPACITY_20 read as the
    /// [20–40%) band. The SDK names are the band's lower edge.
    public static let batteryCapacity: [Int64: String] = [
        0x00: "EMPTY",
        0x01: "critical",
        0x02: "very low",
        0x03: "half",
        0x04: "full (icon)",
        0x05: "high",
        0x07: "<20% ⚠︎",
        0x08: "20–40%",
        0x09: "40–60%",
        0x0A: "60–80%",
        0x0B: "80–100%",
        0x0C: "100%",
        0x0D: "charging",
        0x0E: "full (charged)",
        0x0F: "charge error",
        0x10: "unknown",
        0xFF: "DC power",
    ]

    /// Percent equivalents for the battery enum where one is defined.
    public static func batteryPercentFromEnum(_ v: Int64) -> Int? {
        switch v {
        case 0x00: return 0
        case 0x01: return 3
        case 0x02: return 8
        case 0x03: return 50
        case 0x04, 0x0E: return 100
        case 0x05: return 80
        case 0x07: return 15
        case 0x08: return 20
        case 0x09: return 40
        case 0x0A: return 60
        case 0x0B: return 80
        case 0x0C: return 100
        default: return nil
        }
    }

    /// MF assist modes — official SDK enum (XAPIOpt.H:1079-1101).
    public static let mfAssistMode: [Int64: String] = [
        0x0001: "Standard",
        0x0002: "Split B&W",
        0x0003: "Split colour",
        0x0004: "Peak white L",  0x0005: "Peak white H",
        0x0006: "Peak red L",    0x0007: "Peak red H",
        0x0008: "Peak blue L",   0x0009: "Peak blue H",
        0x000A: "Peak yellow L", 0x000B: "Peak yellow H",
        0x000C: "Microprism",
        0x1000: "Focus meter",
        0x1004: "Meter+wht L", 0x1005: "Meter+wht H",
        0x1006: "Meter+red L", 0x1007: "Meter+red H",
        0x1008: "Meter+blu L", 0x1009: "Meter+blu H",
        0x100A: "Meter+yel L", 0x100B: "Meter+yel H",
        0x100C: "Focus map B&W",
        0x100D: "Focus map colour",
    ]

    /// Liveview punch-in zoom — official SDK enum (XAPIOpt.H:615-631,
    /// SDK_THROUGH_ZOOM_* — name suffix is magnification × 10).
    public static let throughImageZoom: [Int64: String] = [
        0x0001: "×1.0",  0x0002: "×2.5",  0x0003: "×6.0",  0x0004: "×4.0",
        0x0005: "×8.0",  0x0006: "×16",   0x0007: "×2.0",  0x0008: "×3.3",
        0x0009: "×6.6",  0x000A: "×13.1", 0x000B: "×24",   0x000C: "×19.7",
        0x000D: "×8.3",  0x000E: "×17",   0x000F: "×6.8",  0x0010: "×14",
        0x0011: "×12",
    ]

    /// Drive / release mode (0xD201). Three-way source conflict — the old
    /// 11-entry table here matched NO source. What is solid: wire value 4
    /// was MEASURED on this body while the frame recorded "Single", which
    /// matches the SDK generic (S=4) and GFX100RF.h (S=0x0004) and
    /// contradicts libgphoto2's fuji_releasemode (4=Self-timer there).
    /// The rest is GFX100RF.h body-specific (SDK API level; wire match
    /// unproven): CL=0x1000, CH=0x10F0, BKT=0x4000, MOVIE=0x0008. TEST
    /// writes these as discriminators; the camera's own 0x902B enum
    /// settles it if the prop is exposed.
    public static let driveMode: [Int64: String] = [
        4: "Single",
        0x1000: "Continuous Low (CL)",
        0x10F0: "Continuous High (CH)",
        0x4000: "Bracketing",
        0x0008: "Movie",
    ]

    /// Three-step effects. Fujifilm labels these Off / Weak / Strong.
    /// Correct for ChromeFXBlue (0xD030) and SmoothSkin (0xD189) —
    /// SDK_COLORCHROME_BLUE_* / SDK_SMOOTHSKIN_EFFECT_* are 1/2/3
    /// Off/Weak/Strong (XAPIOpt.H:955-962). NOT for FaceDetect: see
    /// sdkOnOff.
    public static let offWeakStrong: [Int64: String] = [
        1: "Off", 2: "Weak", 3: "Strong",
    ]

    /// SDK generic two-state: SDK_ON=1, SDK_OFF=2 (XAPIOpt.H:1620-1621).
    /// Inversion trap — 1 means ON, and 0 is off-enum (silently dropped).
    /// Used by FaceDetect (0xD020, SDK_FACE_DETECTION_ON/OFF is exactly
    /// this pair), LongExposureNR (0xD322) and Full-time MF (0xD323):
    /// none of these are three-level or zero-based, which is what the
    /// old tables assumed.
    public static let sdkOnOff: [Int64: String] = [1: "On", 2: "Off"]

    /// Noise reduction, measured by setting each value and reading the frame it
    /// produced. The order is not monotonic — 0 is +2 and 20480 is +4 — so this
    /// could never have been inferred from the numbers alone.
    public static let noiseReduction: [Int64: String] = [
        0: "+2 (strong)",
        4096: "+1 (medium strong)",
        8192: "0 (normal)",
        12288: "-1 (medium weak)",
        16384: "-2 (weak)",
        20480: "+4 (strongest)",
        24576: "+3 (very strong)",
        28672: "-3 (very weak)",
        32768: "-4 (weakest)",
    ]

    /// Grain, measured frame by frame. One property drives two metadata fields
    /// (roughness and size), which is why the list is five entries rather than a
    /// plain on/off.
    public static let grainEffect: [Int64: String] = [
        1: "Off",
        2: "Weak, small",
        3: "Strong, small",
        4: "Weak, large",
        5: "Strong, large",
    ]

    /// Colour Chrome Effect. Note the SDK calls this property "Shadowing", but
    /// frames shot at each value record it as ColorChromeEffect — the measured
    /// behaviour is what the UI should follow.
    public static let colourChromeEffect: [Int64: String] = [
        1: "Off", 2: "Weak", 3: "Strong",
    ]

    /// Dynamic Range (0xD007) — direct values plus a sentinel for AUTO.
    /// Source: workflow find-advanced-fuji-features / libgphoto2 config.c.
    public static let dynamicRange: [Int64: String] = [
        100: "DR100 %",
        200: "DR200 %",
        400: "DR400 %",
        65535: "DR AUTO",
    ]

    /// D-Range Priority (0xD02E, header calls it WideDynamicRange).
    /// 0=Off, 1=Weak, 2=Strong, 0x8000=Auto (measured on X-Trans IV+/GFX).
    /// Write constraint: must be 0 before writing highlight tone (0xD320) or
    /// shadow tone (0xD321) — otherwise camera returns 0x201C.
    public static let drPriority: [Int64: String] = [
        0: "Off",
        1: "Weak",
        2: "Strong",
        32768: "Auto",
    ]

    /// Image aspect ratio (0xD241). GFX100RF supports 3:2 native + 4:3/1:1/
    /// 16:9/65:24/17:6/5:4/7:6 in-camera crops. Values from vcam sample
    /// (payload_d241 = 0x0a for 3:2) plus SDK enum names.
    public static let aspectRatio: [Int64: String] = [
        0x0A: "3:2",
        0x0B: "16:9",
        0x0C: "1:1",
        0x0D: "4:3",
        0x0E: "65:24",
        0x0F: "5:4",
        0x10: "7:6",
        0x11: "17:6",
    ]

    /// AE Lock mode (0xD213). Off / AE / AE+AF.
    public static let aeLockMode: [Int64: String] = [
        0: "Off", 1: "AE lock", 2: "AE+AF lock",
    ]

    /// Focus point density (0xD025). Value = point count code, per
    /// libgphoto2 config.c fuji_focuspoints[].
    public static let focusPointDensity: [Int64: String] = [
        1: "91 pts (7×13)",
        2: "325 pts (13×25)",
        3: "117 pts (9×13)",
        4: "425 pts (17×25)",
    ]

    /// Generic Off / On enum. Used by Full-time MF (0xD323) and any other
    /// two-state Fuji property we haven't measured a distinct table for.
    public static let offOn: [Int64: String] = [0: "Off", 1: "On"]

    /// Focus scale unit (0xD35F). Metric vs Imperial for the MF scale bar.
    public static let focusScaleUnit: [Int64: String] = [
        1: "Meters", 2: "Feet",
    ]

    /// Priority mode (0xD207). NOT AF-vs-release priority (that was the
    /// wrong concept): XSDK_PRIORITY_CAMERA=1 / XSDK_PRIORITY_PC=2
    /// (XAPI.H:269-271), same pair libgphoto2's fuji prepare-capture
    /// writes (d38c=1 then d207=2, teardown d207=1) — which is exactly
    /// our claimAppOwnership/releaseAppOwnership sequence.
    public static let priorityMode: [Int64: String] = [
        1: "Camera",
        2: "PC control",
    ]

    /// Capture action (0xD208, SDK "Shoot / SelectCaptureFunction"). The
    /// value is a command, not a state: libgphoto2 writes it and then sends
    /// 0x100E InitiateCapture(0,0) to execute it. Source: libgphoto2 2.5.34
    /// camlibs/ptp2/config.c fuji_action[] plus the D208 comment block, whose
    /// SDK names are quoted here. Verified there on X-T2/X-T3/X-T4/X-H1/
    /// GFX100/GFX50R/X-Pro2 over USB.
    ///
    /// Sequences libgphoto2 runs:
    ///   still : 0x0200 → poll 0xD209 until ≠1 (2 ok, 3 no focus) → 0x0304
    ///   bulb  : 0x0200 → poll 0xD209 → 0x0500 → wait → 0x000C
    ///   AF-ON : 0x9300 → poll 0xD209 → 0x0005   (X-Pro2: 0x9100 → 0x0001)
    ///   MF AF : 0xA000 → 0x0006
    ///   no AF : 0x0004 cancels S1 after a 0xD209 = 3
    ///
    /// On the GFX100RF over XApp wireless the 0x0304 / 0x0500 / 0x000C writes
    /// are ACKed but inert for stills (see App.swift bulb); the BLE release is
    /// what fires. Keep this table for USB and for reading the value back.
    public static let captureAction: [Int64: String] = [
        0x0304: "Shoot (S2→S0)",
        0x0300: "Shoot (S2)",
        0x0200: "AF (S1)",
        0x0004: "Cancel S1",
        0x0104: "Idle (power-on default)",
        0x0500: "Bulb start",
        0x0400: "Bulb start (alt)",
        0x000C: "Bulb end",
        0x0600: "1-push AF",
        0x9300: "AF-ON press",
        0x0005: "AF-ON release",
        0x9100: "AF-ON press (X-Pro2)",
        0x0001: "AF-ON release (X-Pro2)",
        0xA000: "AF in MF press",
        0x0006: "AF in MF release",
        0x9000: "Webcam start",
        0x0002: "Webcam end",
        0x9200: "Unknown 0x9200",
        0x0040: "Unknown 0x0040",
        0x0804: "Unknown 0x0804",
        0x0080: "Unknown 0x0080",
        0x8000: "Auto WB (unconfirmed)",
        0x000E: "Unknown 0x000E",
    ]

    /// Every 0x500D ExposureTime wire value Fuji bodies accept, in the
    /// microsecond encoding, with the label the camera displays. Source:
    /// libgphoto2 2.5.34 config.c fuji_new_shutterspeed[] (X-T4 era, verified
    /// on this body for 7812 = 1/125 and 976 = 1/1000). Sub-second values are
    /// 1e6/nominal rounded down, so 1/640 is 1550 and never 1562. Above 60 s
    /// the encoding switches to 64000000 + 30 per stop.
    public static let exposureTimeTable: [Int64: String] = [
        0xFFFF_FFFF: "BULB",
        64_000_180: "60m", 64_000_150: "30m", 64_000_120: "15m", 64_000_090: "8m",
        64_000_060: "4m", 64_000_030: "2m", 64_000_000: "60s",
        50_796_833: "50s", 40_317_473: "40s", 32_000_000: "30s", 25_398_416: "25s",
        20_158_736: "20s", 16_000_000: "15s", 12_699_208: "13s", 10_079_368: "10s",
        8_000_000: "8s", 6_349_604: "6s", 5_039_684: "5s", 4_000_000: "4s",
        3_174_802: "3s", 2_519_842: "2.5s", 2_000_000: "2s", 1_587_401: "1.6s",
        1_259_921: "1.3s", 1_000_000: "1s", 793_700: "0.8s", 629_960: "0.6s",
        500_000: "1/2", 396_850: "0.4s", 314_980: "1/3", 250_000: "1/4",
        198_425: "1/5", 157_490: "1/6", 125_000: "1/8", 99_212: "1/10",
        78_745: "1/13", 62_500: "1/15", 49_606: "1/20", 39_372: "1/25",
        31_250: "1/30", 24_803: "1/40", 19_686: "1/50", 15_625: "1/60",
        12_401: "1/80", 9_843: "1/100", 7_812: "1/125", 6_200: "1/160",
        4_921: "1/200", 3_906: "1/250", 3_100: "1/320", 2_460: "1/400",
        1_953: "1/500", 1_550: "1/640", 1_230: "1/800", 976: "1/1000",
        775: "1/1250", 615: "1/1600", 488: "1/2000", 387: "1/2500",
        307: "1/3200", 244: "1/4000", 193: "1/5000", 153: "1/6400",
        122: "1/8000", 96: "1/10000", 76: "1/13000", 61: "1/16000",
        48: "1/20000", 38: "1/25000", 30: "1/32000",
    ]

    /// `exposureTimeTable` keys from BULB down to 1/32000 — the order a
    /// shutter picker lists them.
    public static let exposureTimeOrder: [Int64] = {
        let long = exposureTimeTable.keys.filter { $0 >= 64_000_000 && $0 != 0xFFFF_FFFF }.sorted(by: >)
        let rest = exposureTimeTable.keys.filter { $0 < 64_000_000 }.sorted(by: >)
        return [0xFFFF_FFFF] + long + rest
    }()

    /// How to present each property. Codes are GFX100RF (SDK bundle FF0021API).
    /// The order a named property's values should be listed in a picker —
    /// by meaning (magnification, strength, size), never by SDK wire code.
    /// nil when the property has no named table.
    public static func displayOrder(for code: UInt16) -> [Int64]? {
        switch code {
        case 0xD001: return filmSimulation.keys.sorted()          // Fujifilm menu order
        case 0x5005: return [2, 32781, 32782, 4, 32774, 32769, 32770, 32771, 6, 8, 32775, 32778, 32779, 32780]
        case 0xD018: return [7, 4, 5, 1, 6, 2, 3]                 // RAW+SF, RAW+F, RAW+N, RAW, SF, F, N
        case 0xD201: return [4, 0x1000, 0x10F0, 0x4000, 8]        // Single, CL, CH, BKT, Movie
        case 0xD030, 0xD189: return offWeakStrong.keys.sorted()
        case 0xD029: return colourChromeEffect.keys.sorted()
        case 0xD023: return grainEffect.keys.sorted()
        case 0xD01C: return [20480, 24576, 0, 4096, 8192, 12288, 16384, 28672, 32768]  // +4 … -4
        case 0xD007: return [100, 200, 400, 65535]
        case 0xD02E: return [0, 1, 2, 32768]
        case 0xD241:                                            // by size L/M/S, then ratio
            let ratio: [String: Int] = ["3:2": 0, "4:3": 1, "1:1": 2, "5:4": 3, "7:6": 4, "16:9": 5, "65:24": 6, "17:6": 7, "3:4": 8]
            return imageSizeAspect.keys.sorted { a, b in
                let la = imageSizeAspect[a]!, lb = imageSizeAspect[b]!
                let sa = "LMS".firstIndex(of: la.first!)!.utf16Offset(in: "LMS"), sb = "LMS".firstIndex(of: lb.first!)!.utf16Offset(in: "LMS")
                if sa != sb { return sa < sb }
                return (ratio[String(la.dropFirst(2))] ?? 99) < (ratio[String(lb.dropFirst(2))] ?? 99)
            }
        case 0xD026: return mfAssistMode.keys.sorted()
        case 0xD01B:                                            // by magnification
            return throughImageZoom.keys.sorted { a, b in
                (Double(throughImageZoom[a]!.dropFirst()) ?? 0) < (Double(throughImageZoom[b]!.dropFirst()) ?? 0)
            }
        case 0xD020, 0xD322, 0xD323: return [1, 2]                // On, Off
        case 0xD213: return [0, 1, 2]
        case 0xD025: return [1, 3, 2, 4]                          // 91, 117, 325, 425 points
        case 0xD35F: return [1, 2]
        case 0xD207: return [1, 2]
        case 0xD208: return [0x0304, 0x0300, 0x0200, 0x0004, 0x0500, 0x000C, 0x0600,
                             0x9300, 0x0005, 0xA000, 0x0006, 0x0104]   // shoot, AF, bulb, AF-ON, MF, idle
        case 0x500D: return exposureTimeOrder
        default: return nil
        }
    }

    /// `values` (from the camera's enum or a table) in display order; values
    /// the order does not know keep their relative position at the end.
    public static func sortedForDisplay(code: UInt16, values: [Int64]) -> [Int64] {
        guard let order = displayOrder(for: code) else { return values }
        var rank: [Int64: Int] = [:]
        for (i, v) in order.enumerated() { rank[v] = i }
        let known = values.filter { rank[$0] != nil }.sorted { rank[$0]! < rank[$1]! }
        let unknown = values.filter { rank[$0] == nil }
        return known + unknown
    }

    public static func presentation(for code: UInt16) -> Presentation {
        switch code {
        case 0xD001: return .named(filmSimulation)
        case 0x5005: return .named(whiteBalance)
        case 0xD018: return .named(imageQuality)
        case 0xD201: return .named(driveMode)
        case 0xD030: return .named(offWeakStrong)      // Colour Chrome FX Blue
        case 0xD029: return .named(colourChromeEffect) // SDK "Shadowing"
        case 0xD189: return .named(offWeakStrong)      // Smooth Skin
        case 0xD023: return .named(grainEffect)

        // These all count in tens: the camera reports 30 where its menu shows
        // +3, so they read as absurd numbers unless divided back down.
        case 0xD032: return .divided(by: 10)        // Clarity, menu -5…+5
        case 0xD008: return .divided(by: 10)        // Colour, menu -4…+4
        case 0xD320, 0xD321: return .divided(by: 10)// Highlight / Shadow tone
        case 0x5015: return .divided(by: 10)        // Sharpness
        case 0xD104, 0xD031: return .divided(by: 10)// Monochrome colour axes
        case 0xD017: return .scale(unit: "K")       // Colour temperature
        case 0xD00B: return .scale(unit: "R↔Cy")    // WB shift -9…9
        case 0xD00C: return .scale(unit: "B↔Ye")    // WB shift -9…9

        // PTP-standard shooting props: unit conversions per PTP spec.
        case 0x5007: return .fnumber      // FNumber, uint16 hundredths
        case 0x500D: return .shutter      // Fuji's microsecond encoding (see .shutter case)
        case 0x5010: return .ev1000       // ExposureBiasCompensation, int16 APEX/1000

        // ISO: Fuji vendor code 0xD02A, NOT standard PTP 0x500F.
        // (Verified against vcam src/fuji/fuji.c payload_d02a.)
        case 0xD02A: return .iso

        case 0x500A: return .focusMode
        case 0xD01C: return .named(noiseReduction)

        // Status readouts.
        case 0xD242: return .battery
        case 0xD229: return .shotsRemaining
        case 0xD22A: return .secondsRemaining

        // Newly documented tiles (workflow find-advanced-fuji-features).
        case 0xD007: return .named(dynamicRange)     // 100/200/400/AUTO
        case 0xD02E: return .named(drPriority)       // off/weak/strong/auto
        // 0xD241: official SDK image-size enum — decoded from XAPIOpt.H,
        // matches every value observed live (9 = L 1:1 etc).
        case 0xD241: return .named(imageSizeAspect)
        case 0xD026: return .named(mfAssistMode)       // SDK XAPIOpt.H:1079
        case 0xD01B: return .named(throughImageZoom)   // SDK XAPIOpt.H:615
        case 0xD020: return .named(sdkOnOff)         // face detection: 1=On 2=Off
        case 0xD322: return .named(sdkOnOff)         // long exposure NR: 1=On 2=Off
        case 0xD213: return .named(aeLockMode)       // AE lock

        // Extra tiles.
        case 0xD025: return .named(focusPointDensity) // 91/117/325/425 pts
        case 0xD323: return .named(sdkOnOff)          // Full-time MF: 1=On 2=Off (0 is off-enum)
        case 0xD35F: return .named(focusScaleUnit)    // m vs ft
        case 0xD207: return .named(priorityMode)      // AF vs release priority
        case 0xD208: return .named(captureAction)     // libgphoto2 fuji_action[]

        default: return .raw
        }
    }

    /// Label for one value of one property, or nil to show the raw number.
    public static func label(code: UInt16, value: Int64) -> String? {
        // Colour temperature is an absolute Kelvin value, not a ± shift —
        // no plus sign.
        if code == 0xD017 { return "\(value) K" }
        switch presentation(for: code) {
        case .named(let table):
            return table[value]
        case .scale(let unit):
            let sign = value > 0 ? "+" : ""
            return unit.isEmpty ? "\(sign)\(value)" : "\(sign)\(value) \(unit)"
        case .steps(let centre, let step):
            guard step > 0 else { return nil }
            let index = (value - centre) / step
            return index > 0 ? "+\(index)" : "\(index)"
        case .divided(let by):
            guard by != 0 else { return nil }
            // Tone props step in 5s (half stops): 15 shows as +1.5, not
            // the truncated +1 integer division produced.
            if value % by != 0 {
                let f = Double(value) / Double(by)
                return f > 0 ? String(format: "+%.1f", f) : String(format: "%.1f", f)
            }
            let shown = value / by
            return shown > 0 ? "+\(shown)" : "\(shown)"
        case .fnumber:
            let f = Double(value) / 100.0
            // f/1.4, f/2.8, f/11 — drop trailing .0 above f/8 to match menu.
            return f >= 8 ? String(format: "f/%.0f", f) : String(format: "f/%.1f", f)
        case .shutter:
            // Fuji's 0x500D encoding on newer bodies (GFX100RF included):
            // UINT32 in microseconds (NOT the 100 µs / 1/10000 s of the
            // standard PTP encoding). Verified against the user's own USB
            // survey: 0x500D = 7812 while the camera showed 1/125 s
            // (7812 ≈ 1e6/128, i.e. nominal 1/128).
            //
            //   Bulb              : 0xFFFFFFFF
            //   Long exposures ≥ 60 s : 64000000 + k, +30 per stop
            //   Everything else   : raw / 1_000_000 seconds
            let u = UInt32(truncatingIfNeeded: value)
            // Exact wire values first (BULB, the 64M+ long-exposure band,
            // and every third-stop nominal the camera itself emits).
            if let exact = exposureTimeTable[Int64(u)] { return exact }
            if u >= 64_000_000 { return "\(u)" }
            if u == 0 { return "—" }
            let seconds = Double(u) / 1_000_000.0
            if seconds >= 1 {
                return String(format: "%gs", seconds)
            }
            // Snap the raw reciprocal to the photographic third-stop
            // series the camera itself displays. The wire carries rounded
            // decimal microseconds (1600 µs = 1/625 raw) but no camera
            // shows "1/625" — the body's display for that exposure is
            // 1/640. Nearest-nominal by log distance.
            let denom = 1.0 / seconds
            let nominals: [Int] = [
                2, 3, 4, 5, 6, 8, 10, 13, 15, 20, 25, 30, 40, 50, 60, 80,
                100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000,
                1250, 1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000,
                10000, 13000, 16000, 20000, 25000, 32000,
            ]
            let best = nominals.min { abs(log(Double($0)) - log(denom)) < abs(log(Double($1)) - log(denom)) } ?? Int(denom.rounded())
            return "1/\(best)"
        case .ev1000:
            if value == 0 { return "0 EV" }
            // camera reports thirds: 333/667/1000.
            let thirds = Int((Double(value) / 333.333).rounded())
            let sign = thirds > 0 ? "+" : "−"
            let whole = abs(thirds) / 3
            let frac = abs(thirds) % 3
            let body: String
            switch frac {
            case 0: body = "\(whole)"
            case 1: body = whole == 0 ? "1/3" : "\(whole) 1/3"
            case 2: body = whole == 0 ? "2/3" : "\(whole) 2/3"
            default: body = "\(whole)"
            }
            return "\(sign)\(body) EV"
        case .focalLength:
            let mm = Double(value) / 100.0
            return String(format: "%g mm", mm)
        case .iso:
            // Fuji 0xD02A encoding (verified against vcam src/fuji/fuji.c
            // payload_d02a + runtime notify 0x80003200 = AUTO with 12800
            // ceiling): 0x80000000 = AUTO flag, 0x40000000 = EXTENDED flag
            // (used for both L100 and H12800/25600/51200). No mask on the
            // low bits — the ISO number sits there directly. 0xFFFFFFFF is
            // the unset sentinel.
            let u = UInt32(truncatingIfNeeded: value)
            if u == 0xFFFFFFFF { return "—" }
            let auto = (u & 0x80000000) != 0
            let ext  = (u & 0x40000000) != 0
            // Mask only the flag bits (30/31) — extended ISO 102400 needs
            // more than 16 bits (0x19000).
            let base = Int(u & 0x3FFF_FFFF)
            if auto { return "AUTO \(base)" }
            if ext  { return "H \(base)" }
            return "\(base)"
        case .focusMode:
            // GFX100RF FocusMode over PTP: 1 = Manual, 32769 = AF-S,
            // 32770 = AF-C. Vendor-specific range shows up when the mode
            // has been correlated against exiftool output.
            switch value {
            case 1: return "MF"
            case 32769: return "AF-S"
            case 32770: return "AF-C"
            default: return "\(value)"
            }
        case .battery:
            // Band interpretation of SDK_POWERCAPACITY_* — validated by one
            // measured point: wire 8 while the body showed 35 %, which
            // lands inside the 20–40 % band. Point labels ("8 = exactly
            // 20 %") were wrong; bands fit.
            return batteryCapacity[value] ?? "raw \(value)"
        case .shotsRemaining:
            // The HUD pill already says SHOTS; the value is just the count.
            let f = NumberFormatter(); f.numberStyle = .decimal; f.groupingSeparator = ","; f.usesGroupingSeparator = true
            return f.string(from: NSNumber(value: value)) ?? "\(value)"
        case .secondsRemaining:
            let s = Int(value)
            if s < 60 { return "\(s)s" }
            return String(format: "%d:%02d", s / 60, s % 60)
        case .raw:
            return nil
        }
    }
}

/// Static helpers used by the SwiftUI app AND by the unit test suite.
/// Keeping them in FujiPTP means fuji-unit-test can verify them without
/// pulling in the whole FujiWirelessMac target (which needs SwiftUI/AppKit).
public enum FujiHelpers {

    /// Which byte of 0xD17C carries the column. Settled by the on-camera
    /// calibration probe (AP-02); kept as data, not a constant.
    public enum AFPointOrder: String { case colHigh, rowHigh }

    /// AF point grid for a 0xD025 FocusPoints value: 1 = 13×7, 2 = 25×13,
    /// 3 = 13×9, 4 = 25×17 (libgphoto2 fuji_focuspoints, SDK_FOCUS_POINTS_*).
    public static func afGridDims(_ gridType: Int64) -> (cols: Int, rows: Int) {
        switch gridType {
        case 1: return (13, 7)
        case 2: return (25, 13)
        case 3: return (13, 9)
        case 4: return (25, 17)
        default: return (13, 9)   // the GFX100RF's default grid, seen in every 0xD17C value so far
        }
    }

    /// View-fraction (0..1, y down) → 1-based (col, row) on the AF grid.
    /// Floor-of-cells so the centre tap lands on the centre cell of an
    /// odd-sized grid (0.5 × 13 → cell 6 → col 7).
    public static func tapToAFPoint(xf: Double, yf: Double, dims: (cols: Int, rows: Int)) -> (col: Int, row: Int) {
        func cell(_ f: Double, _ n: Int) -> Int {
            guard n > 0 else { return 1 }
            let k = Int((max(0.0, min(0.9999, f)) * Double(n)).rounded(.down))
            return max(1, min(n, k + 1))
        }
        return (cell(xf, dims.cols), cell(yf, dims.rows))
    }

    /// New 0xD17C value: the current value's upper 16 bits kept as they are
    /// (grid type and the unknown top byte), col/row in the low two bytes.
    public static func packAFPoint(current: UInt32, col: Int, row: Int, order: AFPointOrder) -> UInt32 {
        let c = UInt32(UInt8(clamping: col)), r = UInt32(UInt8(clamping: row))
        let low: UInt32 = order == .colHigh ? (c << 8) | r : (r << 8) | c
        return (current & 0xFFFF_0000) | low
    }

    public static func unpackAFPoint(_ value: UInt32, order: AFPointOrder) -> (gridType: Int, col: Int, row: Int) {
        let gridType = Int((value >> 16) & 0xFF)
        let hi = Int((value >> 8) & 0xFF), lo = Int(value & 0xFF)
        return order == .colHigh ? (gridType, hi, lo) : (gridType, lo, hi)
    }

    /// View-fraction (0..1) → Fuji AF grid coord (h, v ∈ -3..3).
    /// Uses floor-of-7-cells so the mapping is symmetric around the centre:
    ///   xf ∈ [k/7, (k+1)/7) → h = k - 3, k ∈ 0..6
    /// Two earlier drafts got this wrong: `xf * 7` + banker's rounding put
    /// centre off by 1, and `xf * 6` + away-from-zero rounding broke
    /// left/right symmetry (0.25 and 0.75 gave -1 and +2 instead of ±k).
    public static func tapToFujiGrid(xf: Double, yf: Double) -> (h: Int32, v: Int32) {
        func cell(_ f: Double) -> Int32 {
            let k = Int((max(0.0, min(0.9999, f)) * 7).rounded(.down))
            return Int32(max(-3, min(3, k - 3)))
        }
        return (cell(xf), cell(1 - yf))
    }

    /// McCamy CCT from RGB (0..255). Returns Kelvin clamped to 2500..10000.
    public static func estimateCCT(r: UInt8, g: UInt8, b: UInt8) -> Int {
        let rd = Double(r), gd = Double(g), bd = Double(b)
        let xN = 0.4124 * rd + 0.3576 * gd + 0.1805 * bd
        let yN = 0.2126 * rd + 0.7152 * gd + 0.0722 * bd
        let zN = 0.0193 * rd + 0.1192 * gd + 0.9505 * bd
        let sum = max(1, xN + yN + zN)
        let cx = xN / sum, cy = yN / sum
        let n = (cx - 0.3320) / (0.1858 - cy)
        let cct = 449 * pow(n, 3) + 3525 * pow(n, 2) + 6823.3 * n + 5520.33
        return max(2500, min(10000, Int(cct)))
    }

    /// Pure-function histogram: 256 bins per RGB channel over an RGBA
    /// interleaved pixel buffer. Extracted from HistogramOverlay so it can
    /// be unit-tested against synthetic pixel buffers without a live NSImage.
    public static func histogramBins(rgba: [UInt8], count: Int) -> (r: [Int], g: [Int], b: [Int]) {
        var r = [Int](repeating: 0, count: 256)
        var g = [Int](repeating: 0, count: 256)
        var b = [Int](repeating: 0, count: 256)
        let n = min(rgba.count, count * 4)
        var i = 0
        while i + 3 < n {
            r[Int(rgba[i])] &+= 1
            g[Int(rgba[i + 1])] &+= 1
            b[Int(rgba[i + 2])] &+= 1
            i += 4
        }
        return (r, g, b)
    }

    /// Waveform: for each column x, 256 bins of luminance count. Rec.709.
    public static func waveformColumns(rgba: [UInt8], w: Int, h: Int) -> [[Int]] {
        var cols = Array(repeating: [Int](repeating: 0, count: 256), count: w)
        for row in 0..<h {
            for col in 0..<w {
                let o = (row * w + col) * 4
                guard o + 2 < rgba.count else { continue }
                let y = (2126 * Int(rgba[o]) + 7152 * Int(rgba[o + 1]) + 722 * Int(rgba[o + 2])) / 10000
                cols[col][max(0, min(255, y))] &+= 1
            }
        }
        return cols
    }

    /// Vectorscope: 128×128 U-V chroma bins (Rec.601 conversion).
    public static func vectorscopeBins(rgba: [UInt8], count: Int) -> [[Int]] {
        var bins = Array(repeating: [Int](repeating: 0, count: 128), count: 128)
        let n = min(rgba.count, count * 4)
        var i = 0
        while i + 3 < n {
            let r = Double(rgba[i]) / 255
            let g = Double(rgba[i + 1]) / 255
            let b = Double(rgba[i + 2]) / 255
            let u = (-0.147 * r - 0.289 * g + 0.436 * b + 0.5)
            let v = (0.615 * r - 0.515 * g - 0.100 * b + 0.5)
            let ui = max(0, min(127, Int(u * 128)))
            let vi = max(0, min(127, Int(v * 128)))
            bins[ui][vi] &+= 1
            i += 4
        }
        return bins
    }

    /// Filename template. Extracted from Session.renderSyncFilename so a
    /// unit test can pin token substitution behaviour without a Session.
    public static func renderFilename(template: String,
                                       handle: UInt32,
                                       date: Date,
                                       iso: String? = nil,
                                       shutter: String? = nil,
                                       f: String? = nil,
                                       film: String? = nil) -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd_HHmmss"
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(identifier: "UTC")
        func clean(_ s: String) -> String {
            s.replacingOccurrences(of: "/", with: "-")
             .replacingOccurrences(of: " ", with: "")
        }
        var out = template
        out = out.replacingOccurrences(of: "{handle}", with: String(format: "%08X", handle))
        out = out.replacingOccurrences(of: "{date}", with: df.string(from: date))
        out = out.replacingOccurrences(of: "{iso}", with: clean(iso ?? "iso?"))
        out = out.replacingOccurrences(of: "{shutter}", with: clean(shutter ?? "shut?"))
        out = out.replacingOccurrences(of: "{f}", with: clean(f ?? "f?"))
        out = out.replacingOccurrences(of: "{film}", with: clean(film ?? "film?"))
        return out
    }

    /// Codes we know the camera silently drops writes to on XApp wireless.
    /// D01C/D023/D029 confirmed unreachable via wireless (D185 RawConv
    /// profile-only, workflow find-all-fuji-features BUG 1).
    public static let wirelessUnwritable: Set<UInt16> = [0xD01C, 0xD023, 0xD029]

    /// Picker ladders for exposure props whose GetPropDesc on GFX100RF XApp
    /// returns an enum of exactly ONE value (the current one) — leaving the
    /// picker with nothing to choose. Observed live: desc 0xD02A allowed=1,
    /// desc 0x5010 allowed=1, desc 0x500D empty. That is the actual reason
    /// "ISO/EV/shutter can't be changed" — not a write failure; there was
    /// no UI path to request a different value at all.

    /// ISO ladder: AUTO ceilings (0x80000000|max), native 80..12800 in
    /// thirds, extended L/H (0x40000000|value). Matches the vcam-verified
    /// 0xD02A encoding.
    public static let isoLadder: [Int64] = {
        let autoCeilings: [Int64] = [400, 800, 1600, 3200, 6400, 12800].map { 0x8000_0000 + $0 }
        let native: [Int64] = [80, 100, 125, 160, 200, 250, 320, 400, 500, 640,
                               800, 1000, 1250, 1600, 2000, 2500, 3200, 4000,
                               5000, 6400, 8000, 10000, 12800]
        let extended: [Int64] = [40, 25600, 51200, 102400].map { 0x4000_0000 + $0 }
        return autoCeilings + native + extended
    }()

    /// Shutter ladder for 0x500D (Fuji microsecond encoding): power-of-two
    /// nominals matching observed wire values (7812 ≈ 1/125, 976 ≈ 1/1000),
    /// plus whole seconds, the 64M+ long-exposure band start, and BULB.
    public static let shutterLadder: [Int64] = [
        61, 122, 244, 488, 976, 1953, 3906, 7812, 15625, 31250, 62500,
        125_000, 250_000, 500_000, 1_000_000, 2_000_000, 4_000_000,
        8_000_000, 16_000_000, 32_000_000, 64_000_000, 0xFFFFFFFF,
    ]

    /// Aperture ladder for 0x5007 (hundredths). GFX100RF has a FIXED 35mm
    /// f/4 lens — real range f/4..f/22 in the third-stop series the ring
    /// clicks through. The camera's own descriptor enum is a generic
    /// G-mount table (advertised f/3.5 and 65535 live) and must not feed
    /// the picker.
    public static let fnumberLadder: [Int64] = [
        400, 450, 500, 560, 640, 710, 800, 900, 1000, 1100,
        1300, 1400, 1600, 1800, 2000, 2200,
    ]

    /// 0xD017 legal Kelvin list — the ONLY 31 values the firmware defines
    /// (XAPIOpt.H:662-694, SDK_WB_COLORTEMP_2500…10000). 5500 and 7500 do
    /// not exist (nearest 5300/5600 and 7100/7700) — writing them is
    /// silently dropped. A write only means anything while WB (0x5005) =
    /// 0x8007 colour-temperature mode.
    public static let kelvinLadder: [Int64] = [
        2500, 2550, 2650, 2700, 2800, 2850, 2950, 3000, 3100, 3200,
        3300, 3400, 3600, 3700, 3800, 4000, 4200, 4300, 4500, 4800,
        5000, 5300, 5600, 5900, 6300, 6700, 7100, 7700, 8300, 9100, 10000,
    ]

    /// Highlight/Shadow tone (0xD320/0xD321): menu -2…+4 in HALF stops,
    /// wire ×10 → -20…+40 step 5 (XAPIOpt.H:849-890; GFX100RF.h aliases
    /// the full half-step set). The old ±50-step-10 picker missed every
    /// half stop and offered ±5 which the body doesn't define.
    public static let toneLadder: [Int64] = Array(stride(from: -20, through: 40, by: 5))

    /// Sharpness (0x5015) + Colour (0xD008): GFX100RF menu ±4, wire ×10 →
    /// -40…+40 step 10 (GFX100RF.h aliases only P4..M4; ±50 exists in the
    /// generic SDK but not on this body).
    public static let sharpColorLadder: [Int64] = Array(stride(from: -40, through: 40, by: 10))

    /// EV compensation ladder: ±5 EV in thirds, APEX×1000 (333/667 pattern).
    public static let evLadder: [Int64] = {
        var out: [Int64] = []
        for i in -15...15 {
            let whole = Int64(i / 3)
            let frac = abs(i % 3)
            let fracVal: Int64 = frac == 1 ? 333 : (frac == 2 ? 667 : 0)
            out.append(whole * 1000 + (i >= 0 ? fracVal : -fracVal))
        }
        return out
    }()

    /// Wire data types for props whose descriptor comes back empty on
    /// GFX100RF XApp so the Session dataTypes cache never learns them.
    /// Wrong width = write ACKed but dropped.
    public static let wireDataTypeFallback: [UInt16: UInt16] = [
        0x500D: 6,   // ExposureTime UINT32 microseconds
        0xD02A: 6,   // Fuji ISO UINT32 (flag bits 30/31)
        0xD240: 6,   // live metered shutter, same encoding
        0x5010: 3,   // EV INT16 APEX/1000
        0x5007: 4,   // FNumber UINT16 ×100
        0xD017: 4,   // ColorTemperature UINT16 Kelvin
    ]

    /// Builds the exact 82-byte Fuji init packet libfuji sends. Extracted
    /// from FujiXAppSession.initHandshake so a unit test can assert the byte
    /// layout without a live TCP session.
    public static func fujiInitPacket(deviceName: String) -> Data {
        var packet = Data()
        func w32(_ v: UInt32) {
            var le = v.littleEndian
            packet.append(Data(bytes: &le, count: 4))
        }
        func w16(_ v: UInt16) {
            var le = v.littleEndian
            packet.append(Data(bytes: &le, count: 2))
        }
        w32(0x52)
        w32(0x1)
        w32(0x8f53e4f2)  // FUJI_PROTOCOL_VERSION
        w32(0x5d48a5ad); w32(0x0b7fb287); w32(0xd0ded5d3); w32(0x0)
        var name = Data()
        for unit in deviceName.utf16.prefix(26) {
            var le = unit.littleEndian
            name.append(Data(bytes: &le, count: 2))
        }
        var zero: UInt16 = 0
        name.append(Data(bytes: &zero, count: 2))
        if name.count < 54 { name.append(Data(count: 54 - name.count)) }
        packet.append(name)
        return packet
    }

    /// HDR bracket EV values in APEX/1000 units, given base and step-in-stops.
    /// Order matches Session.hdrBracket: [base-step, base, base+step].
    public static func hdrBracketValues(base: Int64, stops: Double) -> [Int64] {
        let delta = Int64(stops * 1000)
        return [base - delta, base, base + delta]
    }

    /// Interval timer schedule. Returns the shot indices (1..N) — used by
    /// unit tests to sanity-check loop count logic.
    public static func intervalSchedule(everySeconds: Double, totalShots: Int) -> [(index: Int, offsetSec: Double)] {
        (1...max(1, totalShots)).map { (i: $0, offsetSec: Double($0 - 1) * everySeconds) }
    }

    /// Filter recipe entries against the wireless-unwritable set. Returns
    /// the entries that will actually be dispatched.
    public static func filterRecipe(_ recipe: [(UInt16, Int64, UInt16)]) -> [(UInt16, Int64, UInt16)] {
        recipe.filter { !wirelessUnwritable.contains($0.0) }
    }

    /// DR-priority pre-write gate: if writing HL/SHD tone and current
    /// DR-Pri is non-zero, we need to drop it to 0 first. Returns the
    /// pre-writes the Session should issue before the requested write.
    public static func drPriorityPreWrites(writeCode: UInt16, currentDRPri: Int64?) -> [(UInt16, Int64, UInt16)] {
        guard (writeCode == 0xD320 || writeCode == 0xD321),
              let cur = currentDRPri, cur != 0 else { return [] }
        return [(0xD02E, 0, 4)]
    }

    /// AF box centre + side in view coords, given grid (h, v, size) and the
    /// display viewport size. Matches AFBoxOverlay's placement math. Fuji v
    /// axis is flipped so +3 sits at the top.
    public static func afBoxRect(h: Int32, v: Int32, size: Int32, viewW: Double, viewH: Double) -> (cx: Double, cy: Double, side: Double) {
        let colWidth = viewW / 7
        let rowHeight = viewH / 7
        let cx = (Double(h + 3) + 0.5) * colWidth
        let cy = (Double(3 - v) + 0.5) * rowHeight
        let side = Double(size) * 24 + 32
        return (cx, cy, side)
    }

    /// Command palette fuzzy match: case-insensitive substring, returns
    /// entries whose title OR category contains the needle. Empty needle
    /// returns everything.
    public static func paletteMatch<T>(_ items: [T], needle: String, keyOf: (T) -> String) -> [T] {
        guard !needle.isEmpty else { return items }
        let n = needle.lowercased()
        return items.filter { keyOf($0).lowercased().contains(n) }
    }

    /// Complete list of tile property codes the app surfaces. Kept here so
    /// a unit test can verify every tile has a presentation defined AND
    /// every named-enum tile has a labelled value table.
    public static let allTileCodes: [UInt16] = [
        0xD02A, 0x500D, 0x5007, 0x5010, 0xD007, 0xD02E, 0xD213,
        0x500A, 0xD020, 0xD026, 0xD01B, 0x5005, 0xD017, 0xD00B, 0xD00C,
        0xD001, 0xD023, 0xD029, 0xD030, 0xD189, 0xD01C,
        0xD032, 0xD008, 0xD320, 0xD321, 0x5015, 0xD018, 0xD201,
        0xD241, 0xD322, 0xD025, 0xD323, 0xD35F, 0xD207,
    ]

    /// Sanity check that every tile code returns a non-.raw presentation OR
    /// is legitimately raw (e.g. WB shifts). Used by the unit test.
    public static func tileCodesWithoutPresentation() -> [UInt16] {
        allTileCodes.filter { code in
            if case .raw = FujiPropertyValues.presentation(for: code) { return true }
            return false
        }
    }

    /// Parses one Fuji liveview packet's framing.
    /// Format: [4-byte LE length L][14-byte body hdr][JPEG L-4-14 bytes].
    /// Returns (jpegOffset, jpegLength) or nil if the length looks garbage.
    /// Extracted from FujiXAppSession.readLiveviewPacket so we can unit-test
    /// the framing decoder against synthetic packets without a live socket.
    public static func parseLiveviewPacket(_ bytes: Data) -> (jpegOffset: Int, jpegLength: Int)? {
        guard bytes.count >= 18 else { return nil }
        let base = bytes.startIndex
        let L = UInt32(bytes[base]) |
                (UInt32(bytes[base + 1]) << 8) |
                (UInt32(bytes[base + 2]) << 16) |
                (UInt32(bytes[base + 3]) << 24)
        guard L >= 18, L < 4_000_000 else { return nil }
        return (jpegOffset: 18, jpegLength: Int(L) - 18)
    }

    /// AF status readout label — official SDK enum (XAPIOpt.H:1057-1060):
    /// 1 = OPERATING, 2 = SUCCESS, 3 = FAIL, 4 = NO_OPERATION. Earlier
    /// mapping guessed 0=idle/1=searching and mislabelled everything by one.
    public static func afStatusLabel(_ raw: Int) -> String {
        switch raw {
        case -1, 0: return "—"
        case 1: return "…focusing"
        case 2: return "LOCKED"
        case 3: return "FAILED"
        case 4: return "idle"
        default: return "raw \(raw)"
        }
    }

    /// Rule-of-thirds line positions in view coords. Returns four line
    /// segments: two vertical, two horizontal.
    public static func ruleOfThirdsLines(viewW: Double, viewH: Double)
        -> [(x1: Double, y1: Double, x2: Double, y2: Double)] {
        [
            (viewW/3, 0, viewW/3, viewH),
            (2*viewW/3, 0, 2*viewW/3, viewH),
            (0, viewH/3, viewW, viewH/3),
            (0, 2*viewH/3, viewW, 2*viewH/3),
        ]
    }

    /// Pan-during-drag math: given the pan value at gesture start and the
    /// drag translation in view coords, return the new clamped pan.
    /// Multiplier 2 because a full-width drag should traverse the full
    /// pan range (-1..+1 = 2 units).
    public static func dragToPan(startPan: Double, dragPx: Double, viewPx: Double) -> Double {
        guard viewPx > 0 else { return startPan }
        let delta = dragPx / viewPx * 2
        return max(-1.0, min(1.0, startPan - delta))
    }

    /// Aspect-guide bar geometry. Given the viewport aspect and the target
    /// aspect, returns whether we letterbox (top/bottom) or pillarbox
    /// (left/right) and the bar size in the corresponding axis.
    public static func aspectGuideBars(viewW: Double, viewH: Double, targetRatio: Double)
        -> (letterbox: Bool, barSize: Double, cropSize: Double) {
        let frameRatio = viewW / viewH
        if targetRatio > frameRatio {
            // Target wider than frame — top/bottom bars.
            let cropH = viewW / targetRatio
            return (true, (viewH - cropH) / 2, cropH)
        } else {
            let cropW = viewH * targetRatio
            return (false, (viewW - cropW) / 2, cropW)
        }
    }

    /// PTP over PTP-IP cmd container header (12 B): length | type=1 | code | txid.
    /// Extracted so unit tests can verify byte-exact encoding.
    public static func ptpCmdContainer(code: UInt16, txid: UInt32, params: [UInt32]) -> Data {
        var d = Data()
        func w32(_ v: UInt32) { var le = v.littleEndian; d.append(Data(bytes: &le, count: 4)) }
        func w16(_ v: UInt16) { var le = v.littleEndian; d.append(Data(bytes: &le, count: 2)) }
        w32(UInt32(12 + 4 * params.count))
        w16(1)                          // type = command
        w16(code)
        w32(txid)
        for p in params { w32(p) }
        return d
    }

    /// PTP data container (12 B header + payload): length | type=2 | code | txid | data.
    public static func ptpDataContainer(code: UInt16, txid: UInt32, data: Data) -> Data {
        var d = Data()
        func w32(_ v: UInt32) { var le = v.littleEndian; d.append(Data(bytes: &le, count: 4)) }
        func w16(_ v: UInt16) { var le = v.littleEndian; d.append(Data(bytes: &le, count: 2)) }
        w32(UInt32(12 + data.count))
        w16(2)                          // type = data
        w16(code)
        w32(txid)
        d.append(data)
        return d
    }

    /// Focus scale unit conversion.
    public static func focusScaleConvertKelvinPrefix(unit: Int64) -> String {
        unit == 2 ? "ft" : "m"
    }

    /// Aspect guide ratio strings, sanity for enum coverage.
    public static let aspectGuideRatios: [String: Double] = [
        "1:1": 1.0,
        "4:3": 4.0/3.0,
        "16:9": 16.0/9.0,
        "2.35:1": 2.35,
    ]

    /// Case-insensitive substring log filter. Returns lines that contain
    /// the needle (case-insensitive), or all lines if needle is empty.
    public static func filterLog(_ lines: [String], _ needle: String) -> [String] {
        guard !needle.isEmpty else { return lines }
        let n = needle.lowercased()
        return lines.filter { $0.lowercased().contains(n) }
    }

    /// Centre-crop pan math from ProcessedLiveview. Given source dims and a
    /// pan (-1..1) in each axis, returns the crop rect (origin + size). Pure
    /// integer math so it's straightforward to unit-test.
    public static func centerCropRect(w: Int, h: Int, factor: Double, panX: Double, panY: Double) -> (x: Int, y: Int, w: Int, h: Int) {
        let cropW = Int(Double(w) / factor)
        let cropH = Int(Double(h) / factor)
        let maxX = w - cropW, maxY = h - cropH
        let px = max(-1.0, min(1.0, panX))
        let py = max(-1.0, min(1.0, panY))
        let x = maxX / 2 + Int(Double(maxX) / 2 * px)
        let y = maxY / 2 + Int(Double(maxY) / 2 * py)
        return (x, y, cropW, cropH)
    }

    /// One record of the Fuji 0x902B GetDeviceInfo blob.
    public struct Fuji902BProp {
        public let code: UInt16
        public let dataType: UInt16
        public let getSet: UInt8          // 0 = read-only, 1 = read-write
        public let current: Int64?        // nil for strings / unknown types
        public let allowed: [Int64]       // enum values, or expanded range ≤64 steps
        public let form: String           // "enum(N)" / "range a..b step s" / "none"
    }

    /// Parses the Fuji vendor GetDeviceInfo (0x902B) data phase. Format
    /// (libgphoto2 2.5.30 ptp.c ptp_fuji_getdeviceinfo + malc0mn ptp-ip
    /// packets_fuji.go, both verified against an annotated X-T1 dump):
    ///   u32 LE record count, then per record:
    ///   u32 LE length N, followed by a STANDARD PTP DevicePropDesc body:
    ///   u16 code, u16 dataType, u8 GetSet, DefaultValue (typed),
    ///   CurrentValue (typed), u8 FormFlag
    ///   (1 = Range: min/max/step typed; 2 = Enum: u16 count + values).
    ///   Next record starts at record_start + 4 + N.
    /// The prop set this returns is authoritative for the CURRENT mode —
    /// gphoto discards its entire injected prop list and replaces it with
    /// these. A single-value enum or a [0-0] range is the signature of a
    /// currently disabled or dial-owned prop.
    public static func parse902B(_ data: Data) -> [Fuji902BProp] {
        var out: [Fuji902BProp] = []
        let b = [UInt8](data)
        guard b.count >= 8 else { return out }
        func u16(_ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
        func u32(_ i: Int) -> UInt32 {
            UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
        }
        let count = Int(u32(0))
        var off = 4
        for _ in 0..<count {
            guard off + 4 <= b.count else { break }
            let len = Int(u32(off))
            let start = off + 4
            // MEASURED on GFX100RF: the length field OVERSHOOTS the actual
            // record (rec 1: len=22, real body 18) — walking by len lands
            // mid-record and kills the parse after one prop (the 493 B /
            // "1 props parsed" bug). gphoto 2.5.30 advances by bytes
            // CONSUMED (xdata += 4+newoffset), not by dsize. Do the same:
            // len is only a sanity bound, `off` advances by consumption.
            let end = min(b.count, start + max(len, 5))
            guard len >= 5, start + 5 <= b.count else { break }
            let code = u16(start)
            let dt = u16(start + 2)
            let getSet = b[start + 4]
            var p = start + 5
            // Typed value reader. .num = numeric value, .str = string
            // (skipped, no numeric meaning), .bad = truncated/unknown
            // width — the record length still bounds the walk, so a .bad
            // body never corrupts the next record.
            enum Val { case num(Int64), str, bad }
            func value() -> Val {
                switch dt {
                case 1:
                    guard p + 1 <= end else { return .bad }
                    let v = Int64(Int8(bitPattern: b[p])); p += 1; return .num(v)
                case 2:
                    guard p + 1 <= end else { return .bad }
                    let v = Int64(b[p]); p += 1; return .num(v)
                case 3:
                    guard p + 2 <= end else { return .bad }
                    let v = Int64(Int16(bitPattern: u16(p))); p += 2; return .num(v)
                case 4:
                    guard p + 2 <= end else { return .bad }
                    let v = Int64(u16(p)); p += 2; return .num(v)
                case 5:
                    guard p + 4 <= end else { return .bad }
                    let v = Int64(Int32(bitPattern: u32(p))); p += 4; return .num(v)
                case 6:
                    guard p + 4 <= end else { return .bad }
                    let v = Int64(u32(p)); p += 4; return .num(v)
                case 0xFFFF:
                    guard p < end else { return .bad }
                    let n = Int(b[p]); p += 1 + n * 2
                    return p <= end ? .str : .bad
                default:
                    return .bad
                }
            }
            let defV = value()          // DefaultValue — read for position only
            let curV = value()          // CurrentValue
            if case .bad = defV {
                out.append(Fuji902BProp(code: code, dataType: dt, getSet: getSet,
                                        current: nil, allowed: [], form: "unparsed dt=\(dt)"))
                off = start + len       // body unparseable — len-based fallback advance
                continue
            }
            var current: Int64?
            if case .num(let v) = curV { current = v }
            var allowed: [Int64] = []
            var form = "none"
            if p < end {
                let f = b[p]; p += 1
                if f == 1 {
                    if case .num(let mn) = value(), case .num(let mx) = value(),
                       case .num(let st) = value() {
                        form = "range \(mn)..\(mx) step \(st)"
                        if st > 0, (mx - mn) / st <= 64 {
                            allowed = Array(stride(from: mn, through: mx, by: Int64.Stride(st)))
                        }
                    }
                } else if f == 2, p + 2 <= end {
                    let n = Int(u16(p)); p += 2
                    form = "enum(\(n))"
                    for _ in 0..<n {
                        guard case .num(let v) = value() else { break }
                        allowed.append(v)
                    }
                }
            }
            out.append(Fuji902BProp(code: code, dataType: dt, getSet: getSet,
                                    current: current, allowed: allowed, form: form))
            off = p     // consumption-based advance (2.5.30 semantics)
        }
        return out
    }

    /// Aspect-fit rect of an image inside a container — the letterbox math
    /// every liveview overlay and the tap-AF conversion must share. Tap
    /// fractions taken against the full view were off by the bar width,
    /// which is exactly the "yellow box lands nowhere near the click" bug.
    public static func fitRect(imageW: Double, imageH: Double,
                               containerW: Double, containerH: Double) -> (x: Double, y: Double, w: Double, h: Double) {
        guard imageW > 0, imageH > 0, containerW > 0, containerH > 0 else {
            return (0, 0, containerW, containerH)
        }
        let scale = min(containerW / imageW, containerH / imageH)
        let w = imageW * scale, h = imageH * scale
        return ((containerW - w) / 2, (containerH - h) / 2, w, h)
    }
}
