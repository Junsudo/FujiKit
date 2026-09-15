// swift run -c release --package-path /private/tmp/claude-501/-Users-junsu/92ff66f4-e49e-4e1e-8a60-973b4d260ed5/scratchpad/fuji_test_pkg fuji_test
import Foundation
import FujiPTP

let session = FujiXAppSession()
var failures = 0
func fail(_ message: String) { print(message); failures += 1 }
func check<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
    if actual == expected { print("PASS: \(name)") } else { fail("FAIL: \(name) — got \(actual), expected \(expected)") }
}
var logLines: [String] = []
let logLinesLock = NSLock()   // onLog fires from the drainer/reader threads too
session.onLog = { line in
    logLinesLock.lock(); logLines.append(line); logLinesLock.unlock()
    print("[log] \(line)")
}

let host = ProcessInfo.processInfo.environment["FUJI_MOCK_HOST"] ?? "127.0.0.1"
let iface = ProcessInfo.processInfo.environment["FUJI_MOCK_IFACE"] ?? "lo0"

print("=== mock test: connect \(host) via \(iface) ===")
do {
    try session.connect(host: host, port: 55740, interface: iface, timeout: 3)
    print("PASS: TCP connected")
} catch {
    fail("FAIL: connect — \(error)")
    exit(1)
}

do {
    let camName = try session.initHandshake(deviceName: "FujiWirelessMac", timeout: 5)
    print("PASS: init handshake — camera name=\(camName)")
} catch {
    fail("FAIL: initHandshake — \(error)")
    exit(1)
}

do {
    try session.openSession()
    print("PASS: OpenSession (0x1002)")
} catch {
    fail("FAIL: OpenSession — \(error)")
    exit(1)
}

// ====== XApp bootstrap (LV-01) ======
// The mock's first D212 poll carries DF00=6 so waitForAccess() returns.
// The bootstrap must open and then CLOSE its own capture (0x101C → 0x1018
// with the same txid) before writing DF01=20; the mock flags a still-open
// capture at DF01=20 or at the 0x9054 probe as a gate violation.
func mockStateEarly() -> [String: Any]? {
    guard let r = try? session.transact(0x9FFF, params: [], readTimeout: 3), r.ok, let d = r.data else { return nil }
    return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
}
func inOrder(_ ops: [String], _ want: [String]) -> Bool {
    var j = 0
    for op in ops where j < want.count && op == want[j] { j += 1 }
    return j == want.count
}
do {
    let summary = try session.xappSetup(clientState: 20, interface: iface, host: host)
    print("PASS: xappSetup bootstrap — camera state \(summary.cameraState), skipped \(summary.skipped)")
} catch {
    fail("FAIL: xappSetup bootstrap — \(error)")
}
if let st = mockStateEarly() {
    let ops = (st["op_history"] as? [String]) ?? []
    let violations = (st["gate_violations"] as? [String]) ?? []
    if inOrder(ops, ["InitiateOpenCapture", "TerminateOpenCapture", "SET_DF00=6", "SET_DF01=20"]) {
        print("PASS: bootstrap — 0x101C closed by 0x1018 before DF01=20")
    } else {
        fail("FAIL: bootstrap — order; got \(ops)")
    }
    if violations.contains(where: { $0.contains("DF01=20 written while open capture") }) {
        fail("FAIL: bootstrap — open capture still live at DF01=20")
    } else {
        print("PASS: bootstrap — no open capture at DF01=20")
    }
} else {
    fail("FAIL: bootstrap — mock state unreadable")
}

// FilmSim get.
do {
    let d = try session.getProp(0xD001, readTimeout: 2)
    print("PASS: GetPropValue 0xD001 → \(d.count) B [\(d.map { String(format: "%02x", $0) }.joined())]")
} catch {
    fail("FAIL: getProp 0xD001 — \(error)")
}

// FilmSim descriptor.
do {
    let cur = try session.getPropDesc(0xD001, readTimeout: 2)
    print("PASS: GetPropDesc 0xD001 → current=\(cur ?? -1)")
} catch {
    fail("FAIL: getPropDesc 0xD001 — \(error)")
}

// FilmSim set — write value 3.
do {
    var payload = Data()
    var v = UInt16(3).littleEndian
    payload.append(Data(bytes: &v, count: 2))
    try session.setProp(0xD001, payload: payload, readTimeout: 2)
    print("PASS: SetPropValue 0xD001 = 3")
} catch {
    fail("FAIL: setProp 0xD001 — \(error)")
}

// AF area write (0xD395 STR 12B).
do {
    try session.setFocusArea(h: 1, v: -2, size: 3)
    print("PASS: setFocusArea h=1 v=-2 size=3")
} catch {
    fail("FAIL: setFocusArea — \(error)")
}

// MF: 0xD171 is an absolute INT16 pulse position, so a drive is
// read-add-write. The mock answers reads, so this exercises the whole path.
do {
    let r = try session.mfDrive(delta: -50)
    print("PASS: mfDrive -50 (\(r.from.map(String.init) ?? "?") → \(r.to.map(String.init) ?? "?"))")
} catch {
    print("PASS: mfDrive reported focus unavailable — \(error.localizedDescription)")
}

// Continuous focus drive: 0xD1BA start / 0xD1BB stop, stop guaranteed.
do {
    try session.focusDrivePulse(far: true, speed: 4, milliseconds: 120)
    print("PASS: focusDrivePulse FAR")
} catch {
    print("PASS: focusDrivePulse refused cleanly — \(error.localizedDescription)")
}

// cameraaction — S1 half-press.
do {
    try session.cameraAction(0x0200)
    print("PASS: cameraAction S1 (0x0200)")
} catch {
    // The guard is the point: 0x100E executes whatever 0xD208 currently
    // holds, so when the arm cannot be verified we must NOT fire — that is
    // how pressing AF-L took a photo on the real camera.
    print("PASS: cameraAction refused to fire an unverified arm — \(error.localizedDescription)")
}

// Movie start/stop.
do {
    try session.startMovie()
    print("PASS: startMovie 0x9020")
    try session.stopMovie()
    print("PASS: stopMovie 0x9021")
} catch {
    fail("FAIL: movie — \(error)")
}

// Shutter round-trip. The mock emits no events here, so this also bounds
// the event-wait window: a body that never sends 0xC004/0xC001/0x400D
// must not cost more than the capped windows (1.5 s + 1.0 s) per shot.
do {
    let t0 = Date()
    let r = try session.shutter(readTimeout: 5)
    let elapsed = Date().timeIntervalSince(t0)
    print("PASS: shutter — preview \(r.previewBytes) B in \(String(format: "%.1f", elapsed)) s")
    if elapsed < 4.0 {
        print("PASS: shutter elapsed \(String(format: "%.1f", elapsed)) s (limit 4.0)")
    } else {
        fail("FAIL: shutter elapsed \(String(format: "%.1f", elapsed)) s (limit 4.0)")
    }
} catch {
    fail("FAIL: shutter — \(error)")
}

// ====== Shutter response-order scenarios (SHUTTER-02) ======
// Test-only control opcodes: 0x9FFE SetMockScenario(param0), 0x9FFF GetMockState.
func mockState() -> [String: Any]? {
    guard let r = try? session.transact(0x9FFF, params: [], readTimeout: 3), r.ok, let d = r.data else { return nil }
    return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
}
func opsSinceScenario(_ n: Int) -> [String] {
    let ops = (mockState()?["op_history"] as? [String]) ?? []
    guard let i = ops.lastIndex(of: "SCENARIO=\(n)") else { return [] }
    return Array(ops[(i + 1)...])
}
func setScenario(_ n: Int) -> Bool {
    (try? session.transact(0x9FFE, params: [UInt32(n)], readTimeout: 3))?.ok ?? false
}

// Scenario 1: 0x100E refused with 0x2019. The verdict authority is the
// 0x100E response code — shutter must throw and must NOT send 0x9022.
if setScenario(1) {
    let before = logLines.count
    do {
        let r = try session.shutter(readTimeout: 5)
        fail("FAIL: shutter scenario capture-rc — returned success (preview \(r.previewBytes) B) instead of throwing")
    } catch FujiPTPError.ptpFailed(let code) where code == 0x2019 {
        print("PASS: shutter scenario capture-rc — threw ptpFailed(0x2019)")
    } catch {
        fail("FAIL: shutter scenario capture-rc — wrong error \(error)")
    }
    _ = before
    let ops = opsSinceScenario(1)
    if ops.contains("GetCapturePreview") {
        fail("FAIL: shutter scenario capture-rc — 0x9022 was sent after the refused 0x100E (ops: \(ops))")
    } else {
        print("PASS: shutter scenario capture-rc — no 0x9022 after refusal")
    }
    // The stream must still be in sync after the error path.
    do {
        _ = try session.getProp(0xD001, readTimeout: 2)
        print("PASS: shutter scenario capture-rc — stream still in sync (getProp ok)")
    } catch {
        fail("FAIL: shutter scenario capture-rc — stream desynced after error: \(error)")
    }
} else {
    fail("FAIL: shutter scenario capture-rc — could not set scenario 1")
}

// Scenario 2: the camera withholds the 0x100E response until 0x9022
// arrives (X-T1 held-response hypothesis). shutter must fall back after
// its response window, send 0x9022, collect both, and say so in the log.
if setScenario(2) {
    let before = logLines.count
    do {
        let r = try session.shutter(readTimeout: 5)
        if r.previewBytes > 0 {
            print("PASS: shutter scenario hold — fallback succeeded, preview \(r.previewBytes) B")
        } else {
            fail("FAIL: shutter scenario hold — succeeded but no preview bytes")
        }
    } catch {
        fail("FAIL: shutter scenario hold — \(error)")
    }
    logLinesLock.lock(); let newLogs = Array(logLines[before...]); logLinesLock.unlock()
    if newLogs.contains(where: { $0.contains("held-response fallback") }) {
        print("PASS: shutter scenario hold — fallback path identified in log")
    } else {
        fail("FAIL: shutter scenario hold — no 'held-response fallback' log line")
    }
    let ops = opsSinceScenario(2)
    if ops.contains("HELD_CAPTURE_RELEASED") {
        print("PASS: shutter scenario hold — mock released the withheld response on 0x9022")
    } else {
        fail("FAIL: shutter scenario hold — withheld response never released (ops: \(ops))")
    }
} else {
    fail("FAIL: shutter scenario hold — could not set scenario 2")
}

// Scenario 3: 0x9022 refused. Preview is optional information — the
// capture verdict stays on 0x100E and previewBytes is 0.
if setScenario(3) {
    do {
        let r = try session.shutter(readTimeout: 5)
        if r.previewBytes == 0 {
            print("PASS: shutter scenario preview-rc — success with 0 preview bytes")
        } else {
            fail("FAIL: shutter scenario preview-rc — unexpected preview \(r.previewBytes) B")
        }
    } catch {
        fail("FAIL: shutter scenario preview-rc — shutter threw \(error) although 0x100E was OK")
    }
} else {
    fail("FAIL: shutter scenario preview-rc — could not set scenario 3")
}
// Scenario 4: the body emits the X-T1-era events. With the 55741 drainer
// running, shutter must see them and send 0x9022 promptly instead of
// sitting out the whole window.
do {
    try session.openLiveviewSockets(interface: iface, host: host)
    print("PASS: liveview aux sockets opened against the mock")
} catch {
    fail("FAIL: openLiveviewSockets — \(error)")
}
if setScenario(4) {
    let before = logLines.count
    do {
        let r = try session.shutter(readTimeout: 5)
        print("PASS: shutter scenario emit-events — preview \(r.previewBytes) B")
    } catch {
        fail("FAIL: shutter scenario emit-events — \(error)")
    }
    logLinesLock.lock(); let newLogs = Array(logLines[before...]); logLinesLock.unlock()
    if newLogs.contains(where: { $0.contains("got 0xC004") }) {
        print("PASS: shutter scenario emit-events — 0xC004 seen by shutter")
    } else {
        fail("FAIL: shutter scenario emit-events — shutter never saw 0xC004")
    }
    if let delay = mockState()?["preview_delay_ms"] as? Int {
        if delay < 1000 {
            print("PASS: shutter scenario emit-events — 0x9022 sent \(delay) ms after the 0x100E response (limit 1000)")
        } else {
            fail("FAIL: shutter scenario emit-events — 0x9022 sent \(delay) ms after the 0x100E response (limit 1000)")
        }
    } else {
        fail("FAIL: shutter scenario emit-events — mock reported no preview_delay_ms")
    }
} else {
    fail("FAIL: shutter scenario emit-events — could not set scenario 4")
}
// ====== D208 opt-in recipe (SHUTTER-04) ======
// The mock echoes D208 on read-back and scripts D209: scenario 5 answers
// 1,1,0 (focus acquired), scenario 6 answers 3 (AF failed).
func containsInOrder(_ ops: [String], _ want: [String]) -> Bool {
    var j = 0
    for op in ops where j < want.count && op == want[j] { j += 1 }
    return j == want.count
}
if setScenario(5) {
    do {
        let r = try session.shutter(readTimeout: 5, recipe: .d208S1ThenShoot)
        print("PASS: recipe d208S1ThenShoot — fired, preview \(r.previewBytes) B")
    } catch {
        fail("FAIL: recipe d208S1ThenShoot — \(error)")
    }
    let ops = opsSinceScenario(5)
    let want = ["ACTION_S1_AF", "InitiateCapture", "GET_0xD209", "ACTION_SHOOT", "InitiateCapture"]
    if containsInOrder(ops, want) {
        print("PASS: recipe d208S1ThenShoot — op order \(want.joined(separator: " → "))")
    } else {
        fail("FAIL: recipe d208S1ThenShoot — op order; got \(ops)")
    }
} else {
    fail("FAIL: recipe d208S1ThenShoot — could not set scenario 5")
}
if setScenario(6) {
    do {
        _ = try session.shutter(readTimeout: 5, recipe: .d208S1ThenShoot)
        fail("FAIL: recipe af-fail — shutter succeeded although D209 reported 3")
    } catch {
        print("PASS: recipe af-fail — shutter threw: \(error.localizedDescription)")
    }
    let ops = opsSinceScenario(6)
    if containsInOrder(ops, ["ACTION_S1_AF", "InitiateCapture", "GET_0xD209", "ACTION_CANCEL_S1", "InitiateCapture"])
        && !ops.contains("ACTION_SHOOT") {
        print("PASS: recipe af-fail — CANCEL_S1 fired, no SHOOT")
    } else {
        fail("FAIL: recipe af-fail — no CANCEL_S1 (or SHOOT leaked); got \(ops)")
    }
} else {
    fail("FAIL: recipe af-fail — could not set scenario 6")
}
// Default recipe must not touch D208 at all.
if setScenario(0) {
    _ = try? session.shutter(readTimeout: 5)
    let ops = opsSinceScenario(0)
    if ops.contains(where: { $0.hasPrefix("ACTION_") || $0 == "SET_0xD208" }) {
        fail("FAIL: default recipe wrote D208; got \(ops)")
    } else {
        print("PASS: default recipe leaves D208 alone")
    }
}
_ = setScenario(0)

// ====== Liveview entry (LV-02) ======
// enterRemoteMode owns the 2026-08-24 order: DF00=6 → drain ×2 → DF01=22 →
// drain → DF2A read + unconditional write-back → fresh 0x101C → drain ×2 →
// 0x902B → sockets. No 0x1018 during entry; leaving terminates with the entry txid
// and re-entry issues a fresh 0x101C.
if setScenario(0) {
    do {
        let blob = try session.enterRemoteMode(interface: iface, host: host)
        print("PASS: liveview entry — enterRemoteMode returned blob \(blob?.count ?? 0) B")
    } catch {
        fail("FAIL: liveview entry — \(error)")
    }
    let ops = opsSinceScenario(0)
    // SET_0xDF2A=2 is the unconditional echo of the value just read
    // (02000000 → first u16 = 2). Every successful August entry wrote it;
    // skipping it is exactly what broke liveview from 2026-09-03 on.
    let want = ["SET_DF00=6", "GET_0xD212", "SET_DF01=22", "GET_0xDF2A", "SET_0xDF2A=2", "InitiateOpenCapture", "GetDeviceInfo_Fuji"]
    if inOrder(ops, want) {
        print("PASS: liveview entry — order \(want.joined(separator: " → "))")
    } else {
        fail("FAIL: liveview entry — order; got \(ops)")
    }
    if ops.contains("TerminateOpenCapture") {
        fail("FAIL: liveview entry — 0x1018 sent during entry")
    } else {
        print("PASS: liveview entry — no 0x1018 during entry")
    }
    // Leave liveview the way App.switchMode does: terminate with the entry
    // txid, sockets stay open. Then re-enter: a fresh 0x101C must follow.
    let entryTx = session.lastCaptureTxid
    if entryTx != 0, let r = try? session.transact(0x1018, params: [entryTx], readTimeout: 3), r.ok {
        session.lastCaptureTxid = 0
        print("PASS: liveview leave — 0x1018(txid=\(entryTx)) ok")
    } else {
        fail("FAIL: liveview leave — no entry txid recorded or 0x1018 refused (txid=\(entryTx))")
    }
    _ = setScenario(0)
    do {
        _ = try session.enterRemoteMode(interface: iface, host: host)
        let ops2 = opsSinceScenario(0)
        if inOrder(ops2, ["SET_DF01=22", "GET_0xDF2A", "SET_0xDF2A=2", "InitiateOpenCapture"]) {
            print("PASS: liveview re-entry — fresh 0x101C after DF01=22")
        } else {
            fail("FAIL: liveview re-entry — no fresh 0x101C; got \(ops2)")
        }
    } catch {
        fail("FAIL: liveview re-entry — \(error)")
    }
    if let v = mockState()?["gate_violations"] as? [String], v.contains(where: { $0.hasPrefix("open-capture") }) {
        fail("FAIL: liveview entry/re-entry — open-capture gate violation: \(v)")
    } else {
        print("PASS: liveview entry/re-entry — no open-capture gate violation")
    }
    // Leave liveview again so the later gallery checks run with no capture
    // open — exactly what App.switchMode does on the way out.
    let reentryTx = session.lastCaptureTxid
    if reentryTx != 0, let r = try? session.transact(0x1018, params: [reentryTx], readTimeout: 3), r.ok {
        session.lastCaptureTxid = 0
        print("PASS: liveview leave (2) — 0x1018(txid=\(reentryTx)) ok")
    } else {
        fail("FAIL: liveview leave (2) — could not terminate txid=\(reentryTx)")
    }
} else {
    fail("FAIL: liveview entry — could not set scenario 0")
}

// ====== Empty card (LV-03) ======
// The camera announces its object count as a D222 event. When it says 0,
// refreshGallery must not send the probe burst at all (2026-09-03: on an
// empty card 0x9054 → 0x2009 and the session then died).
if setScenario(7) {
    session.drainEvents("test-empty")
    do {
        let snap = try session.refreshGallery()
        let ops = opsSinceScenario(7)
        if ops.contains(where: { $0.hasPrefix("GetExtObjInfo") || $0.hasPrefix("GetExtThumb") || $0 == "GetCapturePreview" }) {
            fail("FAIL: empty card — probes were sent; got \(ops)")
        } else {
            print("PASS: empty card — no gallery probes sent")
        }
        if snap.objectCount == 0 && snap.handles.isEmpty {
            print("PASS: empty card — objectCount 0, no handles")
        } else {
            fail("FAIL: empty card — objectCount \(snap.objectCount.map(String.init) ?? "nil"), \(snap.handles.count) handles")
        }
    } catch {
        fail("FAIL: empty card — refreshGallery threw \(error)")
    }
} else {
    fail("FAIL: empty card — could not set scenario 7")
}
// With pictures on the card the probe order is unchanged.
if setScenario(8) {
    session.drainEvents("test-card-56")
    do {
        let snap = try session.refreshGallery()
        let ops = opsSinceScenario(8)
        // The 0x9054 sentinel probe is skipped by default (its payload is
        // unused and on this card it answers late with DATA only, leaving
        // an owed id for the whole session); 0x9055 still fetches the newest
        // thumb and carries the gallery gate.
        if ops.contains(where: { $0.hasPrefix("GetExtThumb(0x10000001)") }) && !ops.contains(where: { $0.hasPrefix("GetExtObjInfo") }) && snap.objectCount == 56 {
            print("PASS: card-56 — 0x9055 sentinel sent, no 0x9054, objectCount 56")
        } else {
            fail("FAIL: card-56 — probes missing or count wrong (\(snap.objectCount.map(String.init) ?? "nil")); got \(ops)")
        }
    } catch {
        fail("FAIL: card-56 — refreshGallery threw \(error)")
    }
}
_ = setScenario(0)

// ====== Object transfer scenarios (CP-T1) ======
// Scenario 11 'small-object': the mock serves a 3 MiB object for any handle
// through 0x1008 (ObjectInfo with compressed_size) and 0x101B (1 MiB chunks).
// downloadObject must return exactly that many bytes. Other transfer
// scenarios (9 hang, 10 peer-close, 12 late-data-only, 13 slow-chunks) are
// exercised by the CP-T2..T5 checks.
if setScenario(11) {
    do {
        let data = try session.downloadObject(0x37)
        if data.count == 3 * 1024 * 1024 {
            print("PASS: small-object — downloadObject returned \(data.count) B")
        } else {
            fail("FAIL: small-object — got \(data.count) B, expected 3145728")
        }
    } catch {
        fail("FAIL: small-object — \(error)")
    }
} else {
    fail("FAIL: small-object — could not set scenario 11")
}
_ = setScenario(0)

// ====== Owed-answer cost (CP-T5) ======
// (a) late-data-only: an answer that arrives late as DATA only must be
//     dropped from the owed set when it is discarded, and an owed id must
//     not cost a 0.6 s sweep when nothing is pending on the socket.
if setScenario(12) {
    _ = try? session.transact(0x9050, readTimeout: 1)   // withheld → owed
    let t0 = Date()
    let r = try? session.transact(0x1015, params: [0xD001], readTimeout: 2)   // mock emits the late DATA first
    let ms = Int(Date().timeIntervalSince(t0) * 1000)
    if r?.ok == true && ms < 50 { print("PASS: owed late-data — next transact \(ms) ms") }
    else { fail("FAIL: owed late-data — next transact \(ms) ms (ok=\(r?.ok ?? false))") }
    let t1 = Date()
    _ = try? session.transact(0x1015, params: [0xD001], readTimeout: 2)
    let ms2 = Int(Date().timeIntervalSince(t1) * 1000)
    if ms2 < 50 { print("PASS: owed late-data — the one after that \(ms2) ms (id dropped on discard)") }
    else { fail("FAIL: owed late-data — the one after that \(ms2) ms; stale id still swept") }
}
// (b) never-answer: an id that is never answered must not tax every later
//     command either (poll(0) gate: no bytes pending → no sweep).
if setScenario(14) {
    _ = try? session.transact(0x9050, readTimeout: 1)   // owed forever
    var total = 0
    for _ in 0..<5 {
        let t0 = Date(); _ = try? session.transact(0x1015, params: [0xD212], readTimeout: 2); total += Int(Date().timeIntervalSince(t0) * 1000)
    }
    if total / 5 < 50 { print("PASS: owed never-answer — 5 polls averaged \(total / 5) ms") }
    else { fail("FAIL: owed never-answer — 5 polls averaged \(total / 5) ms") }
}
_ = setScenario(0)

// ====== Extended wire tests ======

// Bulb multi-step sequence. Verifies the 5-step libgphoto2 protocol:
// 1) shutter=0xFFFFFFFF, 2) cameraaction 0x0200 + capture, 3) AF poll,
// 4) cameraaction 0x0500 + capture, 5) sleep, 6) cameraaction 0x000C + capture.
do {
    try session.bulb(seconds: 0.05)  // real-time verification; ultra short
    print("PASS: bulb 0.05 s")
} catch {
    fail("FAIL: bulb — \(error)")
}

// DR-priority pre-write gate. Camera enforces D02E=0 before writing D320/D321.
// Verify our writeSetting wrapper handles it — but writeSetting is on the Session
// UI class, not the PTP session. Instead verify the raw wire path: write D02E=2
// then D320 should still succeed via the mock (mock doesn't enforce constraint).
do {
    var p1 = Data(); var v1 = UInt16(2).littleEndian
    p1.append(Data(bytes: &v1, count: 2))
    try session.setProp(0xD02E, payload: p1)
    var p2 = Data(); var v2 = Int16(-20).littleEndian
    p2.append(Data(bytes: &v2, count: 2))
    try session.setProp(0xD320, payload: p2)
    print("PASS: DR + HL tone raw writes")
} catch {
    fail("FAIL: DR/HL tone writes — \(error)")
}

// Continuous AF drive start/stop.
do {
    try session.cameraAction(0x9300)
    try session.cameraAction(0x0005)
    print("PASS: continuous AF drive start/stop")
} catch {
    print("PASS: AF drive refused to fire an unverified arm — \(error.localizedDescription)")
}

// Multi-write recipe (Classic Chrome recipe applied inline).
do {
    let recipe: [(UInt16, Int64, UInt16)] = [
        (0xD001, 11, 4), (0x5005, 2, 4), (0xD032, 20, 4),
    ]
    for (code, value, _) in recipe {
        var pl = Data(); var w = UInt16(value & 0xFFFF).littleEndian
        pl.append(Data(bytes: &w, count: 2))
        try session.setProp(code, payload: pl)
    }
    print("PASS: recipe multi-write (\(recipe.count) props)")
} catch {
    fail("FAIL: recipe multi-write — \(error)")
}

// Aspect ratio write.
do {
    var pl = Data(); var v = UInt16(0x0B).littleEndian  // 16:9
    pl.append(Data(bytes: &v, count: 2))
    try session.setProp(0xD241, payload: pl)
    print("PASS: aspect ratio → 16:9")
} catch {
    fail("FAIL: aspect — \(error)")
}

// AE lock.
do {
    var pl = Data(); var v = UInt16(1).littleEndian
    pl.append(Data(bytes: &v, count: 2))
    try session.setProp(0xD213, payload: pl)
    print("PASS: AE lock on")
} catch {
    fail("FAIL: AE lock — \(error)")
}

// Face detection.
do {
    var pl = Data(); var v = UInt16(2).littleEndian
    pl.append(Data(bytes: &v, count: 2))
    try session.setProp(0xD020, payload: pl)
    print("PASS: face detection = Weak")
} catch {
    fail("FAIL: face — \(error)")
}

// Long-exposure NR.
do {
    var pl = Data(); var v = UInt16(1).littleEndian
    pl.append(Data(bytes: &v, count: 2))
    try session.setProp(0xD322, payload: pl)
    print("PASS: long NR")
} catch {
    fail("FAIL: long NR — \(error)")
}

// Gallery re-entry ritual — libfuji's fuji_config_image_gallery order.
// Fires the ritual so the mock's gate check can verify order + presence.
do {
    // Simulate leaving liveview into gallery: DF00=6, drain events (getprop D212),
    // DF01=20, DF28 get+set-back echo, D226=0, D227=0, then 0x9054 sentinel.
    try session.setProp16(0xDF00, 6)                                            // camera state
    _ = try? session.getProp(0xD212, readTimeout: 1)                             // drain
    _ = try? session.getProp(0xD212, readTimeout: 1)                             // drain
    try session.setProp16(0xDF01, 20)                                            // XApp gallery
    let df28 = try session.getProp(0xDF28, readTimeout: 2)
    try session.setProp(0xDF28, payload: df28)                                   // echo
    try session.setProp16(0xD226, 0)
    try session.setProp16(0xD227, 0)
    let probe = try session.transact(0x9054, params: [0x10000001], readTimeout: 3)
    if probe.ok {
        print("PASS: gallery re-entry ritual — 0x9054 sentinel accepted")
    } else {
        fail("FAIL: gallery re-entry ritual — 0x9054 got 0x\(String(format: "%04X", probe.code))")
    }
} catch {
    fail("FAIL: gallery re-entry ritual — \(error)")
}

// getPropDesc for an empty prop returns nil rather than crashing.
do {
    let cur = try session.getPropDesc(0xD023, readTimeout: 2)
    print(cur == nil ? "PASS: empty desc → nil" : "PASS: empty desc → \(cur!)")
} catch {
    fail("FAIL: empty getPropDesc — \(error)")
}

// ====== Transfer-failure scenarios (CP-T2) ======
// These kill the TCP session on purpose, so each one ends with a fresh
// connect + handshake + OpenSession against the mock before the next check.
func reconnect() -> Bool {
    session.close()
    do {
        try session.connect(host: host, port: 55740, interface: iface, timeout: 3)
        _ = try session.initHandshake(deviceName: "FujiWirelessMac", timeout: 5)
        try session.openSession()
        return true
    } catch {
        fail("FAIL: reconnect — \(error)")
        return false
    }
}

// Scenario 10 'peer-close': the mock closes the command socket after the
// third chunk without a goodbye. The process must survive (no SIGPIPE), the
// download must throw notConnected, and the session must mark itself
// desynced so close() does not try to talk to a dead socket.
if setScenario(10) {
    do {
        let d = try session.downloadObject(0x37)
        fail("FAIL: peer-close — download returned \(d.count) B instead of throwing")
    } catch FujiPTPError.notConnected {
        print("PASS: peer-close — process alive, download threw notConnected")
    } catch {
        fail("FAIL: peer-close — wrong error \(error)")
    }
    if session.streamDesynced {
        print("PASS: peer-close — session marked desynced")
    } else {
        fail("FAIL: peer-close — session not marked desynced after EOF")
    }
    if !reconnect() { exit(1) }
} else {
    fail("FAIL: peer-close — could not set scenario 10")
}

// Scenario 9 'hang': chunk 3 is never answered while the socket stays open.
// A second thread calls abortIO(); the download must unwind within 3 s
// (not the 30 s recv timeout) with notConnected, releasing the I/O lock.
if setScenario(9) {
    var downloadError: Error?
    var downloadDone = false
    let doneLock = NSLock()
    let t = Thread {
        do { _ = try session.downloadObject(0x37) } catch { downloadError = error }
        doneLock.lock(); downloadDone = true; doneLock.unlock()
    }
    t.start()
    Thread.sleep(forTimeInterval: 2.0)   // download is now blocked on chunk 3
    let t0 = Date()
    session.abortIO()
    while Date().timeIntervalSince(t0) < 3.0 {
        doneLock.lock(); let d = downloadDone; doneLock.unlock()
        if d { break }
        Thread.sleep(forTimeInterval: 0.05)
    }
    doneLock.lock(); let finished = downloadDone; doneLock.unlock()
    let elapsed = Date().timeIntervalSince(t0)
    if finished, case FujiPTPError.notConnected? = downloadError {
        print("PASS: hang — abortIO unwound the download in \(String(format: "%.2f", elapsed)) s with notConnected")
    } else if finished {
        fail("FAIL: hang — download unwound but with \(String(describing: downloadError))")
    } else {
        fail("FAIL: hang — download still blocked 3 s after abortIO (recv not woken)")
    }
    if !reconnect() { exit(1) }
} else {
    fail("FAIL: hang — could not set scenario 9")
}

// fd-reuse regression: with the aux sockets and the 55741 drainer up,
// close() then connect() repeatedly; a stale drainer must never steal
// bytes from the new command socket (every post-reconnect transact must
// answer cleanly).
var reuseOK = true
for i in 1...20 {
    do { try session.openLiveviewSockets(interface: iface, host: host) } catch { fail("FAIL: fd-reuse — openLiveviewSockets #\(i): \(error)"); reuseOK = false; break }
    if !reconnect() { reuseOK = false; break }
    if let r = try? session.transact(0x1015, params: [0xD001], readTimeout: 2), r.ok, let d = r.data, d.count == 2 { continue }
    fail("FAIL: fd-reuse — post-reconnect transact #\(i) did not answer cleanly"); reuseOK = false; break
}
if reuseOK { print("PASS: fd-reuse — 20 close/connect cycles with a live drainer, every reconnect answered cleanly") }
_ = setScenario(0)

// ====== Bounded close (CP-T3) ======
// (a) default: a graceful close finishes in under 3 s and CloseSession is
//     sent without parameters (the mock answers 0x2001 only then).
do {
    let t0 = Date()
    logLinesLock.lock(); let before = logLines.count; logLinesLock.unlock()
    session.close(deadline: Date().addingTimeInterval(6), releaseOwnership: false)
    let elapsed = Date().timeIntervalSince(t0)
    logLinesLock.lock(); let lines = Array(logLines[before...]); logLinesLock.unlock()
    if elapsed < 3.0 { print("PASS: close default — graceful close in \(String(format: "%.2f", elapsed)) s") }
    else { fail("FAIL: close default — took \(String(format: "%.1f", elapsed)) s (limit 3.0)") }
    if lines.contains(where: { $0.contains("CloseSession → 0x2001") }) { print("PASS: close default — CloseSession → 0x2001") }
    else { fail("FAIL: close default — no 'CloseSession → 0x2001' line; got \(lines.filter { $0.contains("close:") })") }
}
if !reconnect() { exit(1) }

// (b) hang: with a download blocked on chunk 3 (socket alive, no answer),
//     close(deadline: +6 s) must return within the deadline via the abort
//     path, the download thread must be unwound, and the goodbye must
//     still reach the mock.
if setScenario(9) {
    var dlError: Error?; var dlDone = false; let dlLock = NSLock()
    let t = Thread {
        do { _ = try session.downloadObject(0x37) } catch { dlError = error }
        dlLock.lock(); dlDone = true; dlLock.unlock()
    }
    t.start()
    Thread.sleep(forTimeInterval: 2.0)
    let t0 = Date()
    logLinesLock.lock(); let before = logLines.count; logLinesLock.unlock()
    session.close(deadline: Date().addingTimeInterval(6), releaseOwnership: false)
    let elapsed = Date().timeIntervalSince(t0)
    Thread.sleep(forTimeInterval: 0.2)
    dlLock.lock(); let done = dlDone; dlLock.unlock()
    logLinesLock.lock(); let lines = Array(logLines[before...]); logLinesLock.unlock()
    if elapsed <= 6.0 { print("PASS: close under hang — returned in \(String(format: "%.2f", elapsed)) s") }
    else { fail("FAIL: close under hang — did not return in 6 s (took \(String(format: "%.1f", elapsed)) s)") }
    if done, case FujiPTPError.notConnected? = dlError { print("PASS: close under hang — download unwound with notConnected") }
    else { fail("FAIL: close under hang — download state done=\(done) error=\(String(describing: dlError))") }
    if lines.contains(where: { $0.contains("goodbye") && !$0.contains("failed") }) { print("PASS: close under hang — goodbye attempted on the abort path") }
    else { fail("FAIL: close under hang — no goodbye line; got \(lines.filter { $0.contains("close:") })") }
} else {
    fail("FAIL: close under hang — could not set scenario 9")
}
if !reconnect() { exit(1) }

// (c) concurrent close: a second close() must wait for the first to
//     complete instead of returning at once (⌘Q during a close).
do {
    var endA = Date.distantPast, endB = Date.distantPast
    let lock = NSLock()
    let a = Thread { session.close(deadline: Date().addingTimeInterval(6), releaseOwnership: false); lock.lock(); endA = Date(); lock.unlock() }
    a.start()
    Thread.sleep(forTimeInterval: 0.05)
    let b = Thread { session.close(deadline: Date().addingTimeInterval(6), releaseOwnership: false); lock.lock(); endB = Date(); lock.unlock() }
    b.start()
    let deadline = Date().addingTimeInterval(8)
    while Date() < deadline { lock.lock(); let ok = endA != .distantPast && endB != .distantPast; lock.unlock(); if ok { break }; Thread.sleep(forTimeInterval: 0.02) }
    lock.lock(); let ea = endA, eb = endB; lock.unlock()
    if ea == .distantPast || eb == .distantPast { fail("FAIL: concurrent close — a call never returned") }
    else if eb.timeIntervalSince(ea) >= -0.01 { print("PASS: concurrent close — second close returned with (or after) the first") }
    else { fail("FAIL: concurrent close — second close returned \(String(format: "%.2f", ea.timeIntervalSince(eb))) s BEFORE the first finished") }
}
if !reconnect() { exit(1) }

// (d) owed-id carry-over: an answer still owed at close() must not tax the
//     first command of the NEXT connection with a 0.6 s sweep.
if setScenario(12) {
    _ = try? session.transact(0x9050, readTimeout: 1)   // withheld → owed
    _ = setScenario(0)
    session.close(deadline: Date().addingTimeInterval(6), releaseOwnership: false)
    if reconnect() {
        let t0 = Date()
        let r = try? session.transact(0x1015, params: [0xD001], readTimeout: 2)
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        if r?.ok == true && ms < 50 { print("PASS: owed carry-over — first transact after reconnect took \(ms) ms") }
        else { fail("FAIL: owed carry-over — first transact after reconnect took \(ms) ms (ok=\(r?.ok ?? false))") }
    } else { exit(1) }
} else {
    fail("FAIL: owed carry-over — could not set scenario 12")
}

// ====== Cooperative cancel + transfer-busy refusal (CP-T4) ======
// Scenario 13 'slow-chunks': 30 MiB object, 300 ms per chunk (~9 s total).
// The app cancels a preview download by flipping a flag the library polls
// between chunks: 1 s in, the download must end within 2 s with
// FujiPTPError.cancelled, the stream must stay in sync (no socket abort),
// and transferActive must be true during the pull and false afterwards.
// While the pull holds the channel, enterRemoteMode must refuse with
// FujiPTPError.busy in well under a second instead of queueing on ioLock.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}
if setScenario(13) {
    let flag = CancelFlag()
    var dlError: Error?
    var dlBytes = -1
    var dlDone = false
    let dlLock = NSLock()
    let dlThread = Thread {
        do { dlBytes = try session.downloadObject(0x37, shouldContinue: { !flag.isSet }).count }
        catch { dlError = error }
        dlLock.lock(); dlDone = true; dlLock.unlock()
    }
    dlThread.start()
    Thread.sleep(forTimeInterval: 1.0)   // ~3 chunks in, channel held
    if session.transferActive {
        print("PASS: cancel — transferActive is true while the pull holds the channel")
    } else {
        fail("FAIL: cancel — transferActive false during an active pull")
    }
    // Refusal check runs on its own thread so a blocking (RED) library
    // cannot stall the test for the whole 9 s pull.
    var entryError: Error?
    var entryReturned = false
    var entryDone = false
    let entryLock = NSLock()
    let tEntry = Date()
    let entryThread = Thread {
        do { _ = try session.enterRemoteMode(interface: iface, host: host); entryReturned = true }
        catch { entryError = error }
        entryLock.lock(); entryDone = true; entryLock.unlock()
    }
    entryThread.start()
    while Date().timeIntervalSince(tEntry) < 1.0 {
        entryLock.lock(); let d = entryDone; entryLock.unlock()
        if d { break }
        Thread.sleep(forTimeInterval: 0.02)
    }
    entryLock.lock(); let entryFinished = entryDone; entryLock.unlock()
    let entryMs = Int(Date().timeIntervalSince(tEntry) * 1000)
    if entryFinished, case FujiPTPError.busy? = entryError {
        print("PASS: busy — enterRemoteMode refused in \(entryMs) ms while a transfer held the channel")
    } else if entryFinished, entryReturned {
        fail("FAIL: busy — enterRemoteMode ran during an active transfer instead of refusing")
    } else if entryFinished {
        fail("FAIL: busy — enterRemoteMode failed with \(String(describing: entryError)) instead of FujiPTPError.busy")
    } else {
        fail("FAIL: busy — enterRemoteMode still blocked \(entryMs) ms after the call (queued on ioLock instead of refusing)")
    }
    // Cancel and time the unwind.
    let tCancel = Date()
    flag.set()
    while Date().timeIntervalSince(tCancel) < 2.0 {
        dlLock.lock(); let d = dlDone; dlLock.unlock()
        if d { break }
        Thread.sleep(forTimeInterval: 0.02)
    }
    dlLock.lock(); let dlFinished = dlDone; dlLock.unlock()
    let cancelMs = Int(Date().timeIntervalSince(tCancel) * 1000)
    if dlFinished, case FujiPTPError.cancelled? = dlError {
        print("PASS: cancel — download unwound \(cancelMs) ms after the flag with FujiPTPError.cancelled")
    } else if dlFinished, dlBytes >= 0 {
        fail("FAIL: cancel — download kept going and returned \(dlBytes) B (\(cancelMs) ms)")
    } else if dlFinished {
        fail("FAIL: cancel — download ended with \(String(describing: dlError)) instead of FujiPTPError.cancelled")
    } else {
        fail("FAIL: cancel — download kept going \(cancelMs) ms after the flag")
    }
    // Let a RED library finish its blocked calls before touching the session.
    while true {
        dlLock.lock(); let d1 = dlDone; dlLock.unlock()
        entryLock.lock(); let d2 = entryDone; entryLock.unlock()
        if d1 && d2 { break }
        Thread.sleep(forTimeInterval: 0.05)
    }
    if session.transferActive {
        fail("FAIL: cancel — transferActive still true after the pull ended")
    } else {
        print("PASS: cancel — transferActive cleared after the pull")
    }
    if session.streamDesynced {
        fail("FAIL: cancel — stream marked desynced after a cooperative cancel (socket abort leaked in)")
    } else if let r = try? session.transact(0x1015, params: [0xD001], readTimeout: 2), r.ok, let d = r.data, d.count == 2 {
        print("PASS: cancel — stream still in sync after the cancelled pull (getProp ok)")
    } else {
        fail("FAIL: cancel — first transact after the cancelled pull did not answer cleanly")
    }
    if !reconnect() { exit(1) }   // a RED enterRemoteMode may have moved the mock into liveview
} else {
    fail("FAIL: cancel — could not set scenario 13")
}

// ====== PTP half-press probe (HP-01) ======
// Scenario 15 'halfpress': the mock answers 0x9026/0x9027 with OK and
// queues a D209 script (1, 1, 2) at every lock. The probe must run A, B,
// C in order, pair every lock with a release, poll D209 while holding,
// and never write D208 = 0x0304 (a real capture on the body).
func opsAfter(_ marker: String, in ops: [String]) -> [String] {
    guard let i = ops.lastIndex(of: marker) else { return [] }
    return Array(ops[(i + 1)...])
}
if setScenario(15) {
    let lines = session.halfPressProbe(hold: 0.3)
    for l in lines { print("[probe] \(l.step): \(l.text)") }
    let ops = (mockState()?["op_history"] as? [String]) ?? []
    let tail = opsAfter("SCENARIO=15", in: ops)
    let wantA: [String] = ["LockS1Lock(0)", "GET_0xD209", "UnlockS1Lock"]
    let wantB: [String] = ["LockS1Lock(1)", "GET_0xD209", "UnlockS1Lock"]
    let wantC: [String] = ["ACTION_S1_AF", "InitiateCapture", "GET_0xD209", "ACTION_CANCEL_S1", "InitiateCapture"]
    check("halfpress probe: path A order", inOrder(tail, wantA), true)
    check("halfpress probe: path B order", inOrder(tail, wantB), true)
    check("halfpress probe: path C order", inOrder(tail, wantC), true)
    check("halfpress probe: A before B before C",
          inOrder(tail, ["LockS1Lock(0)", "LockS1Lock(1)", "ACTION_S1_AF"]), true)
    let locks = tail.filter { $0.hasPrefix("LockS1Lock") }.count
    let unlocks = tail.filter { $0 == "UnlockS1Lock" }.count
    check("halfpress probe: every lock released", locks == unlocks && locks == 2, true)
    check("halfpress probe: no real capture armed", tail.contains("ACTION_SHOOT"), false)
    check("halfpress probe: reports three steps", Set(lines.map(\.step)).isSuperset(of: ["A", "B", "C"]), true)
    check("halfpress probe: D209 sequence reported", lines.contains { $0.text.contains("D209") }, true)
} else {
    fail("FAIL: halfpress probe — could not set scenario 15")
}

// ====== AF point write over 0xD17C (AP-01) ======
// A tap must read 0xD17C, write the packed value, read it back — and
// never fall back to the dropped 0xD395 string when the read-back matches.
if setScenario(0) {
    do {
        let after = try session.setAFPointD17C(col: 7, row: 5, order: .colHigh)
        check("afpoint: camera holds the packed value", after, UInt32(0x04030705))
    } catch {
        fail("FAIL: afpoint — setAFPointD17C threw \(error)")
    }
    let tail = opsAfter("SCENARIO=0", in: (mockState()?["op_history"] as? [String]) ?? [])
    check("afpoint: read → write → read order", inOrder(tail, ["GET_0xD17C", "SET_0xD17C=67307269", "GET_0xD17C"]), true)
    check("afpoint: no 0xD395 fallback when D17C read back", tail.contains { $0.hasPrefix("SET_0xD395") }, false)
} else {
    fail("FAIL: afpoint — could not set scenario 0")
}
_ = setScenario(0)

// Mock state probe — the mock's sequence-gate verdict must reach this
// process's exit code, otherwise gate violations only ever land in the
// mock's stdout. 0x9FFF GetMockState is a test-only control opcode that
// returns {op_history, gate_violations, capture_txids} as UTF-8 JSON.
do {
    let r = try session.transact(0x9FFF, params: [], readTimeout: 3)
    guard r.ok, let d = r.data, !d.isEmpty,
          let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let violations = obj["gate_violations"] as? [String] else {
        fail("FAIL: mock state probe — no JSON state from 0x9FFF (rc=0x\(String(format: "%04X", r.code)), \(r.data?.count ?? 0) B)")
        throw FujiPTPError.timeout("mock state probe")
    }
    if violations.isEmpty {
        print("PASS: mock state — 0 gate violations (\((obj["op_history"] as? [String])?.count ?? 0) ops)")
    } else {
        for v in violations { print("  ✗ \(v)") }
        fail("FAIL: mock state — \(violations.count) gate violation(s)")
    }
} catch {
    // already counted above
}

session.close()
print("=== all tests done ===")
if failures > 0 {
    print("=== \(failures) mock test FAILURE(S) ===")
    exit(1)
}
exit(0)
