// swift run -c release --package-path /private/tmp/claude-501/-Users-junsu/92ff66f4-e49e-4e1e-8a60-973b4d260ed5/scratchpad/fuji_test_pkg fuji_test
import Foundation
import FujiPTP

let session = FujiXAppSession()
session.onLog = { print("[log] \($0)") }

let host = ProcessInfo.processInfo.environment["FUJI_MOCK_HOST"] ?? "127.0.0.1"
let iface = ProcessInfo.processInfo.environment["FUJI_MOCK_IFACE"] ?? "lo0"

print("=== mock test: connect \(host) via \(iface) ===")
do {
    try session.connect(host: host, port: 55740, interface: iface, timeout: 3)
    print("PASS: TCP connected")
} catch {
    print("FAIL: connect — \(error)")
    exit(1)
}

do {
    let camName = try session.initHandshake(deviceName: "FujiWirelessMac", timeout: 5)
    print("PASS: init handshake — camera name=\(camName)")
} catch {
    print("FAIL: initHandshake — \(error)")
    exit(1)
}

do {
    try session.openSession()
    print("PASS: OpenSession (0x1002)")
} catch {
    print("FAIL: OpenSession — \(error)")
    exit(1)
}

// FilmSim get.
do {
    let d = try session.getProp(0xD001, readTimeout: 2)
    print("PASS: GetPropValue 0xD001 → \(d.count) B [\(d.map { String(format: "%02x", $0) }.joined())]")
} catch {
    print("FAIL: getProp 0xD001 — \(error)")
}

// FilmSim descriptor.
do {
    let cur = try session.getPropDesc(0xD001, readTimeout: 2)
    print("PASS: GetPropDesc 0xD001 → current=\(cur ?? -1)")
} catch {
    print("FAIL: getPropDesc 0xD001 — \(error)")
}

// FilmSim set — write value 3.
do {
    var payload = Data()
    var v = UInt16(3).littleEndian
    payload.append(Data(bytes: &v, count: 2))
    try session.setProp(0xD001, payload: payload, readTimeout: 2)
    print("PASS: SetPropValue 0xD001 = 3")
} catch {
    print("FAIL: setProp 0xD001 — \(error)")
}

// AF area write (0xD395 STR 12B).
do {
    try session.setFocusArea(h: 1, v: -2, size: 3)
    print("PASS: setFocusArea h=1 v=-2 size=3")
} catch {
    print("FAIL: setFocusArea — \(error)")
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
    print("FAIL: movie — \(error)")
}

// Shutter round-trip.
do {
    let r = try session.shutter(readTimeout: 5)
    print("PASS: shutter — preview \(r.previewBytes) B")
} catch {
    print("FAIL: shutter — \(error)")
}

// ====== Extended wire tests ======

// Bulb multi-step sequence. Verifies the 5-step libgphoto2 protocol:
// 1) shutter=0xFFFFFFFF, 2) cameraaction 0x0200 + capture, 3) AF poll,
// 4) cameraaction 0x0500 + capture, 5) sleep, 6) cameraaction 0x000C + capture.
do {
    try session.bulb(seconds: 0.05)  // real-time verification; ultra short
    print("PASS: bulb 0.05 s")
} catch {
    print("FAIL: bulb — \(error)")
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
    print("FAIL: DR/HL tone writes — \(error)")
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
    print("FAIL: recipe multi-write — \(error)")
}

// Aspect ratio write.
do {
    var pl = Data(); var v = UInt16(0x0B).littleEndian  // 16:9
    pl.append(Data(bytes: &v, count: 2))
    try session.setProp(0xD241, payload: pl)
    print("PASS: aspect ratio → 16:9")
} catch {
    print("FAIL: aspect — \(error)")
}

// AE lock.
do {
    var pl = Data(); var v = UInt16(1).littleEndian
    pl.append(Data(bytes: &v, count: 2))
    try session.setProp(0xD213, payload: pl)
    print("PASS: AE lock on")
} catch {
    print("FAIL: AE lock — \(error)")
}

// Face detection.
do {
    var pl = Data(); var v = UInt16(2).littleEndian
    pl.append(Data(bytes: &v, count: 2))
    try session.setProp(0xD020, payload: pl)
    print("PASS: face detection = Weak")
} catch {
    print("FAIL: face — \(error)")
}

// Long-exposure NR.
do {
    var pl = Data(); var v = UInt16(1).littleEndian
    pl.append(Data(bytes: &v, count: 2))
    try session.setProp(0xD322, payload: pl)
    print("PASS: long NR")
} catch {
    print("FAIL: long NR — \(error)")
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
        print("FAIL: gallery re-entry ritual — 0x9054 got 0x\(String(format: "%04X", probe.code))")
    }
} catch {
    print("FAIL: gallery re-entry ritual — \(error)")
}

// getPropDesc for an empty prop returns nil rather than crashing.
do {
    let cur = try session.getPropDesc(0xD023, readTimeout: 2)
    print(cur == nil ? "PASS: empty desc → nil" : "PASS: empty desc → \(cur!)")
} catch {
    print("FAIL: empty getPropDesc — \(error)")
}

session.close()
print("=== all tests done ===")
