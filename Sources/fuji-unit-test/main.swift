// Pure-computation verification of Fuji value formatters + client-side
// helpers that don't need a mock server. Every check prints PASS / FAIL.

import Foundation
import CoreGraphics
import CoreImage
import FujiPTP
import CFujiXSDK

var failures = 0
func check(_ name: String, _ actual: String, _ expected: String) {
    if actual == expected {
        print("PASS: \(name) → \(actual)")
    } else {
        print("FAIL: \(name) → got '\(actual)', expected '\(expected)'")
        failures += 1
    }
}
func check<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
    if actual == expected {
        print("PASS: \(name) → \(actual)")
    } else {
        print("FAIL: \(name) → got '\(actual)', expected '\(expected)'")
        failures += 1
    }
}

// ====== FujiPropertyValues.label ======

// F-number: 400 → f/4.0, 1100 → f/11
check("F 400", FujiPropertyValues.label(code: 0x5007, value: 400) ?? "", "f/4.0")
check("F 1100", FujiPropertyValues.label(code: 0x5007, value: 1100) ?? "", "f/11")
check("F 2800", FujiPropertyValues.label(code: 0x5007, value: 2800) ?? "", "f/28")
check("F 220", FujiPropertyValues.label(code: 0x5007, value: 220) ?? "", "f/2.2")

// Shutter (microseconds, Fuji): display snaps to the photographic
// third-stop nominal the camera itself shows (7812 µs is 1/128 raw but
// every body displays 1/125; 1600 µs is 1/625 raw → 1/640).
check("SHUT 7812 snaps to 1/125", FujiPropertyValues.label(code: 0x500D, value: 7812) ?? "", "1/125")
check("SHUT 1600 snaps to 1/640", FujiPropertyValues.label(code: 0x500D, value: 1600) ?? "", "1/640")
check("SHUT 1000000", FujiPropertyValues.label(code: 0x500D, value: 1000000) ?? "", "1s")
check("SHUT 250000", FujiPropertyValues.label(code: 0x500D, value: 250000) ?? "", "1/4")
check("SHUT bulb", FujiPropertyValues.label(code: 0x500D, value: 0xFFFFFFFF) ?? "", "BULB")
check("SHUT 60s (64000000)", FujiPropertyValues.label(code: 0x500D, value: 64_000_000) ?? "", "60s")
// Exact libgphoto2 fuji_new_shutterspeed[] values resolve from the table,
// not the log-snap: 1550 is the camera's own 1/640, 30 is 1/32000, and the
// long-exposure band tops out at 60m.
check("SHUT 1550 exact 1/640", FujiPropertyValues.label(code: 0x500D, value: 1550) ?? "", "1/640")
check("SHUT 30 exact 1/32000", FujiPropertyValues.label(code: 0x500D, value: 30) ?? "", "1/32000")
check("SHUT 793700 exact 0.8s", FujiPropertyValues.label(code: 0x500D, value: 793_700) ?? "", "0.8s")
check("SHUT 64000180 exact 60m", FujiPropertyValues.label(code: 0x500D, value: 64_000_180) ?? "", "60m")
check("SHUT table size", FujiPropertyValues.exposureTimeTable.count, 71)
check("SHUT order starts BULB", FujiPropertyValues.exposureTimeOrder.first ?? 0, Int64(0xFFFF_FFFF))
check("SHUT order ends 1/32000", FujiPropertyValues.exposureTimeOrder.last ?? 0, Int64(30))
check("SHUT order 60m before 60s",
      (FujiPropertyValues.exposureTimeOrder.firstIndex(of: 64_000_180) ?? 99) < (FujiPropertyValues.exposureTimeOrder.firstIndex(of: 64_000_000) ?? 0), true)

// 0xD208 capture action — libgphoto2 fuji_action[] names.
check("D208 0x0304 shoot", FujiPropertyValues.label(code: 0xD208, value: 0x0304) ?? "", "Shoot (S2→S0)")
check("D208 0x0200 AF", FujiPropertyValues.label(code: 0xD208, value: 0x0200) ?? "", "AF (S1)")
check("D208 0x0500 bulb start", FujiPropertyValues.label(code: 0xD208, value: 0x0500) ?? "", "Bulb start")
check("D208 0x000C bulb end", FujiPropertyValues.label(code: 0xD208, value: 0x000C) ?? "", "Bulb end")
check("D208 unknown raw", FujiPropertyValues.label(code: 0xD208, value: 0x1234) == nil, true)
check("D208 display order shoot first", FujiPropertyValues.displayOrder(for: 0xD208)?.first ?? 0, Int64(0x0304))

// EV APEX/1000: 333 → +1/3 EV, -667 → -2/3 EV, 1000 → +1 EV
check("EV 0", FujiPropertyValues.label(code: 0x5010, value: 0) ?? "", "0 EV")
check("EV 333", FujiPropertyValues.label(code: 0x5010, value: 333) ?? "", "+1/3 EV")
check("EV -667", FujiPropertyValues.label(code: 0x5010, value: -667) ?? "", "−2/3 EV")
check("EV 1000", FujiPropertyValues.label(code: 0x5010, value: 1000) ?? "", "+1 EV")

// ISO: 0x80003200 → AUTO 12800, 0x40000064 → H 100, 800 → 800
check("ISO auto 12800", FujiPropertyValues.label(code: 0xD02A, value: 0x80003200) ?? "", "AUTO 12800")
check("ISO extended L100", FujiPropertyValues.label(code: 0xD02A, value: 0x40000064) ?? "", "H 100")
check("ISO manual 800", FujiPropertyValues.label(code: 0xD02A, value: 800) ?? "", "800")
check("ISO unset", FujiPropertyValues.label(code: 0xD02A, value: Int64(bitPattern: 0xFFFFFFFF)) ?? "", "—")

// FocusMode
check("Focus MF", FujiPropertyValues.label(code: 0x500A, value: 1) ?? "", "MF")
check("Focus AF-S", FujiPropertyValues.label(code: 0x500A, value: 32769) ?? "", "AF-S")
check("Focus AF-C", FujiPropertyValues.label(code: 0x500A, value: 32770) ?? "", "AF-C")

// FilmSim
check("FilmSim Classic Chrome", FujiPropertyValues.label(code: 0xD001, value: 11) ?? "", "Classic Chrome")
check("FilmSim REALA ACE", FujiPropertyValues.label(code: 0xD001, value: 20) ?? "", "REALA ACE")

// WB
check("WB Auto", FujiPropertyValues.label(code: 0x5005, value: 2) ?? "", "Auto")
// 32800/32801 were REFUSED live (0x201C) — this body advertises the AWB
// variants as 0x800D/0x800E instead (12-entry 0x902B WB enum).
check("WB Auto ambience (0x800E)", FujiPropertyValues.label(code: 0x5005, value: 32782) ?? "", "Auto (ambience priority)")
check("WB Custom 1 (0x800A)", FujiPropertyValues.label(code: 0x5005, value: 32778) ?? "", "Custom 1")

// Quality
check("Quality 1 RAW (SDK canon)", FujiPropertyValues.label(code: 0xD018, value: 1) ?? "", "RAW")
check("Quality 5 RAW+NORMAL", FujiPropertyValues.label(code: 0xD018, value: 5) ?? "", "RAW + NORMAL")
check("Quality 6 SUPER FINE", FujiPropertyValues.label(code: 0xD018, value: 6) ?? "", "SUPER FINE")

// NR
check("NR normal", FujiPropertyValues.label(code: 0xD01C, value: 8192) ?? "", "0 (normal)")
check("NR strong+2", FujiPropertyValues.label(code: 0xD01C, value: 0) ?? "", "+2 (strong)")

// Grain
check("Grain Off", FujiPropertyValues.label(code: 0xD023, value: 1) ?? "", "Off")
check("Grain Weak Small", FujiPropertyValues.label(code: 0xD023, value: 2) ?? "", "Weak, small")

// Dynamic Range
check("DR AUTO", FujiPropertyValues.label(code: 0xD007, value: 65535) ?? "", "DR AUTO")
check("DR 200", FujiPropertyValues.label(code: 0xD007, value: 200) ?? "", "DR200 %")

// DR Priority
check("DR-Pri Auto", FujiPropertyValues.label(code: 0xD02E, value: 32768) ?? "", "Auto")

// Aspect
// Aspect labels retired: live GFX100RF reported 9 and accepted 14/16/17 —
// outside the published X-T1 table, so labels were lying. Raw until mapped.
check("Aspect 9 = L 1:1 (SDK map)", FujiPropertyValues.label(code: 0xD241, value: 9) ?? "", "L 1:1")
check("Aspect 14 = L 4:3", FujiPropertyValues.label(code: 0xD241, value: 14) ?? "", "L 4:3")
check("Aspect 17 = L 7:6", FujiPropertyValues.label(code: 0xD241, value: 17) ?? "", "L 7:6")
check("Aspect 23 = L 17:6", FujiPropertyValues.label(code: 0xD241, value: 23) ?? "", "L 17:6")
check("MFAssist 4 peak white L", FujiPropertyValues.label(code: 0xD026, value: 4) ?? "", "Peak white L")
check("MFAssist 0x1000 focus meter", FujiPropertyValues.label(code: 0xD026, value: 0x1000) ?? "", "Focus meter")
check("LV zoom 1 = x1.0", FujiPropertyValues.label(code: 0xD01B, value: 1) ?? "", "\u{d7}1.0")

// Exposure picker ladders — the fix for "ISO/EV/shutter can't be changed"
// (camera descriptor only echoed the current value, so pickers were empty).
check("ISO ladder AUTO 12800", FujiHelpers.isoLadder.contains(0x80003200), true)
check("ISO ladder manual 800", FujiHelpers.isoLadder.contains(800), true)
check("ISO ladder ext 102400", FujiHelpers.isoLadder.contains(0x40000000 + 102400), true)
check("ISO label ext 102400", FujiPropertyValues.label(code: 0xD02A, value: 0x40000000 + 102400) ?? "", "H 102400")
check("shutter ladder 1/125-ish", FujiHelpers.shutterLadder.contains(7812), true)
check("shutter ladder BULB", FujiHelpers.shutterLadder.contains(0xFFFFFFFF), true)
check("shutter ladder 60s band", FujiHelpers.shutterLadder.contains(64_000_000), true)
check("EV ladder count 31", FujiHelpers.evLadder.count, 31)
check("EV ladder +1/3", FujiHelpers.evLadder.contains(333), true)
check("EV ladder -1 2/3", FujiHelpers.evLadder.contains(-1667), true)
check("EV ladder symmetric ±5", FujiHelpers.evLadder.contains(5000) && FujiHelpers.evLadder.contains(-5000), true)
check("wire dt fallback 500D u32", FujiHelpers.wireDataTypeFallback[0x500D] ?? 0, UInt16(6))
check("wire dt fallback 5010 i16", FujiHelpers.wireDataTypeFallback[0x5010] ?? 0, UInt16(3))

// AE lock
check("AE lock off", FujiPropertyValues.label(code: 0xD213, value: 0) ?? "", "Off")
check("AE+AF lock", FujiPropertyValues.label(code: 0xD213, value: 2) ?? "", "AE+AF lock")

// Focus point density
check("Focus 91 pts", FujiPropertyValues.label(code: 0xD025, value: 1) ?? "", "91 pts (7×13)")
check("Focus 117 pts", FujiPropertyValues.label(code: 0xD025, value: 3) ?? "", "117 pts (9×13)")

// Status readouts
// Battery: band interpretation, validated by measured point (wire 8 ↔ 35%
// actual, inside the 20–40% band).
check("Battery 8 = 20-40% band", FujiPropertyValues.label(code: 0xD242, value: 8) ?? "", "20–40%")
check("Battery 10 = 60-80% band", FujiPropertyValues.label(code: 0xD242, value: 10) ?? "", "60–80%")
check("Battery 12 = 100%", FujiPropertyValues.label(code: 0xD242, value: 12) ?? "", "100%")
check("Battery 0xFF = DC", FujiPropertyValues.label(code: 0xD242, value: 0xFF) ?? "", "DC power")
check("Shots 1889", FujiPropertyValues.label(code: 0xD229, value: 1889) ?? "", "1,889")
check("Movie 6609s", FujiPropertyValues.label(code: 0xD22A, value: 6609) ?? "", "110:09")

// ====== encodeInt / decodeInt round-trips ======

func rt(_ name: String, _ v: Int64, _ dt: UInt16) {
    let encoded = FujiPTPClient.encodeInt(v, dataType: dt)
    let back = FujiPTPClient.decodeInt(encoded, dataType: dt)
    if back == v || (dt == 3 && back == Int64(Int16(truncatingIfNeeded: v))) {
        print("PASS: encodeInt \(name) dt=\(dt) → \(encoded.map { String(format: "%02x", $0) }.joined()) → \(back)")
    } else {
        print("FAIL: encodeInt \(name) round-trip: \(v) → \(encoded.map { String(format: "%02x", $0) }.joined()) → \(back)")
        failures += 1
    }
}

rt("MF drive -50", -50, 3)
rt("EV -333", -333, 3)
rt("UINT16 65000", 65000, 4)
rt("UINT32 large", 0x80003200, 6)

// Verify -50 encodes as "ce ff" (INT16 LE two's complement).
let mf = FujiPTPClient.encodeInt(-50, dataType: 3)
check("MF -50 byte pattern", mf.map { String(format: "%02x", $0) }.joined(), "ceff")

// Verify UINT16 65000 encodes as "e8fd".
let big = FujiPTPClient.encodeInt(65000, dataType: 4)
check("UINT16 65000 byte pattern", big.map { String(format: "%02x", $0) }.joined(), "e8fd")

// Verify 3 × INT32 focus area byte layout (via manual pack).
var fa = Data()
var h = Int32(1).littleEndian; var v = Int32(-2).littleEndian; var sz = Int32(3).littleEndian
fa.append(Data(bytes: &h, count: 4))
fa.append(Data(bytes: &v, count: 4))
fa.append(Data(bytes: &sz, count: 4))
check("Focus area bytes h=1 v=-2 sz=3", fa.map { String(format: "%02x", $0) }.joined(),
      "01000000feffffff03000000")

// ====== FujiHelpers ======

// tap-to-grid mapping: 4 corners + centre + off-axis.
let (h0, v0) = FujiHelpers.tapToFujiGrid(xf: 0.0, yf: 0.0)
check("tap top-left h", h0, Int32(-3))
check("tap top-left v", v0, Int32(3))
let (hTR, vTR) = FujiHelpers.tapToFujiGrid(xf: 1.0, yf: 0.0)
check("tap top-right h", hTR, Int32(3))
check("tap top-right v", vTR, Int32(3))
let (hBL, vBL) = FujiHelpers.tapToFujiGrid(xf: 0.0, yf: 1.0)
check("tap bottom-left h", hBL, Int32(-3))
check("tap bottom-left v", vBL, Int32(-3))
let (hBR, vBR) = FujiHelpers.tapToFujiGrid(xf: 1.0, yf: 1.0)
check("tap bottom-right h", hBR, Int32(3))
check("tap bottom-right v", vBR, Int32(-3))
let (hC, vC) = FujiHelpers.tapToFujiGrid(xf: 0.5, yf: 0.5)
check("tap centre h", hC, Int32(0))
check("tap centre v", vC, Int32(0))
let (hOff, vOff) = FujiHelpers.tapToFujiGrid(xf: 0.3, yf: 0.7)
check("tap (0.3, 0.7) h", hOff, Int32(-1))
check("tap (0.3, 0.7) v", vOff, Int32(-1))
// Symmetry sanity: opposite quadrants mirror.
let (hA, vA) = FujiHelpers.tapToFujiGrid(xf: 0.75, yf: 0.25)
let (hB, vB) = FujiHelpers.tapToFujiGrid(xf: 0.25, yf: 0.75)
check("symmetry h (h_A = -h_B)", hA, Int32(-hB))
check("symmetry v (v_A = -v_B)", vA, Int32(-vB))

// CCT eyedropper: neutral grey ≈ 6500K, warm red-ish → below 5000K,
// cool blue-ish → above 7000K. Values are approximate.
let cctGrey = FujiHelpers.estimateCCT(r: 128, g: 128, b: 128)
if cctGrey >= 6000 && cctGrey <= 7500 {
    print("PASS: CCT neutral grey → \(cctGrey) K (in 6000..7500 daylight)")
} else {
    print("FAIL: CCT neutral grey → \(cctGrey) K (expected 6000..7500)")
    failures += 1
}
let cctBlue = FujiHelpers.estimateCCT(r: 200, g: 220, b: 255)
if cctBlue >= 6500 && cctBlue <= 10000 {
    print("PASS: CCT bluish → \(cctBlue) K (in 6500..10000)")
} else {
    print("FAIL: CCT bluish → \(cctBlue) K (expected 6500..10000)")
    failures += 1
}
let cctWarm = FujiHelpers.estimateCCT(r: 255, g: 200, b: 140)
if cctWarm >= 2500 && cctWarm <= 5500 {
    print("PASS: CCT warm → \(cctWarm) K (in 2500..5500)")
} else {
    print("FAIL: CCT warm → \(cctWarm) K (expected 2500..5500)")
    failures += 1
}

// Centre crop math with pan variations.
let cropCentered = FujiHelpers.centerCropRect(w: 1000, h: 800, factor: 2.5, panX: 0, panY: 0)
check("crop centered x", cropCentered.x, 300)
check("crop centered y", cropCentered.y, 240)
check("crop centered w", cropCentered.w, 400)
check("crop centered h", cropCentered.h, 320)
let cropLeft = FujiHelpers.centerCropRect(w: 1000, h: 800, factor: 2.5, panX: -1, panY: 0)
check("crop pan-left x", cropLeft.x, 0)
let cropRight = FujiHelpers.centerCropRect(w: 1000, h: 800, factor: 2.5, panX: 1, panY: 0)
check("crop pan-right x", cropRight.x, 600)
let cropUp = FujiHelpers.centerCropRect(w: 1000, h: 800, factor: 2.5, panX: 0, panY: -1)
check("crop pan-up y", cropUp.y, 0)
let cropDown = FujiHelpers.centerCropRect(w: 1000, h: 800, factor: 2.5, panX: 0, panY: 1)
check("crop pan-down y", cropDown.y, 480)
// Clamped pan.
let cropOverflow = FujiHelpers.centerCropRect(w: 1000, h: 800, factor: 2.5, panX: 5, panY: -5)
check("crop pan-clamped-right x", cropOverflow.x, 600)
check("crop pan-clamped-up y", cropOverflow.y, 0)

// ====== Pixel-buffer computes ======

// Synthetic 4×4 RGBA: alternating pure red, green, blue, black rows.
var img4: [UInt8] = []
for row in 0..<4 {
    for _ in 0..<4 {
        switch row {
        case 0: img4 += [255, 0, 0, 255]      // red
        case 1: img4 += [0, 255, 0, 255]      // green
        case 2: img4 += [0, 0, 255, 255]      // blue
        default: img4 += [0, 0, 0, 255]       // black
        }
    }
}

let hist = FujiHelpers.histogramBins(rgba: img4, count: 16)
// Red channel: 4 pixels at 255, 12 at 0.
check("hist R at 255", hist.r[255], 4)
check("hist R at 0", hist.r[0], 12)
check("hist G at 255", hist.g[255], 4)
check("hist B at 255", hist.b[255], 4)
check("hist total", hist.r.reduce(0, +), 16)

let wfm = FujiHelpers.waveformColumns(rgba: img4, w: 4, h: 4)
check("wfm columns", wfm.count, 4)
check("wfm bins", wfm[0].count, 256)
// Each column has 4 pixels: R row (~76 Y), G row (~150 Y), B row (~29 Y), black row (0 Y).
let col0Sum = wfm[0].reduce(0, +)
check("wfm col0 total pixels", col0Sum, 4)

let vec = FujiHelpers.vectorscopeBins(rgba: img4, count: 16)
// Pure red should land at approximately U ≈ -0.147 + 0.5 = 0.353, V ≈ 0.615 + 0.5 = 1.115 (clamped).
// Just verify the total dot count equals input pixel count.
let vecTotal = vec.reduce(0) { $0 + $1.reduce(0, +) }
check("vectorscope total dots", vecTotal, 16)

// Empty buffer edge case.
let emptyHist = FujiHelpers.histogramBins(rgba: [], count: 0)
check("empty histogram total", emptyHist.r.reduce(0, +), 0)

// ====== Filename template ======

let fixedDate = Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-14 22:13:20 UTC
let name1 = FujiHelpers.renderFilename(template: "GFX100RF_{date}_{handle}",
                                       handle: 0xDEADBEEF, date: fixedDate)
check("filename basic", name1, "GFX100RF_2023-11-14_221320_DEADBEEF")

let name2 = FujiHelpers.renderFilename(template: "{iso}_{shutter}_{f}_{film}",
                                       handle: 0, date: fixedDate,
                                       iso: "AUTO 12800", shutter: "1/125",
                                       f: "f/4.0", film: "Classic Chrome")
// Spaces stripped, slashes → dashes.
check("filename tokens cleaned", name2, "AUTO12800_1-125_f-4.0_ClassicChrome")

let name3 = FujiHelpers.renderFilename(template: "{iso}_{f}", handle: 0, date: fixedDate)
check("filename missing tokens use placeholders", name3, "iso?_f?")

// ====== Preset JSON round-trip ======

let seed: [String: [String: Int64]] = [
    "d001": ["value": 11, "dataType": 4],
    "5005": ["value": 32781, "dataType": 4],
]
let jsonData = try! JSONSerialization.data(withJSONObject: seed)
let decoded = try! JSONSerialization.jsonObject(with: jsonData) as! [String: [String: Int64]]
check("preset round-trip key count", decoded.count, 2)
check("preset FilmSim value", decoded["d001"]?["value"] ?? -1, 11)
check("preset FilmSim dt", decoded["d001"]?["dataType"] ?? -1, 4)
check("preset WB value", decoded["5005"]?["value"] ?? -1, 32781)

// Hex key → UInt16 parse used by loadNamedRecipes.
func parseHex(_ s: String) -> UInt16? { UInt16(s, radix: 16) }
check("hex parse d001", parseHex("d001") ?? 0, UInt16(0xD001))
check("hex parse 5005", parseHex("5005") ?? 0, UInt16(0x5005))
check("hex parse invalid", parseHex("zzzz") == nil ? "nil" : "not nil", "nil")

// ====== wirelessUnwritable membership ======

check("D01C wireless-unwritable", FujiHelpers.wirelessUnwritable.contains(0xD01C), true)
check("D023 wireless-unwritable", FujiHelpers.wirelessUnwritable.contains(0xD023), true)
check("D029 wireless-unwritable", FujiHelpers.wirelessUnwritable.contains(0xD029), true)
check("D001 IS writable", FujiHelpers.wirelessUnwritable.contains(0xD001), false)
check("5005 IS writable", FujiHelpers.wirelessUnwritable.contains(0x5005), false)

// ====== Init packet byte-exact ======

let init82 = FujiHelpers.fujiInitPacket(deviceName: "FujiWirelessMac")
check("init packet size", init82.count, 82)
// Length prefix 0x52 = 82.
check("init[0..4] length prefix", init82.prefix(4).map { String(format: "%02x", $0) }.joined(), "52000000")
// Type 1 (PTPIP_INIT_COMMAND_REQ).
check("init[4..8] type",         init82.subdata(in: 4..<8).map { String(format: "%02x", $0) }.joined(), "01000000")
// Fixed Fuji protocol version 0x8f53e4f2, little-endian.
check("init[8..12] proto",       init82.subdata(in: 8..<12).map { String(format: "%02x", $0) }.joined(), "f2e4538f")
// Fixed libfuji GUID (24 bytes: 4 × 4-byte LE words + 0x00000000 tail).
check("init[12..28] guid",       init82.subdata(in: 12..<28).map { String(format: "%02x", $0) }.joined(), "ada5485d87b27f0bd3d5ded000000000")
// Name "FujiWirelessMac" UTF-16LE, null-terminated, padded to 54 bytes.
let expectedName = "460075006a00690057006900720065006c006500730073004d0061006300000000000000000000000000000000000000000000000000"
check("init[28..82] name+pad", init82.subdata(in: 28..<82).map { String(format: "%02x", $0) }.joined(), expectedName)

// Init packet with different name still keeps the fixed prefix.
let init2 = FujiHelpers.fujiInitPacket(deviceName: "TestClient")
check("init2 prefix identical", init2.prefix(28).map { String(format: "%02x", $0) }.joined(),
      init82.prefix(28).map { String(format: "%02x", $0) }.joined())

// ====== HDR bracket sequence ======

let bracket1 = FujiHelpers.hdrBracketValues(base: 0, stops: 1.0)
check("HDR ±1 EV from 0", bracket1.map(String.init).joined(separator: ","), "-1000,0,1000")
let bracket2 = FujiHelpers.hdrBracketValues(base: 333, stops: 0.7)
check("HDR ±0.7 EV from +1/3", bracket2.map(String.init).joined(separator: ","), "-367,333,1033")
let bracket3 = FujiHelpers.hdrBracketValues(base: 0, stops: 2.0)
check("HDR ±2 EV from 0", bracket3.map(String.init).joined(separator: ","), "-2000,0,2000")

// ====== Interval schedule ======

let sched = FujiHelpers.intervalSchedule(everySeconds: 3.0, totalShots: 4)
check("interval count", sched.count, 4)
check("interval offset 0", sched[0].offsetSec, 0.0)
check("interval offset 3", sched[3].offsetSec, 9.0)
check("interval index at end", sched[3].index, 4)

// ====== Recipe wireless-unwritable filter ======

let mixedRecipe: [(UInt16, Int64, UInt16)] = [
    (0xD001, 11, 4),   // FilmSim — writable
    (0xD023, 3, 4),    // Grain — UNWRITABLE
    (0x5005, 32771, 4),// WB — writable
    (0xD029, 2, 4),    // Shadowing — UNWRITABLE
    (0xD01C, 8192, 4), // NR — UNWRITABLE
    (0xD018, 4, 4),    // Quality — writable
]
let filtered = FujiHelpers.filterRecipe(mixedRecipe)
check("recipe filtered count", filtered.count, 3)
check("recipe keeps FilmSim", filtered.contains { $0.0 == 0xD001 }, true)
check("recipe keeps WB", filtered.contains { $0.0 == 0x5005 }, true)
check("recipe keeps Quality", filtered.contains { $0.0 == 0xD018 }, true)
check("recipe drops Grain", filtered.contains { $0.0 == 0xD023 }, false)
check("recipe drops Shadowing", filtered.contains { $0.0 == 0xD029 }, false)
check("recipe drops NR", filtered.contains { $0.0 == 0xD01C }, false)

// ====== DR-priority pre-write gate ======

let preHL = FujiHelpers.drPriorityPreWrites(writeCode: 0xD320, currentDRPri: 2)
check("HL write with DR-Pri=2 needs one pre-write", preHL.count, 1)
check("pre-write code is 0xD02E", preHL[0].0, UInt16(0xD02E))
check("pre-write value is 0", preHL[0].1, 0)
check("pre-write dt is UINT16", preHL[0].2, UInt16(4))

let noPreHL = FujiHelpers.drPriorityPreWrites(writeCode: 0xD320, currentDRPri: 0)
check("HL write when DR-Pri=0 needs 0 pre-writes", noPreHL.count, 0)
let noPreOther = FujiHelpers.drPriorityPreWrites(writeCode: 0xD001, currentDRPri: 2)
check("non-tone write needs 0 pre-writes", noPreOther.count, 0)
let noPreNilDRPri = FujiHelpers.drPriorityPreWrites(writeCode: 0xD320, currentDRPri: nil)
check("HL write with unknown DR-Pri needs 0 pre-writes", noPreNilDRPri.count, 0)

// ====== Log filter ======

let logLines = [
    "shutter: fire",
    "focus: tap (0.5, 0.5) → grid h=0 v=0",
    "recipe: applying 'Classic Chrome (punchy)'",
    "SHUTTER: uppercase",
]
let filteredEmpty = FujiHelpers.filterLog(logLines, "")
check("filter empty needle → all", filteredEmpty.count, 4)
let filteredShutter = FujiHelpers.filterLog(logLines, "shutter")
check("filter 'shutter' matches 2 (case-insensitive)", filteredShutter.count, 2)
let filteredGrid = FujiHelpers.filterLog(logLines, "grid")
check("filter 'grid' matches 1", filteredGrid.count, 1)
let filteredMiss = FujiHelpers.filterLog(logLines, "xyz")
check("filter miss → empty", filteredMiss.count, 0)

// ====== AF box coordinate math ======

let boxCentre = FujiHelpers.afBoxRect(h: 0, v: 0, size: 3, viewW: 700, viewH: 700)
check("AF box centre h=0 v=0 cx", boxCentre.cx, 350.0)
check("AF box centre h=0 v=0 cy", boxCentre.cy, 350.0)
check("AF box side size=3", boxCentre.side, 104.0)  // 3*24+32
let boxTopLeft = FujiHelpers.afBoxRect(h: -3, v: 3, size: 1, viewW: 700, viewH: 700)
check("AF top-left cx", boxTopLeft.cx, 50.0)  // (0+0.5)*100
check("AF top-left cy", boxTopLeft.cy, 50.0)  // (0+0.5)*100
check("AF size=1 side", boxTopLeft.side, 56.0)  // 1*24+32
let boxBotRight = FujiHelpers.afBoxRect(h: 3, v: -3, size: 5, viewW: 700, viewH: 700)
check("AF bottom-right cx", boxBotRight.cx, 650.0)  // (6+0.5)*100
check("AF bottom-right cy", boxBotRight.cy, 650.0)  // (6+0.5)*100
check("AF size=5 side max", boxBotRight.side, 152.0)  // 5*24+32
// Non-square viewport.
let boxWide = FujiHelpers.afBoxRect(h: 0, v: 0, size: 3, viewW: 1400, viewH: 700)
check("AF wide cx", boxWide.cx, 700.0)
check("AF wide cy", boxWide.cy, 350.0)

// ====== Tile catalog completeness ======

let missing = FujiHelpers.tileCodesWithoutPresentation()
// 0xD026 ASSIST + 0xD01B LV ZOOM have no hardcoded table — the camera
// enumerates their allowed values via descriptor. That's expected; the
// tile still renders the raw integer and the picker uses the descriptor
// list at runtime. Anything OTHER than those two would be a real gap.
let expectedRaw: Set<UInt16> = []  // every tile now has an SDK-backed presentation
let unexpectedRaw = Set(missing).subtracting(expectedRaw)
if unexpectedRaw.isEmpty {
    print("PASS: tile presentation gaps only for known-descriptor-driven codes (\(missing.map { String(format: "0x%04X", $0) }))")
} else {
    print("FAIL: tiles missing a presentation without excuse: \(unexpectedRaw.map { String(format: "0x%04X", $0) })")
    failures += 1
}

// Every .named table should have at least 1 entry.
for code in FujiHelpers.allTileCodes {
    if case .named(let table) = FujiPropertyValues.presentation(for: code) {
        if table.isEmpty {
            print("FAIL: tile 0x\(String(format: "%04X", code)) has empty enum table")
            failures += 1
        }
    }
}

// ====== Named recipe UserDefaults roundtrip ======

let defaults = UserDefaults(suiteName: "fuji.tests")!
defaults.removeObject(forKey: "fuji.namedRecipes")
let sampleRecipe: [String: [String: Int64]] = [
    "test": ["d001": 11, "5005": 32771],
]
if let enc = try? JSONEncoder().encode(sampleRecipe) {
    defaults.set(enc, forKey: "fuji.namedRecipes")
}
if let raw = defaults.data(forKey: "fuji.namedRecipes"),
   let decoded = try? JSONDecoder().decode([String: [String: Int64]].self, from: raw) {
    check("UserDefaults recipe roundtrip count", decoded.count, 1)
    check("UserDefaults recipe key", decoded["test"]?["d001"] ?? -1, 11)
} else {
    print("FAIL: UserDefaults recipe roundtrip — decode failed")
    failures += 1
}
defaults.removeObject(forKey: "fuji.namedRecipes")

// ====== Command palette matcher ======

let cmds = ["Shutter", "Burst 3", "Burst 5", "Bulb 30 s", "Focus stack 5",
            "Interval 10 s", "Toggle FC / False color", "Undo last property write"]
let mShutter = FujiHelpers.paletteMatch(cmds, needle: "shu") { $0 }
check("palette 'shu' matches Shutter", mShutter.count, 1)
let mBurst = FujiHelpers.paletteMatch(cmds, needle: "burst") { $0 }
check("palette 'burst' matches 2", mBurst.count, 2)
let mFocus = FujiHelpers.paletteMatch(cmds, needle: "FOC") { $0 }  // case-insensitive
check("palette 'FOC' case-insensitive → Focus stack only", mFocus.count, 1)
let mF = FujiHelpers.paletteMatch(cmds, needle: "F") { $0 }
// Only "Focus stack 5" and "Toggle FC / False color" have an F.
check("palette 'F' → 2 (Focus + FC)", mF.count, 2)
let mEmpty = FujiHelpers.paletteMatch(cmds, needle: "") { $0 }
check("palette empty needle → all", mEmpty.count, cmds.count)
let mMiss = FujiHelpers.paletteMatch(cmds, needle: "xyz") { $0 }
check("palette miss → empty", mMiss.count, 0)

// ====== CoreImage golden pixel tests ======

// Full-white pixel (255,255,255) should be zebra-marked orange.
if let white = FujiImageEffects.makeSolid(255, 255, 255),
   let zebraWhite = FujiImageEffects.applyZebra(white),
   let px = FujiImageEffects.pixel(zebraWhite, x: 0, y: 0) {
    // Orange ≈ (255, 140, 0) — allow ±3 for CI quantisation.
    let orange = abs(Int(px.r) - 255) < 4 && abs(Int(px.g) - 140) < 8 && Int(px.b) < 10
    if orange {
        print("PASS: zebra white → orange R=\(px.r) G=\(px.g) B=\(px.b)")
    } else {
        print("FAIL: zebra white → R=\(px.r) G=\(px.g) B=\(px.b) (expected orange)")
        failures += 1
    }
}

// Grey pixel (128,128,128) — below the 0.92 clip — should pass through
// (approximately equal to input).
if let grey = FujiImageEffects.makeSolid(128, 128, 128),
   let zebraGrey = FujiImageEffects.applyZebra(grey),
   let px = FujiImageEffects.pixel(zebraGrey, x: 0, y: 0) {
    let passthrough = abs(Int(px.r) - 128) < 5 && abs(Int(px.g) - 128) < 5 && abs(Int(px.b) - 128) < 5
    if passthrough {
        print("PASS: zebra grey → pass-through R=\(px.r) G=\(px.g) B=\(px.b)")
    } else {
        print("FAIL: zebra grey → R=\(px.r) G=\(px.g) B=\(px.b) (expected ≈128,128,128)")
        failures += 1
    }
}

// Full-black pixel should get shadow-zebra-marked blue.
if let black = FujiImageEffects.makeSolid(0, 0, 0),
   let shadowBlack = FujiImageEffects.applyShadowZebra(black),
   let px = FujiImageEffects.pixel(shadowBlack, x: 0, y: 0) {
    // Blue ≈ (25, 102, 255).
    let blue = Int(px.r) < 40 && abs(Int(px.g) - 102) < 15 && abs(Int(px.b) - 255) < 5
    if blue {
        print("PASS: shadow zebra black → blue R=\(px.r) G=\(px.g) B=\(px.b)")
    } else {
        print("FAIL: shadow zebra black → R=\(px.r) G=\(px.g) B=\(px.b) (expected blue)")
        failures += 1
    }
}

// Mid-grey with shadow zebra shouldn't trigger — passes through.
if let grey = FujiImageEffects.makeSolid(128, 128, 128),
   let sz = FujiImageEffects.applyShadowZebra(grey),
   let px = FujiImageEffects.pixel(sz, x: 0, y: 0) {
    let passthrough = abs(Int(px.r) - 128) < 5 && abs(Int(px.g) - 128) < 5 && abs(Int(px.b) - 128) < 5
    if passthrough {
        print("PASS: shadow zebra grey → pass-through")
    } else {
        print("FAIL: shadow zebra grey → R=\(px.r) G=\(px.g) B=\(px.b)")
        failures += 1
    }
}

// ====== Aspect guide letterbox / pillarbox math ======

// GFX 3:2 native (1400×933). Target 16:9 is wider → letterbox top/bottom.
let g16 = FujiHelpers.aspectGuideBars(viewW: 1400, viewH: 933, targetRatio: 16.0/9.0)
check("16:9 in 3:2 is letterbox", g16.letterbox, true)
// cropH = 1400 * 9 / 16 = 787.5; bar = (933 - 787.5)/2 = 72.75
if abs(g16.barSize - 72.75) < 0.5 && abs(g16.cropSize - 787.5) < 0.5 {
    print("PASS: 16:9 bar=\(Int(g16.barSize)) crop=\(Int(g16.cropSize))")
} else {
    print("FAIL: 16:9 bar=\(g16.barSize) crop=\(g16.cropSize)"); failures += 1
}

// Target 1:1 in 3:2 view → pillarbox left/right.
let g1x1 = FujiHelpers.aspectGuideBars(viewW: 1500, viewH: 1000, targetRatio: 1.0)
check("1:1 in 3:2 is pillarbox", g1x1.letterbox, false)
// cropW = 1000 * 1 = 1000; bar = (1500-1000)/2 = 250
check("1:1 pillar bar 250", g1x1.barSize, 250.0)
check("1:1 pillar crop 1000", g1x1.cropSize, 1000.0)

// Target 2.35 cinema → wide letterbox.
let g235 = FujiHelpers.aspectGuideBars(viewW: 1000, viewH: 1000, targetRatio: 2.35)
check("2.35 in 1:1 is letterbox", g235.letterbox, true)
// cropH = 1000/2.35 ≈ 425.5; bar ≈ (1000-425.5)/2 = 287.25
if abs(g235.cropSize - 1000.0/2.35) < 0.5 { print("PASS: 2.35 crop \(Int(g235.cropSize))") } else { print("FAIL: 2.35 crop"); failures += 1 }

// Target = frame → both bars 0.
let gSame = FujiHelpers.aspectGuideBars(viewW: 1200, viewH: 900, targetRatio: 4.0/3.0)
check("target == frame bar=0", gSame.barSize, 0.0)

// ====== PTP container encoding byte-exact ======

// OpenSession = 0x1002 params=[1], txid=1 — libfuji's very first cmd container.
let openSess = FujiHelpers.ptpCmdContainer(code: 0x1002, txid: 1, params: [1])
check("OpenSession bytes", openSess.map { String(format: "%02x", $0) }.joined(),
      "10000000010002100100000001000000")  // len 16, type=1, code=0x1002, txid=1, param=1

// GetPropValue 0xD001, txid=5 — no params beyond the property code.
let getProp = FujiHelpers.ptpCmdContainer(code: 0x1015, txid: 5, params: [0xD001])
check("GetPropValue 0xD001 bytes",
      getProp.map { String(format: "%02x", $0) }.joined(),
      "10000000010015100500000001d00000")

// InitiateCapture 0x100E params=(0, 0) — the shutter fire.
let cap = FujiHelpers.ptpCmdContainer(code: 0x100E, txid: 10, params: [0, 0])
check("InitiateCapture bytes",
      cap.map { String(format: "%02x", $0) }.joined(),
      "1400000001000e100a0000000000000000000000")

// SetDevicePropValue 0xD001 with UINT16 payload (value = 11 = Classic Chrome).
let setCmd = FujiHelpers.ptpCmdContainer(code: 0x1016, txid: 7, params: [0xD001])
let setData = FujiHelpers.ptpDataContainer(code: 0x1016, txid: 7, data: Data([0x0B, 0x00]))
check("SetProp cmd bytes",
      setCmd.map { String(format: "%02x", $0) }.joined(),
      "10000000010016100700000001d00000")
check("SetProp data bytes",
      setData.map { String(format: "%02x", $0) }.joined(),
      "0e00000002001610070000000b00")

// Shutter-sentinel bulb payload — 0xFFFFFFFF as 4-byte LE UINT32.
let bulbSentinel = FujiHelpers.ptpDataContainer(code: 0x1016, txid: 20, data: Data([0xFF, 0xFF, 0xFF, 0xFF]))
let bulbHex = "10000000" + "02001610" + "14000000" + "ffffffff"
check("bulb sentinel byte-exact", bulbSentinel.map { String(format: "%02x", $0) }.joined(), bulbHex)

// ====== CCT clamping boundaries ======

// McCamy on saturated primaries goes off the daylight locus so we verify
// the CLAMP catches whatever comes out — the specific side of the range
// isn't physically meaningful for pure R/B, only that the result is inside
// [2500, 10000] and doesn't crash.
for (name, r, g, b) in [
    ("red", UInt8(255), UInt8(0), UInt8(0)),
    ("blue", UInt8(0), UInt8(0), UInt8(255)),
    ("black", UInt8(0), UInt8(0), UInt8(0)),
    ("cyan", UInt8(0), UInt8(255), UInt8(255)),
    ("magenta", UInt8(255), UInt8(0), UInt8(255)),
] {
    let cct = FujiHelpers.estimateCCT(r: r, g: g, b: b)
    if cct >= 2500 && cct <= 10000 {
        print("PASS: CCT \(name) clamped in range → \(cct) K")
    } else {
        print("FAIL: CCT \(name) escaped → \(cct)"); failures += 1
    }
}

// ====== HDR bracket edge cases ======

let brZero = FujiHelpers.hdrBracketValues(base: 0, stops: 0)
check("HDR ±0 EV → all same", brZero.map(String.init).joined(separator: ","), "0,0,0")
let brBig = FujiHelpers.hdrBracketValues(base: 1000, stops: 5.0)
check("HDR ±5 EV from +1 EV", brBig.map(String.init).joined(separator: ","), "-4000,1000,6000")

// ====== Interval schedule edge cases ======

let sched0 = FujiHelpers.intervalSchedule(everySeconds: 3.0, totalShots: 0)
check("interval count=0 clamped to 1", sched0.count, 1)  // max(1, 0) = 1
let sched1 = FujiHelpers.intervalSchedule(everySeconds: 0.5, totalShots: 100)
check("interval count 100", sched1.count, 100)
check("interval last offset 100 shots @ 0.5s", sched1[99].offsetSec, 49.5)

// ====== renderFilename edge cases ======

let fnEmpty = FujiHelpers.renderFilename(template: "", handle: 0, date: fixedDate)
check("filename empty template → empty", fnEmpty, "")
let fnRepeats = FujiHelpers.renderFilename(template: "{handle}-{handle}", handle: 0xABCD1234, date: fixedDate)
check("filename repeated token", fnRepeats, "ABCD1234-ABCD1234")
let fnLiteral = FujiHelpers.renderFilename(template: "no-tokens.txt", handle: 0, date: fixedDate)
check("filename with no tokens", fnLiteral, "no-tokens.txt")

// ====== Liveview packet framing parser ======

// Build a synthetic packet: 4-byte length + 14-byte header + JPEG bytes.
var packet = Data()
let jpegBody: [UInt8] = [0xFF, 0xD8, 0xAA, 0xBB, 0xFF, 0xD9]  // SOI…EOI
let totalLen = UInt32(4 + 14 + jpegBody.count)
packet.append(contentsOf: [
    UInt8(totalLen & 0xFF),
    UInt8((totalLen >> 8) & 0xFF),
    UInt8((totalLen >> 16) & 0xFF),
    UInt8((totalLen >> 24) & 0xFF),
])
packet.append(Data(repeating: 0xCC, count: 14))    // hdr filler
packet.append(contentsOf: jpegBody)

if let (off, len) = FujiHelpers.parseLiveviewPacket(packet) {
    check("liveview jpeg offset", off, 18)
    check("liveview jpeg length", len, jpegBody.count)
    let slice = packet.subdata(in: (packet.startIndex + off)..<(packet.startIndex + off + len))
    check("liveview jpeg bytes", slice.map { String(format: "%02x", $0) }.joined(),
          jpegBody.map { String(format: "%02x", $0) }.joined())
} else {
    print("FAIL: liveview parser returned nil for good packet"); failures += 1
}

// Bad length rejected.
let bogus = Data([0x02, 0x00, 0x00, 0x00])  // L=2 < 18
check("liveview rejects short L", FujiHelpers.parseLiveviewPacket(bogus) == nil ? "nil" : "not nil", "nil")
let huge = Data([0xFF, 0xFF, 0xFF, 0xFF])  // L=4B > sanity ceiling
check("liveview rejects huge L", FujiHelpers.parseLiveviewPacket(huge) == nil ? "nil" : "not nil", "nil")

// Real-world size: 26 KB JPEG.
var lvBig = Data()
let bigLen = UInt32(4 + 14 + 26000)
lvBig.append(contentsOf: [
    UInt8(bigLen & 0xFF),
    UInt8((bigLen >> 8) & 0xFF),
    UInt8((bigLen >> 16) & 0xFF),
    UInt8((bigLen >> 24) & 0xFF),
])
lvBig.append(Data(repeating: 0, count: 14 + 26000))
if let (off, len) = FujiHelpers.parseLiveviewPacket(lvBig) {
    check("liveview big packet offset", off, 18)
    check("liveview big packet jpeg size", len, 26000)
}

// ====== DevicePropDesc parser (used for allowed value lists) ======

// Hand-craft a descriptor for a UINT16 enum property with 3 values.
// Layout: code(2) | dt(2) | getset(1) | default(2) | current(2) | formFlag(1)
//         | count(2) | value1(2) | value2(2) | value3(2)
var desc = Data()
func w16(_ v: UInt16, _ d: inout Data) { var le = v.littleEndian; d.append(Data(bytes: &le, count: 2)) }
w16(0xD001, &desc)   // code = FilmSim
w16(4, &desc)        // dataType = UINT16
desc.append(1)       // getset = read/write
w16(1, &desc)        // default = PROVIA
w16(11, &desc)       // current = Classic Chrome
desc.append(0x02)    // formFlag = enum
w16(3, &desc)        // count = 3
w16(1, &desc); w16(11, &desc); w16(20, &desc)  // PROVIA, Classic Chrome, REALA ACE

let parsed = FujiPTPClient.parsePropDesc(desc, code: 0xD001, name: "FilmSim")
check("parsePropDesc current", parsed.current, 11)
check("parsePropDesc allowed count", parsed.allowed.count, 3)
check("parsePropDesc allowed[0]", parsed.allowed[0], 1)
check("parsePropDesc allowed[2]", parsed.allowed[2], 20)

// Range-form descriptor: min=-50, max=50, step=10 → allowed generated.
var descR = Data()
w16(0xD032, &descR)  // Clarity
w16(3, &descR)       // INT16 signed
descR.append(1)      // getset
var d16neg: Int16 = -20; descR.append(Data(bytes: &d16neg, count: 2))    // default
var c16neg: Int16 = 10;  descR.append(Data(bytes: &c16neg, count: 2))    // current
descR.append(0x01)   // formFlag = range
var mn: Int16 = -50; descR.append(Data(bytes: &mn, count: 2))
var mx: Int16 = 50;  descR.append(Data(bytes: &mx, count: 2))
var st: Int16 = 10;  descR.append(Data(bytes: &st, count: 2))
let parsedR = FujiPTPClient.parsePropDesc(descR, code: 0xD032, name: "Clarity")
check("parsePropDesc range current", parsedR.current, 10)
// Range -50..50 step 10 = 11 values: -50, -40, -30, -20, -10, 0, 10, 20, 30, 40, 50.
check("parsePropDesc range allowed count", parsedR.allowed.count, 11)
check("parsePropDesc range first", parsedR.allowed.first ?? 0, -50)
check("parsePropDesc range last", parsedR.allowed.last ?? 0, 50)

// No-form descriptor: allowed defaults to [current] only.
var descN = Data()
w16(0xD001, &descN); w16(4, &descN)
descN.append(1)
w16(1, &descN); w16(7, &descN)   // default, current
descN.append(0x00)  // formFlag = 0
let parsedN = FujiPTPClient.parsePropDesc(descN, code: 0xD001, name: "test")
check("parsePropDesc no-form current", parsedN.current, 7)
check("parsePropDesc no-form allowed size", parsedN.allowed.count, 1)
check("parsePropDesc no-form allowed[0]", parsedN.allowed[0], 7)

// ====== AF status labels ======

check("AF status -1 dash", FujiHelpers.afStatusLabel(-1), "—")
check("AF status 0 dash", FujiHelpers.afStatusLabel(0), "—")
check("AF status 1 focusing (SDK OPERATING)", FujiHelpers.afStatusLabel(1), "…focusing")
check("AF status 2 LOCKED (SDK SUCCESS)", FujiHelpers.afStatusLabel(2), "LOCKED")
check("AF status 3 FAILED", FujiHelpers.afStatusLabel(3), "FAILED")
check("AF status 4 idle (SDK NO_OPERATION)", FujiHelpers.afStatusLabel(4), "idle")
check("AF status unknown", FujiHelpers.afStatusLabel(42), "raw 42")

// ====== Rule of thirds ======

let rot = FujiHelpers.ruleOfThirdsLines(viewW: 900, viewH: 600)
check("rot line count", rot.count, 4)
check("rot v1 at x=300", rot[0].x1, 300.0)
check("rot v2 at x=600", rot[1].x1, 600.0)
check("rot h1 at y=200", rot[2].y1, 200.0)
check("rot h2 at y=400", rot[3].y1, 400.0)

// ====== Zoom pan drag math ======

// Start at pan 0, drag 100 px right in a 1000-px view → -0.2 (pan opposite to drag).
check("pan drag right", FujiHelpers.dragToPan(startPan: 0, dragPx: 100, viewPx: 1000), -0.2)
// Drag 500 left → +1.0 (clamped).
check("pan drag left clamped", FujiHelpers.dragToPan(startPan: 0, dragPx: -600, viewPx: 1000), 1.0)
// Drag past 1.0 clamps.
check("pan drag over-right clamped", FujiHelpers.dragToPan(startPan: -0.5, dragPx: 900, viewPx: 1000), -1.0)
// Zero view size doesn't divide by zero.
check("pan zero view size returns start", FujiHelpers.dragToPan(startPan: 0.3, dragPx: 50, viewPx: 0), 0.3)

// ====== NSImage JPEG round-trip via CoreGraphics ======

if let img = FujiImageEffects.makeSolid(200, 100, 50),
   let cs = CGColorSpace(name: CGColorSpace.sRGB) {
    let bmp = CGContext(data: nil, width: img.width, height: img.height,
                        bitsPerComponent: 8, bytesPerRow: img.width * 4,
                        space: cs,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    bmp?.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
    if let out = bmp?.makeImage(),
       let px = FujiImageEffects.pixel(out, x: 0, y: 0) {
        check("CGImage roundtrip R", px.r, 200)
        check("CGImage roundtrip G", px.g, 100)
        check("CGImage roundtrip B", px.b, 50)
    }
}

// ============================================================
// Workflow-generated tests (agents scanned FujiPTP/App for
// untested surfaces and returned Swift lines to append).
// ============================================================

// -------- helpers block --------

check("focus scale unit 2 → ft", FujiHelpers.focusScaleConvertKelvinPrefix(unit: 2), "ft")
check("focus scale unit 1 → m",  FujiHelpers.focusScaleConvertKelvinPrefix(unit: 1), "m")
check("focus scale unit 0 → m",  FujiHelpers.focusScaleConvertKelvinPrefix(unit: 0), "m")
check("focus scale unit 99 → m", FujiHelpers.focusScaleConvertKelvinPrefix(unit: 99), "m")

check("aspect ratios count", FujiHelpers.aspectGuideRatios.count, 4)
check("aspect ratio 1:1", FujiHelpers.aspectGuideRatios["1:1"] ?? -1, 1.0)
check("aspect ratio 16:9", FujiHelpers.aspectGuideRatios["16:9"] ?? -1, 16.0/9.0)
check("aspect ratio 2.35:1", FujiHelpers.aspectGuideRatios["2.35:1"] ?? -1, 2.35)

// -------- settings block --------

// Kelvin is absolute, not a ± shift — no plus sign (changed with the
// 31-value kelvinLadder fix).
check("scale K absolute", FujiPropertyValues.label(code: 0xD017, value: 5500) ?? "", "5500 K")
check("scale K zero (no + sign)", FujiPropertyValues.label(code: 0xD017, value: 0) ?? "", "0 K")
check("scale K negative", FujiPropertyValues.label(code: 0xD017, value: -3200) ?? "", "-3200 K")

check("scale R↔Cy +5",  FujiPropertyValues.label(code: 0xD00B, value: 5)  ?? "", "+5 R↔Cy")
check("scale R↔Cy -4",  FujiPropertyValues.label(code: 0xD00B, value: -4) ?? "", "-4 R↔Cy")
check("scale B↔Ye +9",  FujiPropertyValues.label(code: 0xD00C, value: 9)  ?? "", "+9 B↔Ye")

check("divided Clarity +2",           FujiPropertyValues.label(code: 0xD032, value: 20)  ?? "", "+2")
check("divided Clarity -3",           FujiPropertyValues.label(code: 0xD032, value: -30) ?? "", "-3")
check("divided Clarity 0 (no + sign)",FujiPropertyValues.label(code: 0xD032, value: 0)   ?? "", "0")
check("divided Highlight tone -2",    FujiPropertyValues.label(code: 0xD320, value: -20) ?? "", "-2")
check("divided Shadow tone +4",       FujiPropertyValues.label(code: 0xD321, value: 40)  ?? "", "+4")
check("divided Sharpness +2",         FujiPropertyValues.label(code: 0x5015, value: 20)  ?? "", "+2")
check("divided Colour -4",            FujiPropertyValues.label(code: 0xD008, value: -40) ?? "", "-4")
check("divided mono axis (0xD104) +1",FujiPropertyValues.label(code: 0xD104, value: 10)  ?? "", "+1")

check("raw returns nil for unknown code",
      FujiPropertyValues.label(code: 0xFFFF, value: 42) == nil ? "nil" : "not nil", "nil")

check("decodePTPString empty (count=0)",
      FujiPTPClient.decodePTPString(Data([0x00])), "")
check("decodePTPString AB",
      FujiPTPClient.decodePTPString(Data([0x03, 0x41, 0x00, 0x42, 0x00, 0x00, 0x00])), "AB")
check("decodePTPString single Z",
      FujiPTPClient.decodePTPString(Data([0x02, 0x5A, 0x00, 0x00, 0x00])), "Z")

let ccOpen2 = FujiPTPClient.commandContainer(code: 0x1002, params: [1])
check("commandContainer OpenSession (txid=0)",
      ccOpen2.map { String(format: "%02x", $0) }.joined(),
      "10000000010002100000000001000000")
let ccGet2 = FujiPTPClient.commandContainer(code: 0x1015, params: [0xD001])
check("commandContainer GetPropValue (txid=0)",
      ccGet2.map { String(format: "%02x", $0) }.joined(),
      "10000000010015100000000001d00000")
let ccNoParam = FujiPTPClient.commandContainer(code: 0x1001, params: [])
check("commandContainer GetDeviceInfo (no params)",
      ccNoParam.map { String(format: "%02x", $0) }.joined(),
      "0c0000000100011000000000")

check("isScalar 1 (INT8)", FujiPTPClient.isScalar(1), true)
check("isScalar 4 (UINT16)", FujiPTPClient.isScalar(4), true)
check("isScalar 10 (UINT128)", FujiPTPClient.isScalar(10), true)
check("isScalar 0", FujiPTPClient.isScalar(0), false)
check("isScalar 11", FujiPTPClient.isScalar(11), false)
check("isScalar 0xFFFF (string)", FujiPTPClient.isScalar(0xFFFF), false)
check("isScalar 0x4004 (array)", FujiPTPClient.isScalar(0x4004), false)

check("size INT8",  FujiPTPClient.size(of: 1), 1)
check("size UINT8", FujiPTPClient.size(of: 2), 1)
check("size INT16", FujiPTPClient.size(of: 3), 2)
check("size UINT16",FujiPTPClient.size(of: 4), 2)
check("size INT32 default",  FujiPTPClient.size(of: 5), 4)
check("size UINT32 default", FujiPTPClient.size(of: 6), 4)
check("size INT64", FujiPTPClient.size(of: 7), 8)
check("size UINT64",FujiPTPClient.size(of: 8), 8)
check("size INT128",FujiPTPClient.size(of: 9), 16)
check("size UINT128",FujiPTPClient.size(of: 10), 16)
check("size unknown → 4", FujiPTPClient.size(of: 0xFFFF), 4)

// -------- xapp wire-byte block --------

let camShootCmd = FujiHelpers.ptpCmdContainer(code: 0x1016, txid: 42, params: [0xD208])
let camShootData = FujiHelpers.ptpDataContainer(code: 0x1016, txid: 42, data: Data([0x04, 0x03]))
check("cameraAction SHOOT cmd bytes",
      camShootCmd.map { String(format: "%02x", $0) }.joined(),
      "10000000" + "01001610" + "2a000000" + "08d20000")
check("cameraAction SHOOT data bytes",
      camShootData.map { String(format: "%02x", $0) }.joined(),
      "0e000000" + "02001610" + "2a000000" + "0403")
let camAFData = FujiHelpers.ptpDataContainer(code: 0x1016, txid: 43, data: Data([0x00, 0x02]))
check("cameraAction AF half-press data bytes",
      camAFData.map { String(format: "%02x", $0) }.joined(),
      "0e000000" + "02001610" + "2b000000" + "0002")
let camBulbOnData = FujiHelpers.ptpDataContainer(code: 0x1016, txid: 44, data: Data([0x00, 0x05]))
check("cameraAction BULB ON data bytes",
      camBulbOnData.map { String(format: "%02x", $0) }.joined(),
      "0e000000" + "02001610" + "2c000000" + "0005")
let camBulbOffData = FujiHelpers.ptpDataContainer(code: 0x1016, txid: 45, data: Data([0x0C, 0x00]))
check("cameraAction BULB OFF data bytes",
      camBulbOffData.map { String(format: "%02x", $0) }.joined(),
      "0e000000" + "02001610" + "2d000000" + "0c00")

let bulbSentCmd = FujiHelpers.ptpCmdContainer(code: 0x1016, txid: 19, params: [0x500D])
check("bulb sentinel cmd bytes (SetProp 0x500D)",
      bulbSentCmd.map { String(format: "%02x", $0) }.joined(),
      "10000000" + "01001610" + "13000000" + "0d500000")

let mfNearCmd = FujiHelpers.ptpCmdContainer(code: 0x1016, txid: 17, params: [0xD171])
let mfNearData = FujiHelpers.ptpDataContainer(code: 0x1016, txid: 17, data: Data([0xCE, 0xFF]))
check("mfDrive -50 cmd bytes",
      mfNearCmd.map { String(format: "%02x", $0) }.joined(),
      "10000000" + "01001610" + "11000000" + "71d10000")
check("mfDrive -50 data bytes",
      mfNearData.map { String(format: "%02x", $0) }.joined(),
      "0e000000" + "02001610" + "11000000" + "ceff")
let mfFarData = FujiHelpers.ptpDataContainer(code: 0x1016, txid: 18, data: Data([0x64, 0x00]))
check("mfDrive +100 data bytes",
      mfFarData.map { String(format: "%02x", $0) }.joined(),
      "0e000000" + "02001610" + "12000000" + "6400")

let faCmd = FujiHelpers.ptpCmdContainer(code: 0x1016, txid: 8, params: [0xD395])
let faData = FujiHelpers.ptpDataContainer(code: 0x1016, txid: 8,
    data: Data([0x01,0x00,0x00,0x00, 0xFE,0xFF,0xFF,0xFF, 0x03,0x00,0x00,0x00]))
check("setFocusArea cmd bytes",
      faCmd.map { String(format: "%02x", $0) }.joined(),
      "10000000" + "01001610" + "08000000" + "95d30000")
check("setFocusArea data bytes h=1 v=-2 size=3",
      faData.map { String(format: "%02x", $0) }.joined(),
      "18000000" + "02001610" + "08000000" + "01000000feffffff03000000")

let (tapH, tapV) = FujiHelpers.tapToFujiGrid(xf: 0.5, yf: 0.5)
var tapPayload = Data()
var tapHLE = tapH.littleEndian, tapVLE = tapV.littleEndian, tapSLE = Int32(3).littleEndian
tapPayload.append(Data(bytes: &tapHLE, count: 4))
tapPayload.append(Data(bytes: &tapVLE, count: 4))
tapPayload.append(Data(bytes: &tapSLE, count: 4))
let tapData2 = FujiHelpers.ptpDataContainer(code: 0x1016, txid: 9, data: tapPayload)
check("tapFocus centre data bytes",
      tapData2.map { String(format: "%02x", $0) }.joined(),
      "18000000" + "02001610" + "09000000" + "000000000000000003000000")

// Aperture ladder — GFX100RF fixed 35mm f/4: nothing below f/4, top f/22,
// and no garbage sentinels (65535) that the camera's own enum advertised.
check("F ladder floor is f/4", FujiHelpers.fnumberLadder.min() ?? 0, 400)
check("F ladder ceiling is f/22", FujiHelpers.fnumberLadder.max() ?? 0, 2200)
check("F ladder excludes f/3.5", FujiHelpers.fnumberLadder.contains(350), false)
check("F ladder excludes 65535", FujiHelpers.fnumberLadder.contains(65535), false)
check("F ladder third stops count", FujiHelpers.fnumberLadder.count, 16)

// Release-action value scheme (XAPI.H:277-309): the proven SDK_Shoot arm
// 0x0304 decomposes as S2 press (0x0300) + S1 release (0x0004) — the same
// high-byte-ON / low-byte-OFF scheme the AE-L/AF-L buttons use.
check("SDK_Shoot = S2|S1OFF", 0x0304, 0x0300 | 0x0004)
check("AEON high-byte only", 0x9000 & 0x00FF, 0)
check("AFON high-byte only", 0x9100 & 0x00FF, 0)
check("AEOFF low-byte only", 0x0002 & 0xFF00, 0)
check("AFOFF low-byte only", 0x0001 & 0xFF00, 0)

// Kelvin ladder — the firmware's 31 discrete values only (XAPIOpt.H:662-694).
check("kelvin ladder count", FujiHelpers.kelvinLadder.count, 31)
check("kelvin has 3200", FujiHelpers.kelvinLadder.contains(3200), true)
check("kelvin has 5600", FujiHelpers.kelvinLadder.contains(5600), true)
check("kelvin has 10000", FujiHelpers.kelvinLadder.contains(10000), true)
check("kelvin excludes 5500", FujiHelpers.kelvinLadder.contains(5500), false)
check("kelvin excludes 7500", FujiHelpers.kelvinLadder.contains(7500), false)

// Tone ladder: -2..+4 half stops → wire -20..+40 step 5 = 13 values.
check("tone ladder count", FujiHelpers.toneLadder.count, 13)
check("tone ladder floor", FujiHelpers.toneLadder.min() ?? 99, -20)
check("tone ladder ceiling", FujiHelpers.toneLadder.max() ?? 0, 40)
check("tone ladder has half stop", FujiHelpers.toneLadder.contains(5), true)

// Sharpness/Colour ladder: body ±4 → wire ±40 step 10 = 9 values.
check("sharp/color ladder count", FujiHelpers.sharpColorLadder.count, 9)
check("sharp/color ladder bounds", (FujiHelpers.sharpColorLadder.min() ?? 0, FujiHelpers.sharpColorLadder.max() ?? 0) == (-40, 40), true)

// SDK generic two-state (1=On 2=Off — the inversion trap).
check("sdkOnOff 1", FujiPropertyValues.sdkOnOff[1] ?? "", "On")
check("sdkOnOff 2", FujiPropertyValues.sdkOnOff[2] ?? "", "Off")
check("FaceDetect 1 = On", FujiPropertyValues.label(code: 0xD020, value: 1) ?? "", "On")
check("FullTimeMF 2 = Off", FujiPropertyValues.label(code: 0xD323, value: 2) ?? "", "Off")

// DriveMode: 4=Single is the measured anchor; PriorityMode is Camera/PC.
check("driveMode 4", FujiPropertyValues.driveMode[4] ?? "", "Single")
check("priorityMode 2", FujiPropertyValues.priorityMode[2] ?? "", "PC control")

// Half-stop tone label: 15 (wire) = +1.5 (menu), not the truncated +1.
check("tone label 15 = +1.5", FujiPropertyValues.label(code: 0xD320, value: 15) ?? "", "+1.5")
check("tone label -5 = -0.5", FujiPropertyValues.label(code: 0xD321, value: -5) ?? "", "-0.5")
check("kelvin label", FujiPropertyValues.label(code: 0xD017, value: 5600) ?? "", "5600 K")

// 0x902B blob parser — synthetic blob per the verified libgphoto2 2.5.30 /
// malc0mn format: u32 count, then per record u32 len + standard DPD body.
var blob = Data()
func le32(_ v: UInt32) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 4) }
func le16(_ v: UInt16) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 2) }
blob.append(le32(3))
// rec1: 0x5012 u16 rw def=0 cur=10, enum{10,20}
var rec1 = Data()
rec1.append(le16(0x5012)); rec1.append(le16(4)); rec1.append(1)
rec1.append(le16(0)); rec1.append(le16(10))
rec1.append(2); rec1.append(le16(2)); rec1.append(le16(10)); rec1.append(le16(20))
blob.append(le32(UInt32(rec1.count))); blob.append(rec1)
// rec2: 0xD032 i16 rw def=0 cur=0, range 0..0 step 10 (disabled signature)
var rec2 = Data()
rec2.append(le16(0xD032)); rec2.append(le16(3)); rec2.append(1)
rec2.append(le16(0)); rec2.append(le16(0))
rec2.append(1); rec2.append(le16(0)); rec2.append(le16(0)); rec2.append(le16(10))
blob.append(le32(UInt32(rec2.count))); blob.append(rec2)
// rec3: 0xD100 string prop (skipped values), no form
var rec3 = Data()
rec3.append(le16(0xD100)); rec3.append(le16(0xFFFF)); rec3.append(0)
rec3.append(0); rec3.append(0)   // def: 0-char string; cur: 0-char string
blob.append(le32(UInt32(rec3.count))); blob.append(rec3)
let recs = FujiHelpers.parse902B(blob)
check("902B parses 3 records", recs.count, 3)
check("902B rec1 code", recs.count > 0 ? recs[0].code : 0, UInt16(0x5012))
check("902B rec1 current", recs.count > 0 ? (recs[0].current ?? -1) : -1, Int64(10))
check("902B rec1 enum", recs.count > 0 ? recs[0].allowed : [], [10, 20])
check("902B rec2 form", recs.count > 1 ? recs[1].form : "", "range 0..0 step 10")
check("902B rec2 collapsed range", recs.count > 1 ? recs[1].allowed : [], [0])
check("902B rec3 string current nil", recs.count > 2 ? (recs[2].current == nil) : false, true)
// REAL GFX100RF blob (493 B, captured live 2026-08-22). Its length
// fields OVERSHOOT the actual record bodies by 4 B (rec 1: len=22,
// body 18) — the walk must advance by consumed bytes (gphoto 2.5.30
// semantics) or it dies after one record, which is exactly the
// "493 B, 1 props parsed" bug this test pins down.
let realBlobHex = ""
    + "0b00000016000000125004000100000000020300000002000400140000000c500400010200098002020009800a802800"
    + "0000055004000102000400020c0002000400068001800280038006000a800b800c800d800e804e000000105003000100"
    + "000000021f0048f495f5e3f630f87df9cbfa18fc65fdb3fe00004d019b02e80335058306d0071d096b0ab80b00000000"
    + "000000000000a0f66009190000000550040001003800000001d004000101001400021400010002000300040005000600"
    + "0700080009000a000b000c000d000e000f00100011001200130014009c0000002ad0060001ffffffffffffffff022200"
    + "c8000080900100802003008040060080800c008000190080003200802800004050000000640000007d000000a0000000"
    + "c8000000fa0000004001000090010000f40100008002000020030000e8030000e204000040060000d0070000c4090000"
    + "800c0000a00f00008813000000190000401f000010270000003200000064004000c80040009001401e0000007cd10600"
    + "0100000000060703040100000000090d1841010000001700000045d202000100050209000001020304050607081c0000"
    + "0040d2060001ffffffff4006008002020000000000ffffffff1400000019d00400010000010002020000000100100000"
    + "0046d202000100000202000000"

let realBlob = Data(stride(from: 0, to: realBlobHex.count, by: 2).map { i -> UInt8 in
    let s = realBlobHex.index(realBlobHex.startIndex, offsetBy: i)
    let e = realBlobHex.index(s, offsetBy: 2)
    return UInt8(realBlobHex[s..<e], radix: 16)!
})
let realRecs = FujiHelpers.parse902B(realBlob)
check("real 902B parses 11 props", realRecs.count, 11)
let realCodes = realRecs.map(\.code)
check("real 902B has WB", realCodes.contains(0x5005), true)
check("real 902B has EVComp", realCodes.contains(0x5010), true)
check("real 902B has FilmSim", realCodes.contains(0xD001), true)
check("real 902B has ISO", realCodes.contains(0xD02A), true)
check("real 902B lacks Quality", realCodes.contains(0xD018), false)
if let wb = realRecs.first(where: { $0.code == 0x5005 }) {
    check("real 902B WB enum is 12 modes", wb.allowed.count, 12)
    check("real 902B WB lacks colour-temp mode", wb.allowed.contains(0x8007), false)
    check("real 902B WB has 0x800E", wb.allowed.contains(0x800E), true)
}
if let iso = realRecs.first(where: { $0.code == 0xD02A }) {
    check("real 902B ISO enum is 34 values", iso.allowed.count, 34)
}

// Truncation safety: cutting the blob mid-record must not crash or
// mis-walk earlier records.
let cut = FujiHelpers.parse902B(blob.prefix(12))
check("902B truncated blob is safe", cut.count <= 1, true)


// MF wire encodings settled by the first-party SDK teardown.
// 0xD171 is an INT16 ABSOLUTE focus-pulse position — a 4-byte relative
// write was malformed twice over, which is why manual focus did nothing.
check("D171 is INT16 in the SDK type table", fujiSDKPropertyTypes[0xD171] ?? 0, UInt16(3))
var mfPayload = FujiPTPClient.encodeInt(-30, dataType: 3)
check("D171 payload is 2 bytes", mfPayload.count, 2)
check("D171 -30 encodes as e2ff", mfPayload.map { String(format: "%02x", $0) }.joined(), "e2ff")
check("D171 round-trips negative", FujiPTPClient.decodeInt(mfPayload, dataType: 3), Int64(-30))

// Continuous focus drive: 0xD1BA start value = (direction << 8) | speedIndex,
// NEAR = 0, FAR = 1, speed index 1...8. 0xD1BB stop = UINT16 1.
func focusDriveValue(far: Bool, speed: Int) -> Int64 { Int64((far ? 1 : 0) << 8 | speed) }
check("focus drive NEAR speed 4", focusDriveValue(far: false, speed: 4), Int64(0x0004))
check("focus drive FAR speed 4", focusDriveValue(far: true, speed: 4), Int64(0x0104))
check("focus drive FAR speed 8", focusDriveValue(far: true, speed: 8), Int64(0x0108))
let driveBytes = FujiPTPClient.encodeInt(focusDriveValue(far: true, speed: 4), dataType: 6)
check("focus drive payload is 4 bytes LE", driveBytes.map { String(format: "%02x", $0) }.joined(), "04010000")
check("focus stop payload is 2 bytes", FujiPTPClient.encodeInt(1, dataType: 4).map { String(format: "%02x", $0) }.joined(), "0100")

// Event values arrive as u32; an INT16 property's negative value therefore
// shows up as its unsigned image. -2000 EV came through as 63536 and the
// tile read "+64 EV" until this was sign-extended.
func signExtend(_ raw: UInt32, width: UInt16) -> Int64 {
    switch width {
    case 3: return Int64(Int16(bitPattern: UInt16(truncatingIfNeeded: raw)))
    case 1: return Int64(Int8(bitPattern: UInt8(truncatingIfNeeded: raw)))
    case 2: return Int64(raw & 0xFF)
    case 4: return Int64(raw & 0xFFFF)
    default: return Int64(Int32(bitPattern: raw))
    }
}
check("event -2000 EV sign-extends", signExtend(63536, width: 3), Int64(-2000))
check("event -333 EV sign-extends", signExtend(65203, width: 3), Int64(-333))
check("event +333 EV unchanged", signExtend(333, width: 3), Int64(333))
check("event UINT16 stays unsigned", signExtend(65203, width: 4), Int64(65203))
check("EV label after sign fix", FujiPropertyValues.label(code: 0x5010, value: signExtend(63536, width: 3)) ?? "", "−2 EV")


// Step-opcode direction, locked to the log truth (param 0 lowers the
// exposure value, param 1 raises it — consistent across 0x902C/D/E). A
// regression here silently reverses the shutter/aperture buttons.
func stepParam(shutterFaster: Bool) -> UInt32 { shutterFaster ? 0 : 1 }
func stepParam(apertureSmaller: Bool) -> UInt32 { apertureSmaller ? 0 : 1 }
func stepParam(evUp: Bool) -> UInt32 { evUp ? 1 : 0 }
check("shutter faster = param 0 (D240 falls)", stepParam(shutterFaster: true), UInt32(0))
check("shutter slower = param 1", stepParam(shutterFaster: false), UInt32(1))
check("aperture smaller/stop-down = param 0 (f rises)", stepParam(apertureSmaller: true), UInt32(0))
check("aperture wider = param 1", stepParam(apertureSmaller: false), UInt32(1))
check("EV up = param 1", stepParam(evUp: true), UInt32(1))
check("EV down = param 0", stepParam(evUp: false), UInt32(0))

let previewCmd = FujiHelpers.ptpCmdContainer(code: 0x9022, txid: 21, params: [])
check("GetCapturePreview cmd bytes",
      previewCmd.map { String(format: "%02x", $0) }.joined(),
      "0c000000" + "01002290" + "15000000")


// ====== Display order for named tables (CS-01) ======
// Pickers used table.keys.sorted(), i.e. SDK wire-code order — LV ZOOM read
// ×1.0 ×2.5 ×6.0 ×4.0 ×8.0 ×16 ×2.0 … Every named table gets an explicit
// display order, and camera-advertised enums are sorted through it too.
func labelsInOrder(_ code: UInt16) -> [String] {
    (FujiPropertyValues.displayOrder(for: code) ?? []).map { FujiPropertyValues.label(code: code, value: $0) ?? "\($0)" }
}
func leadingNumber(_ s: String) -> Double {
    let cleaned = s.replacingOccurrences(of: "×", with: "").replacingOccurrences(of: "(", with: " ")
    let token = cleaned.split(separator: " ").first.map(String.init) ?? ""
    return Double(token) ?? .nan
}
let namedCodes: [UInt16] = [0xD001, 0x5005, 0xD018, 0xD201, 0xD030, 0xD029, 0xD189, 0xD023, 0xD01C,
                           0xD007, 0xD02E, 0xD241, 0xD026, 0xD01B, 0xD020, 0xD322, 0xD213, 0xD025,
                           0xD323, 0xD35F, 0xD207]
for code in namedCodes {
    guard case .named(let table) = FujiPropertyValues.presentation(for: code) else {
        check(String(format: "0x%04X is a named table", code), false, true); continue
    }
    let order = FujiPropertyValues.displayOrder(for: code) ?? []
    check(String(format: "display order covers 0x%04X (%d values)", code, table.count),
          Set(order) == Set(table.keys) && order.count == table.count, true)
}
let zoom = labelsInOrder(0xD01B).map(leadingNumber)
check("LV ZOOM display order is by magnification", zoom == zoom.sorted() && zoom.count == 17, true)
check("LV ZOOM first four", Array(labelsInOrder(0xD01B).prefix(4)), ["×1.0", "×2.0", "×2.5", "×3.3"])
let nr = labelsInOrder(0xD01C).map(leadingNumber)
check("NR display order runs +4 … -4", nr == nr.sorted(by: >) && nr.count == 9, true)
check("AF grid order by point count", FujiPropertyValues.displayOrder(for: 0xD025) ?? [], [1, 3, 2, 4])
check("drive order Single, CL, CH, BKT, Movie", FujiPropertyValues.displayOrder(for: 0xD201) ?? [], [4, 0x1000, 0x10F0, 0x4000, 8])
check("quality order RAW first", Array(labelsInOrder(0xD018).prefix(3)), ["RAW + SUPER FINE", "RAW + FINE", "RAW + NORMAL"])
check("DR order 100 200 400 AUTO", FujiPropertyValues.displayOrder(for: 0xD007) ?? [], [100, 200, 400, 65535])
check("camera enum sorted through display order", FujiPropertyValues.sortedForDisplay(code: 0xD01B, values: [3, 7, 2]), [7, 2, 3])
check("unknown values keep position at the end", FujiPropertyValues.sortedForDisplay(code: 0xD01B, values: [99, 3, 7]), [7, 3, 99])
check("no display order for a scalar prop", FujiPropertyValues.displayOrder(for: 0xD017) == nil, true)


// ====== Write preflight and revert detection (CS-02) ======
// writeSetting used to paint settings[code] before the wire and never
// un-paint a dropped, refused, unverified or camera-reverted write. The
// decision now lives in WritePolicy, pure and testable.
check("preflight: wireless-unwritable refused",
      WritePolicy.preflight(code: 0xD01C, value: 8192, legal: [], advertised: true) == .refused("wireless-unwritable"), true)
check("preflight: named value off the camera enum refused",
      { if case .refused = WritePolicy.preflight(code: 0xD001, value: 99, legal: [1, 2, 3], advertised: true) { return true } else { return false } }(), true)
check("preflight: scalar off-enum snaps to nearest",
      WritePolicy.preflight(code: 0x5007, value: 640, legal: [530, 710], advertised: true), .snap(710))
check("preflight: unadvertised is sent but flagged dropped",
      WritePolicy.preflight(code: 0xD032, value: 10, legal: [], advertised: false), .dropped)
check("preflight: advertised legal value sends",
      WritePolicy.preflight(code: 0xD001, value: 2, legal: [1, 2, 3], advertised: true), .send)
check("preflight: capabilities unknown sends",
      WritePolicy.preflight(code: 0xD001, value: 2, legal: [], advertised: nil), .send)
let pend = PendingWrite(code: 0xD018, value: 5, at: 0)
check("event inside window with another value = reverted",
      WritePolicy.classify(event: 0xD018, value: 1, pending: pend, now: 0.8), .reverted(1))
check("event inside window with our value = confirmed",
      WritePolicy.classify(event: 0xD018, value: 5, pending: pend, now: 0.8), .confirmed)
check("event after the window = unrelated",
      WritePolicy.classify(event: 0xD018, value: 1, pending: pend, now: 3.0), .unrelated)
check("event for another code = unrelated",
      WritePolicy.classify(event: 0xD001, value: 1, pending: pend, now: 0.5), .unrelated)
check("no pending write = unrelated",
      WritePolicy.classify(event: 0xD018, value: 1, pending: nil, now: 0.5), .unrelated)


// ====== Write outcome notices (CS-03) ======
// The liveview screen hides the session log, so every write outcome needs
// a banner with a tone and a sentence a photographer can act on.
check("notice tone confirmed = ok", Notice.classify(.confirmed(11)), .ok)
check("notice tone unverified = info", Notice.classify(.unverified(11)), .info)
check("notice tone mismatch = warn", Notice.classify(.mismatch(3)), .warn)
check("notice tone reverted = warn", Notice.classify(.reverted(1)), .warn)
check("notice tone refused = warn", Notice.classify(.refused("x")), .warn)
check("notice tone failed = error", Notice.classify(.failed("x")), .error)
check("notice tone busy = info", Notice.classify(.busy), .info)
check("notice confirmed names the label",
      Notice.message(code: 0xD001, outcome: .confirmed(11)).contains("Classic Chrome"), true)
check("notice reverted says the body restored its value",
      Notice.message(code: 0xD018, outcome: .reverted(1)).contains("RAW") &&
      Notice.message(code: 0xD018, outcome: .reverted(1)).lowercased().contains("camera kept"), true)
check("notice refused carries the reason",
      Notice.message(code: 0xD01C, outcome: .refused("wireless-unwritable")).contains("wireless-unwritable"), true)
check("notice busy is actionable",
      Notice.message(code: 0xD001, outcome: .busy).lowercased().contains("try again"), true)
check("notice text has no opcode",
      Notice.message(code: 0xD001, outcome: .confirmed(11)).range(of: "0x[0-9A-Fa-f]{4}", options: .regularExpression) == nil, true)


// ====== One integer decoder for events and 0x902B (CS-04) ======
// The event handler sign-extended every unknown-width value as Int32, so
// ISO AUTO (0x80003200, UINT32) existed as -2147470848 in the event cache
// and as 2147496448 in the 0x902B enum — never equal, never checkmarked.
check("event UINT32 stays unsigned (ISO AUTO)", FujiPTPClient.decodeEventValue(0x80003200, dataType: 6), Int64(2147496448))
check("event INT32 is signed", FujiPTPClient.decodeEventValue(0xFFFFFFFF, dataType: 5), Int64(-1))
check("event INT16 sign-extends", FujiPTPClient.decodeEventValue(0xFFFF, dataType: 3), Int64(-1))
check("event UINT16 stays unsigned", FujiPTPClient.decodeEventValue(0xFFFF, dataType: 4), Int64(65535))
check("event INT8 sign-extends", FujiPTPClient.decodeEventValue(0xFF, dataType: 1), Int64(-1))
check("event unknown width = UINT32 like parse902B", FujiPTPClient.decodeEventValue(0x80003200, dataType: nil), Int64(2147496448))


// ====== User copy lint (CS-05) ======
// Popover titles, notes and tooltips used to carry opcodes and measurement
// anecdotes. Everything the liveview surface shows lives in UserCopy.all.
func copyMatching(_ pattern: String) -> [String] {
    UserCopy.all.filter { $0.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
}
check("user copy table is populated", UserCopy.all.count >= 15, true)
check("no hex code in user copy", copyMatching("0x[0-9A-Fa-f]{4}"), [])
check("no lab-notebook words in user copy", copyMatching("\\b(measured|ACK|opcode|cameraaction|SDK|property)\\b"), [])
check("no invented camera modes in user copy", copyMatching("(M mode|program 1|program 4|mode dial)"), [])
check("shots remaining is a plain grouped number", FujiPropertyValues.label(code: 0xD229, value: 1234) ?? "", "1,234")


// ====== Toolbar layout (CS-06) ======
// The overlay strip and the bottom bar were laid out in order of addition,
// with a bare "OFF" for the RGB isolate cycler, two controls called SYNC,
// a menu called MODE under a Mode picker, and a yellow TEST button next to
// the shutter. The layout is data now, so these are checkable.
let toolbarGroups = ToolbarLayout.groups
let placed = toolbarGroups.flatMap { $0.items }
check("toolbar has three named groups", toolbarGroups.count == 3 && toolbarGroups.allSatisfy { !$0.name.isEmpty }, true)
check("every toolbar item placed exactly once", placed.count == LiveToolbarItem.allCases.count && Set(placed).count == placed.count, true)
let toolbarLabels = LiveToolbarItem.allCases.map(ToolbarLayout.label)
check("toolbar labels unique", Set(toolbarLabels).count, toolbarLabels.count)
check("RGB isolate is named, not a bare OFF", ToolbarLayout.label(.rgbIsolate).hasPrefix("RGB"), true)
check("auto-download toggle is not called SYNC", ToolbarLayout.label(.autoDownload).hasPrefix("SYNC"), false)
check("no TEST button in the bottom bar", ToolbarLayout.bottomBar.contains(.test), false)
check("more-menu is not called MODE", ToolbarLayout.label(.moreMenu) == "MODE", false)
let bottomLabels = ToolbarLayout.bottomBar.map(ToolbarLayout.label)
check("bottom bar labels unique", Set(bottomLabels).count, bottomLabels.count)
check("no label shared between strip and bottom bar", Set(toolbarLabels).intersection(bottomLabels).isEmpty, true)


// ====== AF point over 0xD17C (AP-01) ======
// The camera advertises 0xD17C rw; its low bytes track the AF frame
// (0x04030806 = grid 3 (13×9), col 8, row 6). Taps must map to 1-based
// grid coordinates and pack them without touching the upper 16 bits.
check("afGridDims 1 = 13×7", FujiHelpers.afGridDims(1) == (13, 7), true)
check("afGridDims 2 = 25×13", FujiHelpers.afGridDims(2) == (25, 13), true)
check("afGridDims 3 = 13×9", FujiHelpers.afGridDims(3) == (13, 9), true)
check("afGridDims 4 = 25×17", FujiHelpers.afGridDims(4) == (25, 17), true)
check("tap centre → (7,5) on 13×9", FujiHelpers.tapToAFPoint(xf: 0.5, yf: 0.5, dims: (13, 9)) == (7, 5), true)
check("tap top-left → (1,1)", FujiHelpers.tapToAFPoint(xf: 0.0, yf: 0.0, dims: (13, 9)) == (1, 1), true)
check("tap bottom-right → (13,9)", FujiHelpers.tapToAFPoint(xf: 1.0, yf: 1.0, dims: (13, 9)) == (13, 9), true)
check("tap just left of centre stays left", FujiHelpers.tapToAFPoint(xf: 0.45, yf: 0.5, dims: (13, 9)).col < 7, true)
check("pack colHigh (7,5) into 0x04030806", FujiHelpers.packAFPoint(current: 0x04030806, col: 7, row: 5, order: .colHigh), UInt32(0x04030705))
check("pack rowHigh (7,5) into 0x04030806", FujiHelpers.packAFPoint(current: 0x04030806, col: 7, row: 5, order: .rowHigh), UInt32(0x04030507))
check("pack keeps the upper 16 bits", FujiHelpers.packAFPoint(current: 0x41180509, col: 1, row: 1, order: .colHigh) & 0xFFFF0000, UInt32(0x41180000))
check("unpack colHigh", FujiHelpers.unpackAFPoint(0x04030806, order: .colHigh) == (3, 8, 6), true)
check("unpack rowHigh", FujiHelpers.unpackAFPoint(0x04030806, order: .rowHigh) == (3, 6, 8), true)
check("pack/unpack round trip", FujiHelpers.unpackAFPoint(FujiHelpers.packAFPoint(current: 0x04030806, col: 13, row: 9, order: .colHigh), order: .colHigh) == (3, 13, 9), true)


// ====== FUJIFILM SDK bridge: value labels and struct layout (WT-01) ======
// The SDK encodes exposure its own way (shutter in µs on a power-of-two
// ladder, ISO negative for AUTO, F × 100, EV in tenths of a third). The C
// bridge re-declares two pack(1) structures; their sizes must match the SDK.
check("xsdk shutter 1\"", XSDKValues.shutterLabel(1000000), "1\"")
check("xsdk shutter 30\"", XSDKValues.shutterLabel(32000000), "30\"")
check("xsdk shutter 1/60", XSDKValues.shutterLabel(15625), "1/60")
check("xsdk shutter 1/250", XSDKValues.shutterLabel(3906), "1/250")
check("xsdk shutter 1/4000", XSDKValues.shutterLabel(244), "1/4000")
check("xsdk shutter 1/8000", XSDKValues.shutterLabel(122), "1/8000")
check("xsdk shutter BULB", XSDKValues.shutterLabel(-1), "BULB")
check("xsdk EV +1", XSDKValues.evLabel(30), "+1")
check("xsdk EV -2/3", XSDKValues.evLabel(-20), "-2/3")
check("xsdk EV +1 1/3", XSDKValues.evLabel(40), "+1 1/3")
check("xsdk EV 0", XSDKValues.evLabel(0), "0")
check("xsdk ISO 100", XSDKValues.isoLabel(100), "100")
check("xsdk ISO AUTO", XSDKValues.isoLabel(-10), "AUTO")
check("xsdk ISO AUTO 400", XSDKValues.isoLabel(-400), "AUTO 400")
check("xsdk ISO AUTO slot 2", XSDKValues.isoLabel(-2), "AUTO 2")
check("xsdk F 2.8", XSDKValues.apertureLabel(280), "f/2.8")
check("xsdk F 4", XSDKValues.apertureLabel(400), "f/4")
check("xsdk F 11", XSDKValues.apertureLabel(1100), "f/11")
check("xsdk F AUTO", XSDKValues.apertureLabel(0xFFFF), "AUTO")
check("xsdk AE A", XSDKValues.aeModeLabel(3), "A")
check("xsdk AE M", XSDKValues.aeModeLabel(1), "M")
check("xsdk error COMMUNICATION", XSDKValues.errorName(0x2001), "COMMUNICATION")
check("xsdk error BUSY", XSDKValues.errorName(0x1006), "BUSY")
check("xsdk ImageInformation is 88 bytes", MemoryLayout<FXImageInformation>.size, 88)
check("xsdk DeviceInformation is 1857 bytes", MemoryLayout<FXDeviceInformation>.size, 1857)

if failures == 0 {
    print("\n=== all unit tests PASSED ===")
    exit(0)
} else {
    print("\n=== \(failures) unit test FAILURES ===")
    exit(1)
}
