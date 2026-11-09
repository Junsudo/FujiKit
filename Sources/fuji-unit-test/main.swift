// Checks that need no camera. Every check prints PASS / FAIL.

import Foundation
import FujiPTP
import FujiXSDK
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
check("auto power off disabled", XSDKValues.autoPowerOffLabel(3), "Off")
check("focus limiter range", XSDKValues.focusLimiterLabel(3), "Range 2")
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


// ====== Discovery messages on the Mac's own network ======
let beaconText = String(decoding: FujiDiscoveryMessage.beacon(host: "192.168.77.1"), as: UTF8.self)
check("beacon matches what the SDK sends", beaconText, "DISCOVERY * HTTP/1.1\r\nHOST: 192.168.77.1\r\nMX: 5\r\nSERVICE: PCSS/1.0\r\n\u{0}")


// ====== Earlier shots in the save folder ======
let shotNames = ["GFX_20261105_120000.RAF", "GFX_20261105_120000.JPG", "GFX_20261105_120000-1.JPG",
                 "GFX_20261104_090000.JPG", "notes.txt", ".DS_Store", "IMG_1.JPG"]
let shotGroups = FujiShotFiles.group(shotNames)
check("shots newest first, one group per release", shotGroups.map { $0.first ?? "" },
      ["GFX_20261105_120000-1.JPG", "GFX_20261105_120000.JPG", "GFX_20261104_090000.JPG"])
check("JPEG is first in a RAW + JPEG pair", shotGroups[1], ["GFX_20261105_120000.JPG", "GFX_20261105_120000.RAF"])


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

if failures == 0 {
    print("\n=== all unit tests PASSED ===")
    exit(0)
} else {
    print("\n=== \(failures) unit test FAILURES ===")
    exit(1)
}
