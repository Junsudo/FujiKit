// Checks that need no camera. Every check prints PASS / FAIL.

import Foundation
import FujiPTP
import FujiXSDK
import FujiMake
import AVFoundation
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

// ====== Tap on the picture to focus area ======
let sensor43 = 4.0 / 3, wide = 65.0 / 24
func cellText(_ c: (h: Int, v: Int)) -> String { "\(c.h),\(c.v)" }
check("the middle of the picture is the middle cell", cellText(FujiAFGrid.cell(x: 0.5, y: 0.5, aspect: sensor43)), "0,0")
check("shot FocusPixel 326,384 of 4000x3000", cellText(FujiAFGrid.cell(x: 326.0 / 4000, y: 384.0 / 3000, aspect: sensor43)), "-6,4")
check("shot FocusPixel 3672,2615 of 4000x3000", cellText(FujiAFGrid.cell(x: 3672.0 / 4000, y: 2615.0 / 3000, aspect: sensor43)), "6,-4")
check("shot FocusPixel 5012,2151 of 65:24", cellText(FujiAFGrid.cell(x: 5012.0 / 11648, y: 2151.0 / 4304, aspect: wide)), "-1,0")
check("a corner stops at the camera's limits", cellText(FujiAFGrid.cell(x: 0, y: 0, aspect: wide, h: -6...6, v: -2...2)), "-6,2")
check("cell back to a point", abs(FujiAFGrid.point(h: 6, v: -4, aspect: sensor43).x - 3672.0 / 4000) < 0.002, true)
check("cell back to a point, vertical", abs(FujiAFGrid.point(h: 6, v: -4, aspect: sensor43).y - 2615.0 / 3000) < 0.002, true)
check("5:4 keeps the pixel pitch", abs(FujiAFGrid.point(h: 1, v: 0, aspect: 1.25).x - (0.5 + 812.0 / 10920)) < 0.001, true)


// ====== Labels and layouts for the wider control set ======
check("liveview zoom ladder is out of order in the SDK", XSDKValues.liveZoomLabel(4), "×4")
check("liveview zoom with a fraction", XSDKValues.liveZoomLabel(10), "×13.1")
check("liveview zoom code 0x11", XSDKValues.liveZoomLabel(0x11), "×12")
check("the most zoom on offer", [2, 11, 7].max(by: { XSDKValues.zoomFactor($0) < XSDKValues.zoomFactor($1) }), 11)
check("zoom 8.3 is known", XSDKValues.liveZoomLabel(13), "×8.3")
check("AF mode single point", XSDKValues.afModeLabel(0x8001), "Single point")
check("self timer in seconds", XSDKValues.captureDelayLabel(10000), "10 s")
check("self timer off", XSDKValues.captureDelayLabel(0), "Off")
check("image size L 4:3", XSDKValues.imageSizeLabel(14), "L 4:3")
check("card fine has no problem text", XSDKValues.mediaProblem(1) == nil, true)
check("card missing", XSDKValues.mediaProblem(3), "No card")
check("MF assist peaking", XSDKValues.mfAssistLabel(6), "Peaking red low")
check("MF assist meter with peaking", XSDKValues.mfAssistLabel(0x1005), "Meter + peak white high")
check("camera peaking red high", XSDKValues.peaking(7).map { "\($0.color) \($0.high)" }, "1 true")
check("camera peaking yellow low under the meter", XSDKValues.peaking(0x100A).map { "\($0.color) \($0.high)" }, "3 false")
check("split image is not peaking", XSDKValues.peaking(2) == nil, true)
check("auto power off disabled", XSDKValues.autoPowerOffLabel(3), "Off")
check("focus limiter 2 is the custom one", XSDKValues.focusLimiterLabel(2), "Custom")
check("busy reasons", XSDKValues.busyReason(0x2 | 0x100), "AE lock is on, liveview is running (0x102)")
check("apo custom 10 s", XSDKValues.customAutoPowerOffLabel(1), "10 s")
check("apo custom 2 min", XSDKValues.customAutoPowerOffLabel(111), "2 min")
check("apo custom max", XSDKValues.customAutoPowerOffLabel(254), "4 min 23 s")
check("apo custom never", XSDKValues.customAutoPowerOffLabel(255), "Never")
check("time diff -9:30", XSDKValues.timeDifferenceLabel(XSDKValues.minutesOffset(hour: -9, minute: 30)), "-9:30")
check("time diff back", XSDKValues.hourMinute(XSDKValues.minutesOffset(hour: -9, minute: 30)).minute, 30)
check("time diff +5:45", XSDKValues.timeDifferenceLabel(345), "+5:45")
check("date format", XSDKValues.dateFormatLabel(3), "MM/DD/YY")
check("dof scale", XSDKValues.dofScaleLabel(1), "Pixel basis")
for q in 0..<4 {
    let t = FujiTurn(q)
    let d = t.toDisplay(x: 0.2, y: 0.7), back = t.toSensor(x: d.x, y: d.y)
    check("turn \(q) there and back", abs(back.x - 0.2) < 1e-9 && abs(back.y - 0.7) < 1e-9, true)
}
check("turn 1: sensor top left shows top right", FujiTurn(1).toDisplay(x: 0, y: 0).x, 1.0)
check("turn 3: sensor top left shows bottom left", FujiTurn(3).toDisplay(x: 0, y: 0).y, 1.0)
check("turn sideways aspect", FujiTurn(1).sensorAspect(display: 0.75), 1 / 0.75)
check("turn -1 is 3", FujiTurn(-1).quarters, 3)
check("battery on USB power", XSDKValues.batteryPowerLabel(0xFF), "on USB power")
check("battery plain level", XSDKValues.batteryPowerLabel(0x0B), nil)
check("room: enough", FujiSequenceRoom.check(frames: 10, bytesPerFrame: 200_000_000, macFree: 50_000_000_000, cardShots: 132, toMac: true, toCard: true).isEmpty, true)
check("room: Mac short", FujiSequenceRoom.check(frames: 100, bytesPerFrame: 200_000_000, macFree: 12_000_000_000, cardShots: nil, toMac: true, toCard: false), [.mac(fits: 50)])
check("room: card short", FujiSequenceRoom.check(frames: 200, bytesPerFrame: nil, macFree: nil, cardShots: 132, toMac: false, toCard: true), [.card(fits: 132)])
check("room: no size, no Mac check", FujiSequenceRoom.check(frames: 900, bytesPerFrame: nil, macFree: 1, cardShots: nil, toMac: true, toCard: false).isEmpty, true)
check("card readout", FujiSequenceRoom.shots(in: "132 shots"), 132)
check("card readout in GB", FujiSequenceRoom.shots(in: "38.6 GB"), nil)
check("signed shift", XSDKValues.signedLabel(4), "+4")
check("drive mode single", XSDKValues.driveLabel(4), "Single")
check("metering multi", XSDKValues.meteringLabel(3), "Multi")
check("D range auto", XSDKValues.wideDRLabel(0x8000), "Auto")
check("pixel shift interval", XSDKValues.pixelShiftLabel(50), "5 s")
check("focus cap is eight longs", MemoryLayout<FXFocusPosCap>.size, 64)
check("face frame is fourteen longs", MemoryLayout<FXFaceFrame>.size, 112)


// ====== Which shot a file belongs to ======
var assembler = FujiShotAssembler()
let t0 = Date(timeIntervalSince1970: 1000)
check("first file starts a shot", assembler.add(kind: "JPG", release: 1, at: t0), true)
check("its RAW joins it", assembler.add(kind: "RAF", release: 1, at: t0), false)
check("a burst's next JPEG is the next shot", assembler.add(kind: "JPG", release: 1, at: t0.addingTimeInterval(0.2)), true)
check("and its RAW joins that one", assembler.add(kind: "RAF", release: 1, at: t0.addingTimeInterval(0.3)), false)
check("a new release is a new shot", assembler.add(kind: "RAF", release: 2, at: t0.addingTimeInterval(0.4)), true)
check("a long gap is a new shot", assembler.add(kind: "JPG", release: 2, at: t0.addingTimeInterval(9)), true)
check("HEIF keeps its place in a pair", FujiShotFiles.group(["GFX_1.RAF", "GFX_1.HEIC"]), [["GFX_1.HEIC", "GFX_1.RAF"]])
check("a typed session name cannot leave the folder", FujiShotFiles.sessionFolderName("../a/b: c."), "a b  c")


// ====== File names ======
let noon = Date(timeIntervalSince1970: 1_793_966_400)
check("a session name and number", FujiShotFiles.stem("{name}_{n}", name: "Kim", number: 7, date: noon), "Kim_0007")
check("dark frames are marked", FujiShotFiles.stem("{name}_{n}", name: "Kim", number: 8, date: noon, dark: true), "DARK_Kim_0008")
check("numbers carry on from the folder", FujiShotFiles.nextNumber(after: ["Kim_0003.RAF", "Kim_0012.JPG", "Kim_0012.RAF", "DARK_Kim_0013.RAF", "Lee_0099.RAF", "Kim_0004-1.JPG"],
                                                                  template: "{name}_{n}", name: "Kim"), 14)
check("an empty folder starts at one", FujiShotFiles.nextNumber(after: [], template: "{name}_{n}", name: "Kim"), 1)
check("names with signs in them still count", FujiShotFiles.nextNumber(after: ["A+B (1)_0002.RAF"], template: "{name}_{n}", name: "A+B (1)"), 3)
check("a counter-free template needs no number", FujiShotFiles.nextNumber(after: ["GFX_20261109_120000.RAF"], template: "GFX_{date}_{time}", name: "x"), 1)


// ====== Ratings beside the file ======
let fresh = FujiShotSidecar.updated(nil, rating: 4)
check("new sidecar holds the rating", FujiShotSidecar.rating(in: fresh), 4)
check("rating can change", FujiShotSidecar.rating(in: FujiShotSidecar.updated(fresh, rating: -1)), -1)
let foreign = #"<rdf:Description rdf:about="" crs:Exposure2012="0.5"/>"#
let merged = FujiShotSidecar.updated(foreign, rating: 2)
check("another app's sidecar gets the rating", FujiShotSidecar.rating(in: merged), 2)
check("and keeps what it had", merged.contains(#"crs:Exposure2012="0.5""#), true)
check("and gains the namespace", merged.contains("xmlns:xmp="), true)
check("no rating reads as none", FujiShotSidecar.rating(in: foreign) == nil, true)


// ====== Sequences ======
let bracket = FujiSequencePlan(kind: .exposure, frames: 5, evThirds: 3)
check("bracket starts metered and goes out", bracket.shots.map(\.evOffset), [0, -3, 3, -6, 6])
let stack = FujiSequencePlan(kind: .focus, frames: 3, focusStep: -8)
check("focus stack moves between frames, not before the first", stack.shots.map(\.focusMove), [0, -8, -8])
check("interval dues", FujiSequencePlan(kind: .interval, frames: 3, seconds: 5).shots.map(\.due), [0, 5, 10])
check("EV offset", FujiSequencePlan.evValue(base: 0, thirds: -3, options: [-30, 0, 30]), -30)
check("EV off the ladder", FujiSequencePlan.evValue(base: 30, thirds: 3, options: [-30, 0, 30]) == nil, true)
let ladder = [125, 250, 500, 1000, 2000, 4000]
check("a stop brighter is twice as long", FujiSequencePlan.shutterValue(base: 1000, thirds: 3, options: ladder), 2000)
check("a stop darker is half", FujiSequencePlan.shutterValue(base: 1000, thirds: -3, options: ladder), 500)
check("past the ladder is refused", FujiSequencePlan.shutterValue(base: 4000, thirds: 3, options: ladder) == nil, true)
check("bulb has no bracket", FujiSequencePlan.shutterValue(base: -1, thirds: 3, options: ladder) == nil, true)

final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [String] = []
    private var _time = 0.0
    var items: [String] { lock.lock(); defer { lock.unlock() }; return _items }
    var time: Double { lock.lock(); defer { lock.unlock() }; return _time }
    func add(_ s: String) { lock.lock(); _items.append(s); lock.unlock() }
    func pass(_ s: Double) { lock.lock(); _time += s; lock.unlock() }
}
struct Refused: LocalizedError { var errorDescription: String? { "refused" } }

func runSequence(_ plan: FujiSequencePlan, transfer: Double = 0, arrivedOK: @escaping @Sendable (Int) -> Bool = { _ in true },
                 prepareFails: Int? = nil, vetoAt: Int? = nil) -> (FujiSequenceRunner.Outcome, Log) {
    let log = Log()
    let box = ResultBox()
    let shots = Log()
    let group = DispatchGroup()
    group.enter()
    Task.detached {
        let runner = FujiSequenceRunner(
            prepare: { frame in
                if frame.index == prepareFails { throw Refused() }
                log.add("prepare \(frame.index)")
            },
            shoot: { log.add("shoot@\(Int(log.time))"); shots.add("x") },
            arrived: { log.pass(transfer); return arrivedOK(shots.items.count) },
            veto: { shots.items.count == vetoAt ? "card full" : nil },
            progress: { log.add("done \($0)") },
            finish: { log.add("finish") },
            now: { log.time },
            sleep: { log.pass($0) })
        box.value = await runner.run(plan)
        group.leave()
    }
    group.wait()
    return (box.value!, log)
}
final class ResultBox: @unchecked Sendable { var value: FujiSequenceRunner.Outcome? }

let (oneOutcome, oneLog) = runSequence(FujiSequencePlan(kind: .interval, frames: 3, seconds: 10))
check("interval finishes", oneOutcome == .finished(3), true)
check("interval fires on time", oneLog.items.filter { $0.hasPrefix("shoot") }, ["shoot@0", "shoot@10", "shoot@20"])
let (_, slowLog) = runSequence(FujiSequencePlan(kind: .interval, frames: 3, seconds: 10), transfer: 15)
check("a slow transfer delays, no burst", slowLog.items.filter { $0.hasPrefix("shoot") }, ["shoot@0", "shoot@15", "shoot@30"])
let (lostOutcome, lostLog) = runSequence(FujiSequencePlan(kind: .focus, frames: 4), arrivedOK: { $0 < 2 })
check("a lost frame ends the run", lostOutcome == .failed(1, "Frame 2 did not arrive"), true)
check("and still cleans up", lostLog.items.last, "finish")
let (badOutcome, badLog) = runSequence(FujiSequencePlan(kind: .exposure, frames: 3), prepareFails: 1)
check("a refused setting ends the run", badOutcome == .failed(1, "refused"), true)
check("before shooting the wrong exposure", badLog.items.filter { $0.hasPrefix("shoot") }.count, 1)
let (vetoOutcome, _) = runSequence(FujiSequencePlan(kind: .interval, frames: 5, seconds: 1), vetoAt: 2)
check("a full card ends the run", vetoOutcome == .failed(2, "card full"), true)


// ====== Long exposures for the night sky ======
let night = FujiSequencePlan(kind: .interval, frames: 3, seconds: 10, bulbSeconds: 120, darkFrames: 2)
check("bulb frames are spaced by their exposure", night.shots.map(\.due), [0, 123, 246])
check("darks repeat the exposure", night.darks.map { "\($0.frames) x \($0.bulbSeconds)" }, "2 x 120")
check("no darks by default", FujiSequencePlan().darks == nil, true)
let oldPlan = #"{"kind":"interval","frames":5,"seconds":4,"evThirds":3,"focusStep":4}"#.data(using: .utf8)!
check("a plan saved before bulb still loads", (try? JSONDecoder().decode(FujiSequencePlan.self, from: oldPlan))?.bulbSeconds, 0)


// ====== Presets ======
let preset = FujiPreset(name: "Studio", values: ["ae": 1, "iso": 100, "film": 20, "gone": 3])
let writes = preset.changes(from: ["ae": 1, "iso": 400, "film": 2], order: ["film", "ae", "iso"]).map(\.id)
check("a preset writes only what differs, in table order", writes, ["film", "iso"])


// ====== Star focus ======
func starField(sigma: Double, width: Int = 96, height: Int = 96) -> [Float] {
    var g = [Float](repeating: 0.05, count: width * height)
    for (cx, cy, amp) in [(30.0, 40.0, 0.9), (70.0, 60.0, 0.6), (50.0, 20.0, 0.4)] {
        for y in 0..<height { for x in 0..<width {
            let r2 = (Double(x) - cx) * (Double(x) - cx) + (Double(y) - cy) * (Double(y) - cy)
            g[y * width + x] += Float(amp * exp(-r2 / (2 * sigma * sigma)))
        } }
    }
    for i in g.indices { g[i] += Float((i * 7919) % 97) / 97 * 0.01 }    // a little fixed noise
    return g
}
let sharp = FujiStarFocus.measure(gray: starField(sigma: 1.2), width: 96, height: 96)
let soft = FujiStarFocus.measure(gray: starField(sigma: 3.0), width: 96, height: 96)
check("stars are found", sharp?.stars ?? 0 >= 2, true)
check("a sharper star measures smaller", (sharp?.hfd ?? 99) < (soft?.hfd ?? 0), true)
check("half-flux diameter of a sigma 3 gaussian is about 7", abs((soft?.hfd ?? 0) - 7.06) < 1.0, true)
check("an empty sky has no reading", FujiStarFocus.measure(gray: [Float](repeating: 0.05, count: 96 * 96), width: 96, height: 96) == nil, true)
let vcurve = [(500, 9.0), (520, 6.0), (540, 4.1), (560, 4.0), (580, 6.2), (600, 9.1)].map { (position: $0.0, hfd: $0.1) }
check("best focus between the two lowest", FujiStarFocus.best(vcurve).map { (540...560).contains($0) }, true)
check("best focus at an end stays there", FujiStarFocus.best([(position: 1, hfd: 3.0), (position: 2, hfd: 5.0)]), 1)
let seenPairs = [(position: 679, scale: 0.31), (position: 833, scale: 0.13), (position: 1073, scale: 0.069)]
check("scale to position follows what was seen", FujiStarFocus.position(forScale: 0.31, seen: seenPairs, infinity: 485, nearest: 1452), 679)
check("scale 1 is infinity", FujiStarFocus.position(forScale: 1, seen: seenPairs, infinity: 485, nearest: 1452), 485)
check("between two seen points", FujiStarFocus.position(forScale: 0.22, seen: seenPairs, infinity: 485, nearest: 1452), 756)


// ====== Movie settings from the SDK headers ======
check("the movie table is generated", FujiMovieTable.rows.count, 72)
let resolution = FujiMovieTable.rows.first { $0.name == "MovieResolution" }
check("movie resolution codes", resolution.map { "\(String($0.cap, radix: 16)) \(String($0.set, radix: 16)) \(String($0.get, radix: 16))" }, "3501 3502 3503")
check("8K is named", resolution?.labels[2], "8K 16:9")
check("frame rate is named", FujiMovieTable.rows.first { $0.name == "MovieFrameRate" }?.labels[6], "23.98P")


// ====== What to read from the camera, and when ======
func ticks(_ seconds: Int, _ state: FujiPollSchedule.State) -> [FujiPollSchedule.Due] {
    var plan = FujiPollSchedule()
    return (0..<seconds).map { plan.due(at: Double($0), state) }
}
let quiet = ticks(60, FujiPollSchedule.State())
check("the first tick reads everything needed for the screen", quiet[0].isSuperset(of: [.dials, .values, .options, .mode, .status]), true)
check("with PC priority the dials are read every 5 s", quiet.filter { $0.contains(.dials) }.count, 12)
check("and the rest every 20 s", quiet.filter { $0.contains(.values) }.count, 3)
check("faces are not read when face detection is off", quiet.contains { $0.contains(.faces) }, false)
check("recording is not read in still mode", quiet.contains { $0.contains(.recording) }, false)
check("calls in a quiet minute", quiet.map { $0.rawValue.nonzeroBitCount }.reduce(0, +) < 60, true)
var unlocked = FujiPollSchedule.State(); unlocked.bodyLocked = false
check("with the body in charge the dials are read every 2 s", ticks(10, unlocked).filter { $0.contains(.dials) }.count, 5)
var faceState = FujiPollSchedule.State(); faceState.facesWanted = true
check("faces each second when wanted", ticks(10, faceState).filter { $0.contains(.faces) }.count, 10)
var mf = FujiPollSchedule.State(); mf.manualFocus = true
check("manual focus reads the lens each second", ticks(10, mf).filter { $0.contains(.focus) }.count, 10)
var plan2 = FujiPollSchedule()
_ = plan2.due(at: 0, FujiPollSchedule.State())
var wrote = FujiPollSchedule.State(); wrote.written = true
check("a write brings options and mode forward", plan2.due(at: 1, wrote).isSuperset(of: [.options, .mode]), true)
var shot = FujiPollSchedule.State(); shot.shot = true
check("a shot refreshes battery and card", plan2.due(at: 2, shot).contains(.status), true)


// ====== Made on the Mac: focus stacks and timelapse movies ======
/// A test card: stripes on one half, so sharpness lives on that side only.
func card(sharpLeft: Bool, width: Int = 120, height: Int = 80) -> CGImage {
    var px = [UInt8](repeating: 128, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let p = (y * width + x) * 4
            let sharp = sharpLeft ? x < width / 2 : x >= width / 2
            let v: UInt8 = sharp ? ((x / 2 + y / 2) % 2 == 0 ? 20 : 235) : 128
            px[p] = v; px[p + 1] = v; px[p + 2] = v; px[p + 3] = 255
        }
    }
    let provider = CGDataProvider(data: Data(px) as CFData)!
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                   space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
}
let makeDir = FileManager.default.temporaryDirectory.appendingPathComponent("fujimake-\(ProcessInfo.processInfo.processIdentifier)")
try? FileManager.default.createDirectory(at: makeDir, withIntermediateDirectories: true)
let leftFile = makeDir.appendingPathComponent("a.png"), rightFile = makeDir.appendingPathComponent("b.png")
try? FujiMake.write(card(sharpLeft: true), to: leftFile, type: .png)
try? FujiMake.write(card(sharpLeft: false), to: rightFile, type: .png)
if let stacked = try? FujiMake.focusStack([leftFile, rightFile]) {
    let ctx = CGContext(data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 480,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(stacked, in: CGRect(x: 0, y: 0, width: 120, height: 80))
    let px = ctx.data!.bindMemory(to: UInt8.self, capacity: 120 * 80 * 4)
    // Count pixels away from flat grey on each side: both sides should carry stripes.
    func striped(_ xs: Range<Int>) -> Int {
        var n = 0
        for y in 10..<70 { for x in xs where abs(Int(px[(y * 120 + x) * 4]) - 128) > 60 { n += 1 } }
        return n
    }
    check("the stack keeps the sharp left of one frame", striped(10..<50) > 2000, true)
    check("and the sharp right of the other", striped(70..<110) > 2000, true)
} else {
    check("focus stack ran", false, true)
}
let movie = makeDir.appendingPathComponent("t.mov")
let frames = (0..<6).map { $0 % 2 == 0 ? leftFile : rightFile }
do {
    try FujiMake.timelapse(frames, to: movie, fps: 24, width: 120, hevc: false)
    let asset = AVURLAsset(url: movie)
    check("the timelapse has six frames at 24 fps", abs(CMTimeGetSeconds(asset.duration) - 0.25) < 0.05, true)
} catch {
    check("timelapse written: \(error.localizedDescription)", false, true)
}
try? FileManager.default.removeItem(at: makeDir)


// ====== Exposure fusion, focus meter, session metadata ======
func flat(_ v: UInt8) -> URL {
    let w = 60, h = 40
    var px = [UInt8](repeating: v, count: w * h * 4)
    for i in 0..<(w * h) { px[i * 4 + 3] = 255 }
    let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                      provider: CGDataProvider(data: Data(px) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("fuse-\(v)-\(ProcessInfo.processInfo.processIdentifier).png")
    try? FujiMake.write(img, to: url, type: .png)
    return url
}
let dark = flat(10), mid = flat(128), bright = flat(250)
if let fused = try? FujiMake.fuseExposures([dark, mid, bright]) {
    let ctx = CGContext(data: nil, width: 60, height: 40, bitsPerComponent: 8, bytesPerRow: 240,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(fused, in: CGRect(x: 0, y: 0, width: 60, height: 40))
    let v = Int(ctx.data!.bindMemory(to: UInt8.self, capacity: 9600)[2420])
    check("fusion leans on the well exposed frame", (100...156).contains(v), true)
} else { check("fusion ran", false, true) }
[dark, mid, bright].forEach { try? FileManager.default.removeItem(at: $0) }
let plainPatch = [Float](repeating: 0.5, count: 400)
var edgy = plainPatch; for i in stride(from: 0, to: 400, by: 3) { edgy[i] = 1 }
check("a detailed patch scores higher", FujiStarFocus.contrast(gray: edgy, width: 20, height: 20) > FujiStarFocus.contrast(gray: plainPatch, width: 20, height: 20), true)
let tagged = FujiShotSidecar.fresh(rating: 0, keywords: ["studio", "R&D", " "], caption: "Spring <lookbook>", copyright: "Kim")
check("keywords land in a bag", tagged.contains("<rdf:li>studio</rdf:li><rdf:li>R&amp;D</rdf:li>"), true)
check("the caption is escaped", tagged.contains("Spring &lt;lookbook&gt;"), true)
check("the rating is still readable", FujiShotSidecar.rating(in: tagged), 0)


// ====== Film simulation recipes ======
let recipeText = """
My Summer Chrome
Film Simulation: Classic Negative
Grain Effect: Strong, Small
Color Chrome Effect: Strong
Color Chrome FX Blue: Weak
White Balance: 5200K, +2 Red & -4 Blue
Dynamic Range: DR400
Highlight: -1.5
Shadow: +1
Color: +3
Sharpness: −2
High ISO NR: -4
Clarity: -3
ISO: Auto, up to ISO 6400
Exposure Compensation: +1/3 to +2/3 (typically)
Lens Hood: yes
"""
let recipe = FujiRecipe.parse(recipeText)
check("recipe name is its first line", recipe.name, "My Summer Chrome")
check("film by its long name", recipe.values["film"], 17)
check("grain strong small", recipe.values["grain"], 3)
check("kelvin and shift", [recipe.values["wb"], recipe.values["kelvin"], recipe.values["wbred"], recipe.values["wbblue"]], [0x8007, 5200, 2, -4])
check("tones in tenths", [recipe.values["highlight"], recipe.values["shadow"]], [-15, 10])
check("a typographic minus counts", recipe.values["sharpness"], -20)
check("noise reduction -4", recipe.values["nr"], 0x8000)
check("exposure in thirds", recipe.values["ev"], 10)
check("auto ISO and unknown lines are reported", recipe.unread, ["ISO: Auto, up to ISO 6400", "Lens Hood: yes"])
check("acros with a filter", FujiRecipe.parse("Film Simulation: Acros+R").values["film"], 14)
check("thirds with a whole stop", FujiRecipe.thirds("-1 2/3"), -5)
let roundTrip = FujiRecipe.parse(FujiRecipe.text(name: "Back", values: recipe.values))
check("a recipe written out reads back the same", roundTrip.values == recipe.values, true)


// ====== Discovery messages on the Mac's own network ======
let beaconText = String(decoding: FujiDiscoveryMessage.beacon(host: "192.168.77.1"), as: UTF8.self)
check("beacon matches what the SDK sends", beaconText, "DISCOVERY * HTTP/1.1\r\nHOST: 192.168.77.1\r\nMX: 5\r\nSERVICE: PCSS/1.0\r\n\u{0}")


// ====== Earlier shots in the save folder ======
let shotNames = ["GFX_20261105_120000.RAF", "GFX_20261105_120000.JPG", "GFX_20261105_120000-1.JPG",
                 "GFX_20261104_090000.JPG", "notes.txt", ".DS_Store", "IMG_1.JPG"]
let shotGroups = FujiShotFiles.group(shotNames)
// Names follow the user's template now, so any picture counts; the app orders
// the groups by when the files were written.
check("one group per release, other files ignored", Set(shotGroups.map { $0.first ?? "" }),
      ["GFX_20261105_120000-1.JPG", "GFX_20261105_120000.JPG", "GFX_20261104_090000.JPG", "IMG_1.JPG"])
check("JPEG is first in a RAW + JPEG pair", shotGroups.first { $0.contains("GFX_20261105_120000.RAF") },
      ["GFX_20261105_120000.JPG", "GFX_20261105_120000.RAF"])


// ====== System DHCP lease file ======
let leases = """
{
	name=old
	ip_address=192.168.64.2
	hw_address=1,ee:fa:30:c3:0:d1
	lease=0x7fffffff
}
{
	name=GFX100RF
	ip_address=192.168.77.11
	hw_address=1,10:e1:8e:a0:81:a
	lease=0x6abd7be7
}
{
	name=GFX100RF
	ip_address=192.168.77.12
	hw_address=1,10:e1:8e:a0:81:b
	lease=0x6abd7be8
}
"""
check("newest lease in our subnet", FujiLeases.newest(in: leases, prefix: "192.168.77."), "192.168.77.12")
check("no lease in another subnet", FujiLeases.newest(in: leases, prefix: "10.0.0.") == nil, true)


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

// MARK: Astro plan
do {
    let lim = FujiAstroPlan.limit(aperture: 4, sharpness: .pinpoint)
    check("NPF at f/4, pinpoint: (35*4+30*3.76)/35 = 7 s", lim, 7)
    check("NPF relaxed is three times", FujiAstroPlan.limit(aperture: 4, sharpness: .relaxed), 21)
    var p = FujiAstroPlan(subSeconds: 7, totalMinutes: 30, darks: 10)
    check("frames for 30 min of 7 s", p.frames, 258)
    check("noise divisor sqrt(258)", (p.noiseDivisor * 10).rounded() / 10, 16.1)
    check("wall time with overhead", p.wallSeconds, (258 + 10) * 10)
    check("not trailed at the limit", p.trailsInFrame(aperture: 4), false)
    p.subSeconds = 20
    check("trailed past the limit", p.trailsInFrame(aperture: 4), true)
    p.tracked = true
    check("a tracker lifts the limit", p.trailsInFrame(aperture: 4), false)
    check("no drift on a tracker", p.driftPixels, 0)
    let q = FujiAstroPlan(subSeconds: 30, totalMinutes: 60, darks: 0)
    check("120 frames of 30 s plus overhead arc 16.5 degrees", (q.trailDegrees * 10).rounded() / 10, 16.5)
    check("duration label", FujiAstroPlan.duration(3900), "1 h 05 min")
    check("suggested deep sky sub at f/4", FujiAstroPlan.suggested(.deepSky, aperture: 4).subSeconds, 7)
}

// MARK: Astro stack on a made-up sky
do {
    let size = FujiAstro.Size(width: 400, height: 300)
    var rng = SystemRandomNumberGenerator()
    let sky = (0..<60).map { _ in (x: Double.random(in: 20...380, using: &rng), y: Double.random(in: 20...280, using: &rng),
                                   f: Double.random(in: 0.2...1, using: &rng)) }
    let moves = (0..<6).map { i in FujiAstro.Transform(angle: Double(i) * 0.002, dx: Double(i) * 1.7, dy: Double(i) * -1.1) }
    func render(_ t: FujiAstro.Transform, into b: UnsafeMutableBufferPointer<Float>) {
        for i in 0..<(size.width * size.height) {
            b[i * 4] = 0.02 + Float.random(in: 0...0.01); b[i * 4 + 1] = b[i * 4]; b[i * 4 + 2] = b[i * 4]; b[i * 4 + 3] = 1
        }
        for s in sky {
            let p = t.apply(s.x, s.y)
            for y in max(0, Int(p.y) - 4)...min(size.height - 1, Int(p.y) + 4) {
                for x in max(0, Int(p.x) - 4)...min(size.width - 1, Int(p.x) + 4) {
                    let d = (Double(x) - p.x) * (Double(x) - p.x) + (Double(y) - p.y) * (Double(y) - p.y)
                    let v = Float(s.f * exp(-d / 2.5))
                    for c in 0..<3 { b[(y * size.width + x) * 4 + c] += v }
                }
            }
        }
    }
    let tmp = FileManager.default.temporaryDirectory
    let scratch = try FujiAstro.Scratch(in: tmp)
    let folder = scratch.folder
    let (sum, result) = try FujiAstro.accumulate(count: moves.count, size: size, scratch: scratch, dark: nil,
                                                 names: { "f\($0)" }, load: { render(moves[$0], into: $1) }, progress: { _ in })
    check("stack used every frame", result.used, moves.count)
    // A bright star stays a point: its peak after the mean is near a single frame's.
    let bright = sky.max { $0.f < $1.f }!
    let i = (Int(bright.y.rounded()) * size.width + Int(bright.x.rounded())) * 4
    check("aligned star keeps its peak", sum[i] > Float(bright.f) * 0.6, true)
    let found = FujiAstro.stars(sum, size: size)
    check("stars found in the stack", found.count >= 40, true)
    _ = folder
}


if failures == 0 {
// D212 as a change list: u16 count, then (u16 code, u32 value), little-endian.
do {
    let bytes: [UInt8] = [2, 0, 0x0D, 0x50, 0x10, 0, 0, 0, 0x12, 0xD2, 1, 2, 0, 0] + [UInt8](repeating: 0, count: 10)
    let list = XSDKCamera.changeList(bytes)
    check("change list reads two entries", list?.count == 2, true)
    check("change list first code 0x500D = 16", list?.first.map { $0.code == 0x500D && $0.value == 16 } == true, true)
    check("change list second value 0x201", list?.last?.value == 0x201, true)
    check("change list refuses a count past the buffer", XSDKCamera.changeList([200, 0, 1, 2]) == nil, true)
}

// Focus metres from the indicator scale (MOD 0.2 m, linear in 1/distance).
check("focus metres at MOD", FujiFocusDistance.label(0), "0.20 m")
check("focus metres at half the scale", FujiFocusDistance.label(0.5), "0.40 m")
check("focus metres at 0.9", FujiFocusDistance.label(0.9), "2.0 m")
check("focus metres at 0.99", FujiFocusDistance.label(0.99), "20 m")
check("focus metres at infinity", FujiFocusDistance.label(1), "∞")

    print("\n=== all unit tests PASSED ===")
    exit(0)
} else {
    print("\n=== \(failures) unit test FAILURES ===")
    exit(1)
}
