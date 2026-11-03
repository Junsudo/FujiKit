import CoreBluetooth
import CoreWLAN
import Network
import Foundation
import FujiKit
import FujiPTP
import FujiXSDK
import FujiUSBRaw

// A write to a socket the camera closed must surface as EPIPE, not SIGPIPE.
signal(SIGPIPE, SIG_IGN)

// This runs as the executable inside FujiKit.app (macOS attributes the
// Bluetooth permission to the bundle), so it is launched detached with no
// terminal. Send stdout to a log file the caller can tail, unbuffered.
if let logPath = ProcessInfo.processInfo.environment["FUJI_LOG"] {
    freopen(logPath, "w", stdout)
    freopen(logPath, "a", stderr)
}
setvbuf(stdout, nil, _IONBF, 0)

// macOS harness for FujiKit. Exists so the BLE core can be exercised against a
// real camera before it goes into the iOS app — CoreBluetooth is the same API
// on both platforms, so a pass here means the iOS port is sound.

let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? "scan"

func option(_ name: String) -> String? {
    guard let idx = args.firstIndex(of: name), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

let clientName = option("--name") ?? "FujiKit"
let scanSeconds = Double(option("--timeout") ?? "") ?? 10
let frameCount = Int(option("--count") ?? "") ?? 3
let frameSpacing = Double(option("--every") ?? "") ?? 3
let listenSeconds = Double(option("--for") ?? "") ?? 90
/// Command written to the camera's WiFi/command register. Several values raise
/// an access point but arm different services behind it, and the mapping is
/// undocumented, so it is worth sweeping. Given as hex, e.g. --opcode 0400.
let wifiOpcode: [UInt8] = {
    guard let text = option("--opcode") else { return [0x04, 0x00] }
    var bytes: [UInt8] = []
    var index = text.startIndex
    while index < text.endIndex, let next = text.index(index, offsetBy: 2, limitedBy: text.endIndex) {
        bytes.append(UInt8(text[index..<next], radix: 16) ?? 0)
        index = next
    }
    return bytes.isEmpty ? [0x04, 0x00] : bytes
}()

let commands = ["scan", "pair", "shutter", "focus", "interval", "dump", "listen",
                "usb-list", "usb-files", "usb-get", "usb-settings", "usb-setprop", "usb-survey", "usb-unknowns", "usb-snapshot", "usb-capture", "usb-maprecipe", "usb-writable", "usb-values", "usb-probe", "usb-setcap", "wifi", "wifi-discover", "wifi-connect", "wifi-join", "wifi-monitor", "wifi-sweep", "netcheck", "usb-banktest", "usb-banksave", "usb-bankwrite", "usb-apply", "usb-readlook", "usb-selectbank", "usb-staletest", "usb-clientmode", "usb-slotcursor", "usb-slotblock", "usb-slotwrite", "usb-slotmap", "usb-slotrecipe", "usb-slotclarity", "wifi-slots", "wifi-tether", "usb-modetest", "usb-d185test", "usb-bench", "xsdk-probe"]

func usage() {
    print("""
    usage: fuji-cli <\(commands.joined(separator: "|"))> [options]
      scan      discover cameras and print what they advertise
      pair      full registration handshake, then a test shutter
      shutter   reconnect to an already-bonded camera and fire
      focus     half-press to drive autofocus, no exposure
      interval  timelapse: --count N --every SECONDS
      dump      read every readable characteristic (what BLE exposes)
      listen    stay connected and log every notification (--for SECONDS)
      usb-list  find cameras attached over USB
      usb-files open a USB session and list the card
      usb-get   download files: --name FILE, or --count N for the newest N
      usb-settings  read key shooting properties over PTP
      usb-setprop   set→verify→restore a property: --code 0xD001 --value N
      usb-survey    read every supported property (name, value, writable)
      usb-values    dump full allowed-value list for every settable property
      usb-unknowns  dump full allowed-value lists for unnamed properties
      usb-snapshot  write every property value to a file (--out PATH) for diffing
      usb-capture   trigger a frame and pull it to a file (--out PATH)
      usb-maprecipe map unnamed properties to metadata fields via capture+exif
      usb-writable  probe which properties actually accept a write right now
      xsdk-probe    FUJIFILM SDK over wireless tether: [--dir SDK] [--ip ADDR | --usb]
                    [--load-only] [--set-ev N] [--set-shutter N] [--set-iso N]
                    [--set-f N] [--liveview FRAMES] [--shoot]
      wifi-tether [interface]
                    wireless tethered shooting: listen, let the camera dial in,
                    then find out whether the custom setting slots answer
      usb-modetest  survey the current CONNECTION MODE: how many properties are
                    advertised, whether the slot block answers, whether live
                    settings answer
      usb-bench     run the wireless app's probe suite over USB for comparison:
                    --caps --mf --aperture --capture --movie --steps (or --all)
      usb-d185test  read 0xD185, patch one recognisable field, write it back,
                    then check whether the change landed in a stored slot
      wifi-slots [host] [interface]
                    settle whether the custom setting slots answer over WiFi
      wifi-connect  BLE wake → camera AP → PTP over TCP, with a transfer proof
    options: --name NAME  --timeout SECONDS  --count N  --every SECONDS
    """)
}

/// The MAC address the ARP table holds for `ip` on `interface`, if resolved.
/// The camera and the house router both answer to 192.168.0.1, so the MAC is
/// what tells them apart.
func arpEntry(for ip: String, on interface: String) -> String? {
    let process = Process()
    process.launchPath = "/usr/sbin/arp"
    process.arguments = ["-an"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try? process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n")
    where line.contains("(\(ip))") && line.contains("on \(interface)") {
        let fields = line.split(separator: " ")
        if let index = fields.firstIndex(of: "at"), index + 1 < fields.count {
            return String(fields[index + 1])
        }
    }
    return nil
}

/// The network en0 is actually associated with.
///
/// `CWInterface.ssid()` returns nil without Location permission, and the ARP
/// cache only fills once something has been sent, so neither is a dependable
/// way to know whether a join worked. `ipconfig getsummary` reports the SSID
/// directly and needs no permission.
func currentSSID(interface: String = "en0") -> String? {
    let process = Process()
    process.launchPath = "/usr/sbin/ipconfig"
    process.arguments = ["getsummary", interface]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try? process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("SSID :") else { continue }
        let value = trimmed.dropFirst("SSID :".count).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }
    return nil
}

/// Gets the Mac onto the camera's access point and the session onto TCP 55740.
///
/// CoreWLAN association to this hidden WPA2/WPA3-transition AP is flaky
/// (tmpErr), so association is only attempted best-effort; the loop's real
/// gate is whether 192.168.0.1:55740 accepts, which also covers the user
/// joining by hand from the WiFi menu.
func joinCameraAP(ssid: String, passphrase: String?, session: FujiXAppSession,
                  totalSeconds: Int = 180) throws {
    // Join exactly once, with networksetup — the only method that reliably
    // associates to this hidden WPA2/WPA3-transition AP on this Mac. Repeated
    // CWInterface.associate calls kept knocking the fresh link over, and
    // CWInterface.ssid() returns nil without Location permission so it can't be
    // used to decide whether we're still on the AP. So: join once, then trust
    // the en0-pinned socket to tell us the truth by connecting or not.
    if let pass = passphrase {
        let join = Process()
        join.launchPath = "/usr/sbin/networksetup"
        join.arguments = ["-setairportnetwork", "en0", ssid, pass]
        try? join.run(); join.waitUntilExit()
        print("  issued networksetup join for \(ssid)")
    }
    let deadline = Date().addingTimeInterval(TimeInterval(totalSeconds))
    var announced = false
    while Date() < deadline {
        // The socket is bound to en0, so this reaches the camera even with the
        // wired 192.168.0.x router still up — no need to unplug ethernet.
        if (try? session.connect(timeout: 2)) != nil { return }
        if !announced {
            print("  waiting for 192.168.0.1:55740 (ethernet can stay plugged)")
            announced = true
        }
        sleep(1)
    }
    throw FujiPTPError.timeout("could not reach the camera at 192.168.0.1:55740")
}

/// Join → init → OpenSession → XApp negotiation → thumbnail proof.
/// Shared by wifi-connect (BLE first) and wifi-join (AP already up).
func runXAppValidation(ssid: String, passphrase: String?) {
    let session = FujiXAppSession()
    session.onLog = { print("  \($0)") }
    defer { session.close() }
    do {
        try joinCameraAP(ssid: ssid, passphrase: passphrase, session: session)
        print("TCP 192.168.0.1:55740 connected — sending Fuji init packet")
        let camName = try session.initHandshake(deviceName: clientName)
        print("camera answered as \"\(camName)\"")
        try session.openSession()
        print("PTP session open — negotiating XApp mode")
        let summary = try session.xappSetup()
        print("camera state: \(summary.cameraState)")
        if let count = summary.objectCount { print("importable objects: \(count)") }
        if !summary.handles.isEmpty {
            let shown = summary.handles.prefix(8).map(String.init).joined(separator: ", ")
            print("handles: \(shown)\(summary.handles.count > 8 ? " …" : "")")
        }
        if !summary.skipped.isEmpty {
            print("refused steps: \(summary.skipped.joined(separator: ", "))")
        }
        if let handle = summary.handles.first {
            do {
                let thumb = try session.getThumb(handle)
                let out = "/Users/junsu/Desktop/fuji-wifi-thumb.jpg"
                try thumb.write(to: URL(fileURLWithPath: out))
                print("thumbnail pulled over WiFi → \(out) (\(thumb.count) bytes)")
            } catch {
                print("thumbnail fetch failed: \(error.localizedDescription)")
            }
        }
    } catch {
        print("failed: \(error.localizedDescription)")
    }
}

/// The one question the wireless work exists to answer: over the cable an
/// iPhone cannot reach 0xD18E-0xD1A5 unless the body is in RAW conversion mode,
/// because Apple's imaging stack drops properties the camera never advertised.
/// Over WiFi the packets are ours, so nothing is in a position to drop them —
/// if the registers answer here, the RAW conversion detour goes away.
/// Wireless tethered shooting: the camera has joined a network and is waiting
/// to be invited, so this listens and lets it dial in, then asks the question.
func runTetherSlots(interface: String) {
    let discovery = FujiTetherDiscovery()
    discovery.onLog = { print("  \($0)") }
    let tether = FujiWirelessTether()
    tether.onLog = { print("  \($0)") }
    defer { tether.disconnect() }
    do {
        print("waiting for the camera — it must be in CONNECTION MODE →")
        print("WIRELESS TETHER SHOOTING FIXED and on this network")
        let camera = try discovery.waitForCamera(interface: interface)
        print("camera \"\(camera.model)\" at \(camera.address):\(camera.port)")

        try tether.connect(host: camera.address, clientName: clientName, interface: interface)
        print("session open, camera answered as \"\(tether.cameraName)\"")

        // The cursor is advertised over USB too, so it settles nothing on its
        // own. The block behind it is the whole question.
        do {
            try tether.selectSlot(1)
            print("slot cursor accepted")
        } catch {
            print("slot cursor refused: \(error.localizedDescription)")
        }
        guard tether.slotBlockReachable() else {
            print("RESULT: the slot block does not answer over wireless tether")
            return
        }
        print("RESULT: the slot block answers over wireless tether")
        for slot in Int64(1)...Int64(7) {
            let rows = (try? tether.readSlot(slot)) ?? []
            let film = rows.first { $0.code == 0xD192 }?.value
            let name = (try? tether.getRawProperty(0xD18D)).map(FujiPTPClient.decodePTPString) ?? ""
            let read = rows.filter { $0.value != nil }.count
            print("  C\(slot): film sim \(film.map(String.init) ?? "—")"
                  + "  name \"\(name)\"  \(read)/\(rows.count) read")
        }
    } catch {
        print("failed: \(error.localizedDescription)")
    }
}

func runWirelessSlots(host: String, interface: String) {
    let tether = FujiWirelessTether()
    tether.onLog = { print("  \($0)") }
    defer { tether.disconnect() }
    do {
        print("connecting to \(host):55740 over \(interface) — the camera must be in")
        print("CONNECTION MODE → WIRELESS TETHER SHOOTING FIXED, and this Mac on its network")
        try tether.connect(host: host, clientName: clientName, interface: interface)
        print("camera answered as \"\(tether.cameraName)\", session open")

        // The cursor is advertised over USB as well, so it proves nothing on its
        // own. The block behind it is the answer.
        do {
            try tether.selectSlot(1)
            print("slot cursor accepted")
        } catch {
            print("slot cursor refused: \(error.localizedDescription)")
        }
        guard tether.slotBlockReachable() else {
            print("the slot block does NOT answer over WiFi — 0xD192 unreadable")
            print("wireless is no better than USB tethered mode for this")
            return
        }
        print("the slot block answers over WiFi")
        for slot in Int64(1)...Int64(7) {
            let rows = (try? tether.readSlot(slot)) ?? []
            let film = rows.first { $0.code == 0xD192 }?.value
            let name = (try? tether.getRawProperty(0xD18D)).map(FujiPTPClient.decodePTPString) ?? ""
            let read = rows.filter { $0.value != nil }.count
            print("  C\(slot): film sim \(film.map(String.init) ?? "—")"
                  + "  name \"\(name)\"  \(read)/\(rows.count) registers read")
        }
    } catch {
        print("failed: \(error.localizedDescription)")
    }
}


/// D185 blob write test via raw USB. Bypasses ImageCaptureCore so it works
/// regardless of what CONNECTION MODE the camera is in.

// MARK: - usb-bench

/// Runs the SAME probe suite over USB that the wireless app runs over
/// SoftAP, and prints it in the same shape, so the two can be read side by
/// side. That is the whole point: USB is a known-good reference. A
/// sequence that works here and fails over SoftAP isolates the difference
/// to the transport; one that fails in BOTH places means our encoding is
/// wrong and no amount of wireless work will fix it.
///
/// Everything goes through FujiUSBRaw (libusb), so it works in whatever
/// CONNECTION MODE the camera is in and can send vendor opcodes that
/// ImageCaptureCore will not.
func runUSBBench(_ args: [String]) -> Int32 {
    func want(_ name: String) -> Bool {
        args.contains("--all") || args.contains("--\(name)")
            || !args.contains(where: { $0.hasPrefix("--") })
    }
    let raw = FujiUSBRaw()
    do { try raw.open() }
    catch {
        print("usb-bench: open failed — \(error.localizedDescription)")
        print("  the camera must be plugged in and awake; any CONNECTION MODE is fine for libusb")
        return 1
    }
    defer { raw.close() }
    print("usb-bench: USB PTP session open")

    func stamp() -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
        return f.string(from: Date())
    }
    func say(_ s: String) { print("[\(stamp())] \(s)") }

    func readInt(_ code: UInt16, width: Int) -> Int64? {
        guard let d = try? raw.getProperty(code), d.count >= width else { return nil }
        switch width {
        case 1: return Int64(Int8(bitPattern: d[d.startIndex]))
        case 2: return Int64(Int16(bitPattern: d.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }.littleEndian))
        default: return Int64(Int32(bitPattern: d.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian))
        }
    }
    func hex(_ d: Data?) -> String {
        guard let d, !d.isEmpty else { return "empty" }
        return d.prefix(48).map { String(format: "%02x", $0) }.joined() + (d.count > 48 ? "…(\(d.count)B)" : "")
    }

    // 1. What does the camera advertise over USB? Straight comparison with
    //    the ~11 properties it advertises over SoftAP.
    if want("caps") {
        say("— capabilities —")
        if let info = try? raw.operation(0x1001) {
            say("0x1001 GetDeviceInfo: \(info.count) B")
            say("  raw = \(hex(info))")
        } else { say("0x1001 GetDeviceInfo refused") }
        if let b = try? raw.operation(0x902B) {
            say("0x902B GetDevicePropDescAll: \(b.count) B")
            say("  raw = \(b.map { String(format: "%02x", $0) }.joined())")
        } else { say("0x902B refused over USB") }
        for code: UInt16 in [0x500E, 0x5007, 0x5010, 0x500A, 0xD171, 0xD1BA, 0xD1BB, 0xD229, 0xD22A, 0xD208] {
            let d = try? raw.getProperty(code)
            say(String(format: "  0x%04X = %@", code, hex(d)))
        }
    }

    // 2. Manual focus. 0xD171 is an INT16 ABSOLUTE pulse position, not a
    //    delta — that is why 4-byte relative writes did nothing.
    if want("mf") {
        say("— manual focus —")
        if let d = try? raw.operation(0x1014, params: [UInt32(0xD171)]) {
            say("0xD171 desc: \(hex(d))")
        }
        guard let pos = readInt(0xD171, width: 2) else {
            say("0xD171 unreadable — on this body it collapses to zeros unless focus mode is MF")
            return 0
        }
        say("0xD171 current pulse = \(pos)")
        for delta: Int64 in [200, -200] {
            let target = pos + delta
            var v = Int16(clamping: target).littleEndian
            do {
                try raw.setProperty(0xD171, Data(bytes: &v, count: 2))
                Thread.sleep(forTimeInterval: 1.0)
                let now = readInt(0xD171, width: 2)
                say("0xD171 ← \(target) (2-byte INT16): now \(now.map(String.init) ?? "?") \(now == target ? "ARRIVED" : "(undershoot is normal)")")
            } catch {
                say("0xD171 ← \(target) refused — \(error.localizedDescription)")
            }
        }
        // Continuous drive: 0xD1BA start = (direction << 8) | speedIndex,
        // 0xD1BB stop = 1. STOP is sent no matter what — a START without a
        // STOP runs the lens to its mechanical end.
        for (name, dir) in [("NEAR", UInt32(0)), ("FAR", UInt32(1))] {
            let value = (dir << 8) | 4
            do {
                try raw.setProperty(0xD1BA, uint32: value)
                say(String(format: "0xD1BA ← 0x%08X (%@ speed 4) accepted — running 400 ms", value, name))
                Thread.sleep(forTimeInterval: 0.4)
            } catch {
                say("0xD1BA \(name) refused — \(error.localizedDescription)")
            }
            do { try raw.setProperty(0xD1BB, uint16: 1); say("0xD1BB stop sent") }
            catch { say("0xD1BB stop FAILED — \(error.localizedDescription) — lens may still be driving") }
            Thread.sleep(forTimeInterval: 0.5)
            say("  0xD171 now \(readInt(0xD171, width: 2).map(String.init) ?? "?")")
        }
    }

    // 3. Aperture — does an absolute write stick over USB?
    if want("aperture") {
        say("— aperture —")
        let before = readInt(0x5007, width: 2)
        say("0x5007 before = \(before.map(String.init) ?? "?")")
        for target: UInt16 in [710, 1100] {
            do {
                try raw.setProperty(0x5007, uint16: target)
                Thread.sleep(forTimeInterval: 2.0)
                let now = readInt(0x5007, width: 2)
                say("0x5007 ← \(target): after 2 s = \(now.map(String.init) ?? "?") \(now == Int64(target) ? "STUCK" : "RESTORED by the camera")")
            } catch { say("0x5007 ← \(target) refused — \(error.localizedDescription)") }
        }
        if let b = before { try? raw.setProperty(0x5007, uint16: UInt16(clamping: b)) }
    }

    // 4. Capture — the same D208 arm + 0x100E + 0x9022 the wireless app
    //    sends, with the same 0xD229 verdict.
    if want("capture") {
        say("— capture —")
        let before = readInt(0xD229, width: 4)
        say("0xD229 shots remaining before = \(before.map(String.init) ?? "?")")
        do {
            try raw.setProperty(0xD208, uint16: 0x0304)
            let back = try? raw.getProperty(0xD208)
            say("0xD208 ← 0x0304 armed; read-back \(hex(back))")
            _ = try raw.operation(0x100E, params: [0, 0])
            say("0x100E InitiateCapture accepted")
            for attempt in 1...6 {
                Thread.sleep(forTimeInterval: 0.4)
                let p = try? raw.operation(0x9022)
                let n = p?.count ?? 0
                say("0x9022 preview drain \(attempt)/6 → \(n) B")
                if n > 0 { break }
            }
        } catch { say("capture failed — \(error.localizedDescription)") }
        Thread.sleep(forTimeInterval: 2.0)
        let after = readInt(0xD229, width: 4)
        switch (before, after) {
        case let (b?, a?) where a < b: say("VERDICT: file written (D229 \(b) → \(a))")
        case let (b?, a?): say("VERDICT: no file (D229 stayed \(b) → \(a))")
        default: say("VERDICT: D229 unreadable")
        }
    }

    // 5. Movie — the user's criterion: remaining movie seconds must tick
    //    down once per second while recording.
    if want("movie") {
        say("— movie —")
        let before = readInt(0xD22A, width: 4)
        say("0xD22A remaining seconds before = \(before.map(String.init) ?? "?")")
        do {
            _ = try raw.operation(0x9020, params: [0, 0])
            say("0x9020 InitiateMovieCapture accepted — sampling for 6 s")
            var series: [Int64] = []
            for t in 1...6 {
                Thread.sleep(forTimeInterval: 1.0)
                let v = readInt(0xD22A, width: 4)
                if let v { series.append(v) }
                say("  t+\(t)s: 0xD22A = \(v.map(String.init) ?? "?")")
            }
            _ = try? raw.operation(0x9021, params: [0])
            say("0x9021 stop sent")
            if let f = series.first, let l = series.last, l < f {
                say("VERDICT: recording (counted down \(f) → \(l))")
            } else {
                say("VERDICT: NOT recording (0xD22A never moved: \(series.map(String.init).joined(separator: ", ")))")
            }
        } catch { say("movie failed — \(error.localizedDescription)") }
    }

    // 6. The step family — the only exposure controls proven alive over
    //    SoftAP. Do they behave the same over USB?
    if want("steps") {
        say("— step opcodes —")
        for (name, op, prop) in [("StepShutterspeed", UInt16(0x902C), UInt16(0xD240)),
                                 ("StepFnumber", UInt16(0x902D), UInt16(0x5007)),
                                 ("StepExposureBias", UInt16(0x902E), UInt16(0x5010))] {
            for param in [UInt32(0), UInt32(1)] {
                let before = readInt(prop, width: prop == 0x5010 ? 2 : 4)
                let ok = (try? raw.operation(op, params: [param])) != nil
                Thread.sleep(forTimeInterval: 1.2)
                let after = readInt(prop, width: prop == 0x5010 ? 2 : 4)
                say(String(format: "0x%04X %@(param=%u) %@: %@ → %@", op, name, param,
                           ok ? "accepted" : "refused",
                           before.map(String.init) ?? "?", after.map(String.init) ?? "?"))
            }
        }
    }

    say("usb-bench: done")
    return 0
}

func runD185Test() -> Int32 {
    let raw = FujiUSBRaw()
    do {
        try raw.open()
    } catch {
        print("open failed: \(error.localizedDescription)")
        return 1
    }
    defer { raw.close() }

    let blob: Data
    do { blob = try raw.getProperty(0xD185) }
    catch { print("cannot read D185: \(error.localizedDescription)"); return 1 }
    print("D185 size: \(blob.count) bytes")
    guard blob.count >= 40 else {
        print("D185 too short — mode may not support it")
        return 1
    }
    let numParams: UInt16 = blob.withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
    let offset = blob.count - Int(numParams) * 4
    print("numParams=\(numParams)  params start at offset \(offset)")

    let filmIndex = 8
    let originalFilm: Int32 = blob.withUnsafeBytes {
        $0.load(fromByteOffset: offset + filmIndex * 4, as: Int32.self).littleEndian
    }
    print("D185 FilmSimulation (idx 8) before = \(originalFilm)")

    // Point cursor at C7, read C7 film sim so we have a before value.
    do { try raw.setProperty(0xD18C, uint16: 7) }
    catch { print("set cursor failed: \(error.localizedDescription)"); return 1 }

    let slotBefore: UInt16
    do {
        let d = try raw.getProperty(0xD192)
        slotBefore = d.count >= 2 ? d.withUnsafeBytes { $0.load(as: UInt16.self).littleEndian } : 0xFFFF
    } catch {
        print("C7 D192 read failed: \(error.localizedDescription)")
        return 1
    }
    print("C7 D192 before = \(slotBefore)")

    // Patch field 8 to REALA ACE (20) and write the whole blob back.
    var patched = blob
    let target: Int32 = 20
    patched.withUnsafeMutableBytes { bytes in
        bytes.storeBytes(of: target.littleEndian,
                         toByteOffset: offset + filmIndex * 4, as: Int32.self)
    }
    do { try raw.setProperty(0xD185, patched) }
    catch { print("D185 write failed: \(error.localizedDescription)"); return 1 }
    print("D185 patched write accepted")

    // Re-point cursor and re-read C7.
    _ = try? raw.setProperty(0xD18C, uint16: 7)
    let slotAfter: UInt16
    do {
        let d = try raw.getProperty(0xD192)
        slotAfter = d.count >= 2 ? d.withUnsafeBytes { $0.load(as: UInt16.self).littleEndian } : 0xFFFF
    } catch {
        print("C7 D192 read failed: \(error.localizedDescription)")
        return 1
    }
    print("C7 D192 after  = \(slotAfter)")

    if slotAfter == 20 { print("VERDICT: D185 write updated the stored slot") }
    else if slotAfter == slotBefore { print("VERDICT: D185 write did NOT touch the stored slot") }
    else { print("VERDICT: slot moved but not to our value") }
    return 0
}

print("fuji-cli starting (command=\(command))")

// Commands with no Bluetooth or USB dependency are handled before the top-level
// FujiBLEClient() is constructed. Constructing it triggers a TCC permission
// check on macOS, and a raw executable has no Info.plist to answer with — so
// the process is killed before the command ever runs.
if command == "xsdk-probe" {
    exit(runXSDKProbe())
}
if command == "wifi-tether" {
    runTetherSlots(interface: CommandLine.arguments.count > 2
                   ? CommandLine.arguments[2] : "en0")
    exit(0)
}
if command == "usb-d185test" {
    exit(runD185Test())
}
if command == "usb-bench" {
    exit(runUSBBench(Array(CommandLine.arguments.dropFirst(2))))
}
if command == "usb-modetest" {
    exit(await runUSB(command))
}

let client = FujiBLEClient()
client.onLog = { print($0) }
// Answer the camera's position requests with a fixed test fix. On iOS this is
// where a real CoreLocation reading goes; here it only has to prove the packet
// format is accepted and that the camera stops re-asking.
let testLatitude = 40.91257, testLongitude = -73.12318, testAltitude = 25.0
client.onGeotagRequested = {
    Task {
        do {
            try await client.sendGeotag(latitude: testLatitude,
                                        longitude: testLongitude,
                                        altitude: testAltitude)
        } catch {
            print("    geotag send failed: \(error.localizedDescription)")
        }
    }
}
client.onNotification = { uuid, data in
    print("    <notify \(uuid)> \(data.map { String(format: "%02x", $0) }.joined())")
}

func runUSB(_ command: String) async -> Int32 {
    let ptp = FujiPTPClient()
    ptp.onLog = { print($0) }
    ptp.startBrowsing()

    // Browsing is asynchronous and the daemon can take a while to re-enumerate
    // a camera that was just released, so poll rather than waiting a fixed slot.
    var cameras: [FujiUSBCamera] = []
    let browseDeadline = Double(option("--browse") ?? "") ?? 15
    // ICDeviceBrowser delivers its delegate callbacks on the main run loop, so
    // spin it explicitly rather than sleeping — a plain Task.sleep can starve
    // those callbacks and the camera never shows up.
    let start = Date()
    while Date().timeIntervalSince(start) < browseDeadline {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.3))
        cameras = ptp.visibleCameras()
        if !cameras.isEmpty { break }
    }
    guard let camera = cameras.first else {
        print("no USB camera found — connect it and set CONNECTION MODE to USB TETHER SHOOTING")
        return 1
    }
    print("cameras: \(cameras.map(\.describeLine).joined(separator: ", "))")
    if command == "usb-list" { return 0 }

    do {
        if command == "usb-banktest" {
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)

            let bank = Int64(option("--bank") ?? "") ?? 4
            // A picture setting to move, and a value it is currently not on.
            let probeCode: UInt16 = 0xD001            // film simulation
            let probeType = fujiSDKPropertyTypes[probeCode] ?? 4
            let bankType = fujiSDKPropertyTypes[0xD18C] ?? 4

            let originalBank = try await ptp.getProperty(0xD18C, dataType: bankType)
            print("starting bank: C\(originalBank)")
            guard bank >= 4 else {
                print("refusing to touch C\(bank): this test is limited to C4 and above")
                return 1
            }

            // Survey the banks we are allowed to touch before changing
            // anything. Writing a value that a neighbouring bank already holds
            // makes the result unreadable, which is how the first run of this
            // test wasted itself.
            func surveyBanks() async throws -> [Int64: Int64] {
                var seen: [Int64: Int64] = [:]
                for slot in Int64(4)...Int64(7) {
                    try await ptp.setProperty(0xD18C, value: slot, dataType: bankType)
                    seen[slot] = try await ptp.getProperty(probeCode, dataType: probeType)
                }
                return seen
            }

            let before = try await surveyBanks()
            print("film simulation per bank: "
                + before.keys.sorted().map { "C\($0)=\(before[$0]!)" }.joined(separator: " "))

            if args.contains("--readonly") {
                // One property is too narrow a question: two banks can share a
                // film simulation and still differ in every other way. Compare a
                // spread of picture settings, and if any of them differs across
                // banks then selecting a bank does scope the read.
                let watched: [(UInt16, String)] = [
                    (0xD001, "film simulation"), (0xD007, "dynamic range"),
                    (0xD008, "colour"), (0x5005, "white balance"),
                    (0xD023, "grain"), (0xD032, "clarity"),
                    (0xD320, "highlight"), (0xD321, "shadow"),
                    (0xD029, "colour chrome"), (0x5015, "sharpness"),
                ]
                var perBank: [Int64: [UInt16: Int64]] = [:]
                for slot in Int64(4)...Int64(7) {
                    try await ptp.setProperty(0xD18C, value: slot, dataType: bankType)
                    var values: [UInt16: Int64] = [:]
                    for (code, _) in watched {
                        let type = fujiSDKPropertyTypes[code] ?? 4
                        if let v = try? await ptp.getProperty(code, dataType: type) {
                            values[code] = v
                        }
                    }
                    perBank[slot] = values
                }
                var differing: [String] = []
                for (code, label) in watched {
                    let seen = Set(perBank.values.compactMap { $0[code] })
                    if seen.count > 1 {
                        differing.append(label)
                        let detail = (Int64(4)...Int64(7))
                            .map { "C\($0)=\(perBank[$0]?[code].map(String.init) ?? "?")" }
                            .joined(separator: " ")
                        print("  \(label): \(detail)")
                    }
                }
                print(differing.isEmpty
                    ? "every watched setting reads the same in all four banks — either "
                    + "they genuinely hold the same look, or reads ignore the bank"
                    : "reads ARE bank-aware: \(differing.joined(separator: ", ")) differ between banks")
                try await ptp.setProperty(0xD18C, value: originalBank, dataType: bankType)
                print("returned to C\(originalBank) without writing anything")
                ptp.close()
                return 0
            }

            // Something no bank currently holds, so its appearance is proof.
            let taken = Set(before.values)
            guard let target = (Int64(1)...Int64(20)).first(where: { !taken.contains($0) }) else {
                print("every film simulation is already in use across the banks; "
                    + "cannot pick an unambiguous test value")
                return 1
            }
            print("writing film simulation \(target) into C\(bank) — no bank holds it")

            try await ptp.setProperty(0xD18C, value: bank, dataType: bankType)
            try await ptp.setProperty(probeCode, value: target, dataType: probeType)
            let readBack = try await ptp.getProperty(probeCode, dataType: probeType)
            print("wrote \(target), reads \(readBack): \(readBack == target ? "took" : "REFUSED")")

            let after = try await surveyBanks()
            print("after the write: "
                + after.keys.sorted().map { "C\($0)=\(after[$0]!)" }.joined(separator: " "))

            let changed = after.filter { $0.value != before[$0.key] }.keys.sorted()
            if changed == [bank] && after[bank] == target {
                print("VERDICT: per-bank storage confirmed — only C\(bank) changed")
            } else if changed.count > 1 {
                print("VERDICT: the write leaked into C\(changed.map(String.init).joined(separator: ", C")) "
                    + "— settings are not confined to the selected bank")
            } else if after[bank] != target {
                print("VERDICT: C\(bank) did not keep the value (holds \(after[bank] ?? -1)); "
                    + "the write went to the live state only")
            } else {
                print("VERDICT: unclear — changed banks \(changed), C\(bank)=\(after[bank] ?? -1)")
            }

            // Put back exactly what each bank held.
            for (slot, value) in before.sorted(by: { $0.key < $1.key }) {
                try await ptp.setProperty(0xD18C, value: slot, dataType: bankType)
                try await ptp.setProperty(probeCode, value: value, dataType: probeType)
            }
            try await ptp.setProperty(0xD18C, value: originalBank, dataType: bankType)
            print("restored every bank and returned to C\(originalBank)")
            ptp.close()
            return 0
        }

        if command == "usb-banksave" {
            // 0xD18C only picks which bank is active; it does not scope reads or
            // writes, which both go to the live settings. If banks are reachable
            // at all it will be through the dedicated registers: 0xD260 looks
            // like "save the live settings into bank N" and 0xD34C like
            // "load bank N". This tries that pair and nothing else — 0xD261
            // appears to be a reset and is left alone.
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)

            let bank = Int64(option("--bank") ?? "") ?? 4
            guard bank >= 4 else {
                print("refusing to touch C\(bank): this test is limited to C4 and above")
                return 1
            }
            let film: UInt16 = 0xD001
            let filmType = fujiSDKPropertyTypes[film] ?? 4
            let saveType = fujiSDKPropertyTypes[0xD260] ?? 4
            let loadType = fujiSDKPropertyTypes[0xD34C] ?? 4

            let original = try await ptp.getProperty(film, dataType: filmType)
            print("live film simulation: \(original)")

            // Deliberately not PROVIA: it is the camera's default, so an empty
            // bank showing PROVIA would look exactly like a successful save.
            // Bleach Bypass with heavy grain cannot be mistaken for a default.
            let stored: Int64 = 18            // Bleach Bypass
            let decoy: Int64 = 11             // Classic Chrome
            let grain: UInt16 = 0xD023
            let grainType = fujiSDKPropertyTypes[grain] ?? 4
            let originalGrain = try await ptp.getProperty(grain, dataType: grainType)

            try await ptp.setProperty(film, value: stored, dataType: filmType)
            try await ptp.setProperty(grain, value: 5, dataType: grainType)
            print("live set to film simulation \(stored) (Bleach Bypass) with strong large grain")

            do {
                try await ptp.setProperty(0xD260, value: bank, dataType: saveType)
                print("0xD260 = \(bank) accepted (asking the camera to save into C\(bank))")
            } catch {
                print("0xD260 refused: \(error.localizedDescription)")
            }

            try await ptp.setProperty(film, value: decoy, dataType: filmType)
            print("live changed to \(decoy)")

            do {
                try await ptp.setProperty(0xD34C, value: bank, dataType: loadType)
                let recalled = try await ptp.getProperty(film, dataType: filmType)
                print("0xD34C = \(bank) accepted, live now reads \(recalled)")
                if recalled == stored {
                    print("VERDICT: C\(bank) really holds the saved look — save and "
                        + "recall work, so recipes can live in banks")
                } else {
                    print("VERDICT: recall gave \(recalled), not the \(stored) we saved; "
                        + "these registers do not store a recipe the way we hoped")
                }
            } catch {
                print("0xD34C refused: \(error.localizedDescription)")
                print("VERDICT: no way found to load a bank over PTP")
            }

            try await ptp.setProperty(film, value: original, dataType: filmType)
            try await ptp.setProperty(grain, value: originalGrain, dataType: grainType)
            print("live restored to film simulation \(original), grain \(originalGrain)")
            print("NOW CHECK C\(bank) ON THE CAMERA: it should show Bleach Bypass "
                + "with strong large grain if 0xD260 saved into it")
            ptp.close()
            return 0
        }

        if command == "usb-bankwrite" {
            // The camera's live settings ARE the selected custom bank's
            // settings, so the way into C4 is to make C4 current and then edit.
            // CustomSettingAutoUpdate is what commits those edits back into the
            // bank — turning it off, as an earlier attempt here did, is exactly
            // backwards.
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)

            let bank = Int64(option("--bank") ?? "") ?? 4
            guard bank >= 4 else {
                print("refusing to touch C\(bank): limited to C4 and above")
                return 1
            }
            let bankType = fujiSDKPropertyTypes[0xD18C] ?? 4
            let autoType = fujiSDKPropertyTypes[0xD307] ?? 4

            let startingBank = try await ptp.getProperty(0xD18C, dataType: bankType)
            let auto = try await ptp.getProperty(0xD307, dataType: autoType)
            print("current bank C\(startingBank), auto-update = \(auto)")

            if auto != 1 {
                try await ptp.setProperty(0xD307, value: 1, dataType: autoType)
                print("auto-update turned on so edits land in the bank")
            }

            try await ptp.setProperty(0xD18C, value: bank, dataType: bankType)
            let nowBank = try await ptp.getProperty(0xD18C, dataType: bankType)
            print("selected C\(bank), camera reports C\(nowBank)")

            // A look nobody would mistake for a default or for the previous
            // contents of the slot.
            let marks: [(UInt16, Int64, String)] = [
                (0xD001, 18, "film simulation Bleach Bypass"),
                (0xD023, 5,  "grain strong large"),
                (0xD008, 40, "colour +4"),
            ]
            for (code, value, label) in marks {
                let type = fujiSDKPropertyTypes[code] ?? 4
                do {
                    try await ptp.setProperty(code, value: value, dataType: type)
                    let back = try await ptp.getProperty(code, dataType: type)
                    print("  \(label): wrote \(value), reads \(back) \(back == value ? "✓" : "✗")")
                } catch {
                    print("  \(label): refused (\(error.localizedDescription))")
                }
            }

            print("")
            print("CHECK THE CAMERA NOW:")
            print("  1. does the body show C\(bank) as the active custom setting?")
            print("  2. does C\(bank) hold Bleach Bypass with strong large grain and colour +4?")
            print("nothing has been restored — the point is to see whether it stuck")
            ptp.close()
            return 0
        }

        if command == "usb-slotclarity" {
            // Clarity showed as unavailable after the last probe run, but that
            // was self-inflicted: the probes had set the slot to record RAW and
            // to write HEIF, and the camera greys clarity out in that
            // combination. Put the format back to a plain JPEG and see whether
            // the value written to 0xD1A2 was there all along.
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let slot = Int64(option("--slot") ?? "") ?? 7
            guard slot >= 4 else { print("limited to C4 and above"); return 1 }
            let cursorType = fujiSDKPropertyTypes[0xD18C] ?? 4
            let start = try? await ptp.getProperty(0xD18C, dataType: cursorType)
            try await ptp.setProperty(0xD18C, value: slot, dataType: cursorType)

            print("before: quality \(try await ptp.getProperty(0xD18F, dataType: 4)), "
                + "format \(try await ptp.getProperty(0xD1A4, dataType: 4)), "
                + "0xD1A2 = \(try await ptp.getProperty(0xD1A2, dataType: 4))")

            // FINE, and JPEG rather than HEIF.
            for (code, value, label) in [(UInt16(0xD18F), Int64(2), "quality FINE"),
                                         (0xD1A4, 1, "format JPEG")] {
                do {
                    try await ptp.setProperty(code, value: value, dataType: 4)
                    print("  \(label) ✓")
                } catch {
                    print("  \(label): refused (\(error.localizedDescription))")
                }
            }
            // Write clarity again now that nothing should be blocking it.
            do {
                try await ptp.setProperty(0xD1A2, value: 30, dataType: 4)
                let back = try await ptp.getProperty(0xD1A2, dataType: 4)
                print("  0xD1A2 ← 30, reads \(back)")
            } catch {
                print("  0xD1A2 refused: \(error.localizedDescription)")
            }

            if let start { try? await ptp.setProperty(0xD18C, value: start, dataType: cursorType) }
            print("")
            print("CHECK C\(slot): is clarity now settable, and does it read +3?")
            ptp.close()
            return 0
        }

        if command == "usb-slotrecipe" {
            // Write a real recipe into a slot using the mapping worked out so
            // far, and give the still-unnamed registers distinctive values so
            // that reading the slot on the camera says what they are.
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let slot = Int64(option("--slot") ?? "") ?? 7
            guard slot >= 4 else {
                print("refusing to touch C\(slot): limited to C4 and above")
                return 1
            }
            let cursorType = fujiSDKPropertyTypes[0xD18C] ?? 4
            let start = try? await ptp.getProperty(0xD18C, dataType: cursorType)
            try await ptp.setProperty(0xD18C, value: slot, dataType: cursorType)

            // Kodachrome 64 (fujixweekly), in the units this camera takes.
            let known: [(UInt16, Int64, String)] = [
                (0xD192, 11,    "film simulation Classic Chrome"),
                (0xD191, 0,     "DR priority off"),
                (0xD190, 200,   "dynamic range DR200"),
                (0xD19F, 20,    "colour +2"),
                (0xD199, 4,     "white balance daylight"),
                (0xD19B, -5,    "WB shift blue -5"),
                (0xD19D, 0,     "highlight 0"),
                (0xD19E, 50,    "shadow +5"),
                (0xD1A1, 32768, "noise reduction -4"),
                (0xD1A2, 30,    "clarity +3"),
            ]
            // Deliberately extreme, so each is unmistakable on the camera.
            let probes: [(UInt16, Int64)] = [
                (0xD18E, 3), (0xD193, 120), (0xD194, 120),
                (0xD197, 3), (0xD198, 3), (0xD19A, 3),
                (0xD1A0, 40), (0xD1A3, 3), (0xD1A5, 3),
            ]

            for (code, value, label) in known {
                do {
                    try await ptp.setProperty(code, value: value, dataType: 4)
                    print("  \(label) ✓")
                } catch {
                    print("  \(label): refused (\(error.localizedDescription))")
                }
            }
            for (code, value) in probes {
                let ok = (try? await ptp.setProperty(code, value: value, dataType: 4)) != nil
                print(String(format: "  probe 0x%04X ← %d %@", code, value,
                             (ok ? "✓" : "refused") as NSString))
            }

            if let start { try? await ptp.setProperty(0xD18C, value: start, dataType: cursorType) }
            print("")
            print("LOOK AT C\(slot) ON THE CAMERA. It should be Classic Chrome, DR200,")
            print("colour +2, shadow +5, clarity +3, NR -4, WB daylight with blue -5.")
            print("Then report grain, colour chrome, colour chrome FX blue, sharpness")
            print("and anything else that looks extreme — that names the probes.")
            ptp.close()
            return 0
        }

        if command == "usb-slotmap" {
            // Name the rest of the slot block by moving one live setting at a
            // time and seeing which slot register follows. The live registers
            // are already identified, so whatever changes alongside them is the
            // slot's copy of the same thing.
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let slot = Int64(option("--slot") ?? "") ?? 7
            guard slot >= 4 else {
                print("refusing to touch C\(slot): limited to C4 and above")
                return 1
            }
            let cursorType = fujiSDKPropertyTypes[0xD18C] ?? 4
            let start = try? await ptp.getProperty(0xD18C, dataType: cursorType)
            let block = Array(stride(from: UInt16(0xD18E), through: 0xD1A5, by: 1))

            func readBlock() async -> [UInt16: Int64] {
                try? await ptp.setProperty(0xD18C, value: slot, dataType: cursorType)
                try? await Task.sleep(nanoseconds: 400_000_000)
                var values: [UInt16: Int64] = [:]
                for code in block {
                    if let v = try? await ptp.getProperty(code, dataType: 4) { values[code] = v }
                }
                return values
            }

            // One distinctive value per still-unnamed setting.
            let probes: [(UInt16, Int64, String)] = [
                (0xD023, 4, "grain"),
                (0xD029, 3, "colour chrome"),
                (0xD030, 3, "colour chrome FX blue"),
                (0x5015, 30, "sharpness"),
                (0xD189, 3, "smooth skin"),
                (0xD00B, 7, "WB shift red"),
                (0xD322, 2, "long exposure NR"),
                (0xD00A, 2, "colour space"),
            ]

            var baseline = await readBlock()
            for (code, value, label) in probes {
                let type = fujiSDKPropertyTypes[code] ?? 4
                let previous = try? await ptp.getProperty(code, dataType: type)
                guard (try? await ptp.setProperty(code, value: value, dataType: type)) != nil else {
                    print("  \(label): the live setting would not move")
                    continue
                }
                let after = await readBlock()
                let moved = after.filter { $0.value != baseline[$0.key] }.keys.sorted()
                print("  \(label) → " + (moved.isEmpty ? "nothing in the slot block moved"
                    : moved.map { String(format: "0x%04X", $0) }.joined(separator: ", ")))
                baseline = after
                if let previous {
                    try? await ptp.setProperty(code, value: previous, dataType: type)
                    baseline = await readBlock()
                }
            }
            if let start { try? await ptp.setProperty(0xD18C, value: start, dataType: cursorType) }
            ptp.close()
            return 0
        }

        if command == "usb-slotwrite" {
            // The last unknown: whether the per-slot block accepts writes. Park
            // the cursor on a slot, change one setting, move the cursor away and
            // back, and see whether it stayed. Confined to C4 and above.
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let slot = Int64(option("--slot") ?? "") ?? 7
            guard slot >= 4 else {
                print("refusing to touch C\(slot): limited to C4 and above")
                return 1
            }
            let cursorType = fujiSDKPropertyTypes[0xD18C] ?? 4
            let film: UInt16 = 0xD192          // film simulation, within the slot
            let start = try? await ptp.getProperty(0xD18C, dataType: cursorType)

            try await ptp.setProperty(0xD18C, value: slot, dataType: cursorType)
            let before = try await ptp.getProperty(film, dataType: 4)
            let target: Int64 = before == 11 ? 2 : 11    // Velvia or Classic Chrome
            print("C\(slot) film simulation \(before) → \(target)")

            do {
                try await ptp.setProperty(film, value: target, dataType: 4)
            } catch {
                print("write refused: \(error.localizedDescription)")
                if let start { try? await ptp.setProperty(0xD18C, value: start, dataType: cursorType) }
                ptp.close()
                return 0
            }

            // Move the cursor away and back so the value has to come from the
            // slot rather than from anything cached alongside the cursor.
            let elsewhere: Int64 = slot == 4 ? 5 : 4
            try await ptp.setProperty(0xD18C, value: elsewhere, dataType: cursorType)
            _ = try? await ptp.getProperty(film, dataType: 4)
            try await ptp.setProperty(0xD18C, value: slot, dataType: cursorType)
            let after = try await ptp.getProperty(film, dataType: 4)
            print("after a round trip, C\(slot) reads \(after)")
            print(after == target
                  ? "WRITES WORK — a recipe can be put into any slot"
                  : "the value did not stick (\(after))")

            try? await ptp.setProperty(film, value: before, dataType: 4)
            if let start { try? await ptp.setProperty(0xD18C, value: start, dataType: cursorType) }
            print("restored C\(slot) to \(before)")
            ptp.close()
            return 0
        }

        if command == "usb-slotblock" {
            // 0xD18C is a cursor into a per-slot mirror of the picture settings
            // at 0xD18E-0xD1A5, not a control that moves the camera. The way to
            // prove it is to park the cursor on two different slots and read
            // that block: if the numbers follow the cursor, each slot is
            // addressable and a recipe can be written into any of them.
            //
            // Reading only. The block is absent from the camera's advertised
            // property list, but so was the slot name, and writing that worked.
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let cursorType = fujiSDKPropertyTypes[0xD18C] ?? 4
            let start = try? await ptp.getProperty(0xD18C, dataType: cursorType)

            let slots: [Int64] = (option("--slots") ?? "5,7")
                .split(separator: ",").compactMap { Int64($0) }
            var readings: [Int64: [UInt16: Int64]] = [:]
            for slot in slots {
                try? await ptp.setProperty(0xD18C, value: slot, dataType: cursorType)
                try? await Task.sleep(nanoseconds: 500_000_000)
                var values: [UInt16: Int64] = [:]
                for code in stride(from: UInt16(0xD18E), through: 0xD1A5, by: 1) {
                    if let v = try? await ptp.getProperty(code, dataType: 4) { values[code] = v }
                }
                readings[slot] = values
                print("C\(slot): \(values.count) of 24 readable")
            }

            if args.contains("--table") {
                // Side by side, so a slot whose look is known names the columns.
                // Pad by hand: %s in a format string wants a C pointer, and
                // handing it a Swift String reads whatever happens to be there.
                func column(_ text: String) -> String {
                    String(repeating: " ", count: max(0, 8 - text.count)) + text
                }
                let codes = Set(readings.values.flatMap(\.keys)).sorted()
                print("code   " + slots.map { column("C\($0)") }.joined())
                for code in codes {
                    let row = slots.map { slot in
                        column(readings[slot]?[code].map(String.init) ?? "·")
                    }.joined()
                    print(String(format: "0x%04X ", code) + row)
                }
                if let start { try? await ptp.setProperty(0xD18C, value: start, dataType: cursorType) }
                ptp.close()
                return 0
            }

            let a = readings[slots.first ?? 5] ?? [:], b = readings[slots.last ?? 7] ?? [:]
            let differing = a.keys.filter { a[$0] != b[$0] }.sorted()
            if a.isEmpty {
                print("the per-slot block does not answer in this mode")
            } else if differing.isEmpty {
                print("the block reads the same at both cursor positions — either the "
                    + "slots hold identical looks or the cursor is not being honoured")
                for code in a.keys.sorted().prefix(24) {
                    print(String(format: "  0x%04X = %d", code, a[code]!))
                }
            } else {
                print("THE CURSOR WORKS — these differ between C5 and C7:")
                for code in differing {
                    print(String(format: "  0x%04X: C5=%d C7=%d", code, a[code]!, b[code]!))
                }
            }
            if let start { try? await ptp.setProperty(0xD18C, value: start, dataType: cursorType) }
            ptp.close()
            return 0
        }

        if command == "usb-slotcursor" {
            // 0xD18C is not a mode switch — it is a cursor into the stored
            // presets, which is why the body never moved when it was written.
            // A commented-out fragment in libfuji shows the order: write 0xD21C
            // first, then the cursor, then read the slot name back. The name is
            // the right thing to verify against, because each slot has its own.
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)

            func slotName() async -> String {
                guard let raw = try? await ptp.getRawProperty(0xD18D) else { return "(unreadable)" }
                return FujiPTPClient.decodePTPString(raw)
            }

            let cursorType = fujiSDKPropertyTypes[0xD18C] ?? 4
            let start = try? await ptp.getProperty(0xD18C, dataType: cursorType)
            print("cursor starts at C\(start.map(String.init) ?? "?"), name \"\(await slotName())\"")

            for slot in Int64(4)...Int64(7) {
                // The unlock write first. Its value is not documented; 0 and 1
                // are the plausible ones, so try both before giving up on it.
                var unlocked = false
                for probe in [Int64(0), 1] {
                    if (try? await ptp.setProperty(0xD21C, value: probe, dataType: 4)) != nil {
                        unlocked = true
                        break
                    }
                }
                do {
                    try await ptp.setProperty(0xD18C, value: slot, dataType: cursorType)
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    print("  C\(slot): name \"\(await slotName())\"\(unlocked ? "" : "  (0xD21C refused)")")
                } catch {
                    print("  C\(slot): cursor refused (\(error.localizedDescription))")
                }
            }
            if let start {
                try? await ptp.setProperty(0xD18C, value: start, dataType: cursorType)
            }
            ptp.close()
            return 0
        }

        if command == "usb-clientmode" {
            // Fuji gates behaviour behind a client mode: the camera will not act
            // on some requests until the client has declared what it is. We have
            // been writing settings over USB without ever doing that, which is a
            // candidate for why the custom slot register accepts a value and
            // then ignores it.
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)

            for (code, label) in [(UInt16(0xDF00), "camera state"), (0xDF01, "client state"),
                                  (0xDF21, "image version"), (0xDF22, "object version"),
                                  (0xDF24, "remote version"), (0xDF25, "remote object version"),
                                  (0xD207, "priority mode")] {
                let type = fujiSDKPropertyTypes[code] ?? 4
                if let value = try? await ptp.getProperty(code, dataType: type) {
                    print(String(format: "  0x%04X %@ = %d", code, label as NSString, value))
                } else {
                    print(String(format: "  0x%04X %@ — not supported here", code, label as NSString))
                }
            }

            // Handing the settings to the PC is the documented way to stop the
            // body owning them; if anything unlocks the slot switch, this is it.
            if let target = Int64(option("--priority") ?? "") {
                let type = fujiSDKPropertyTypes[0xD207] ?? 4
                do {
                    try await ptp.setProperty(0xD207, value: target, dataType: type)
                    let back = try await ptp.getProperty(0xD207, dataType: type)
                    print("priority mode → \(back) \(back == target ? "✓" : "✗")")
                } catch {
                    print("priority mode refused: \(error.localizedDescription)")
                }
            }
            if let mode = Int64(option("--client-state") ?? "") {
                let type = fujiSDKPropertyTypes[0xDF01] ?? 4
                do {
                    try await ptp.setProperty(0xDF01, value: mode, dataType: type)
                    print("client state set to \(mode)")
                } catch {
                    print("client state refused: \(error.localizedDescription)")
                }
            }

            // With whatever mode is now in force, try the slot switch again and
            // judge it by the look, which cannot lie.
            if let target = Int64(option("--bank") ?? "") {
                let bankType = fujiSDKPropertyTypes[0xD18C] ?? 4
                let filmType = fujiSDKPropertyTypes[0xD001] ?? 4
                let filmBefore = try await ptp.getProperty(0xD001, dataType: filmType)
                for code in [UInt16(0xD18C), 0xD260, 0xD261] {
                    let type = fujiSDKPropertyTypes[code] ?? 4
                    try? await ptp.setProperty(code, value: target, dataType: type)
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    let film = try await ptp.getProperty(0xD001, dataType: filmType)
                    let slot = try await ptp.getProperty(0xD18C, dataType: bankType)
                    print(String(format: "  0x%04X ← C%d: slot says C%d, film %d %@",
                                 code, target, slot, film,
                                 (film != filmBefore ? "— THE LOOK MOVED" : "") as NSString))
                    if film != filmBefore { break }
                }
            }
            ptp.close()
            return 0
        }

        if command == "usb-staletest" {
            // Reading the slot register is truthful; writing it is not, and the
            // written value then sticks. Whose memory is that — the camera's, or
            // the Mac's imaging daemon caching a property after a write? Closing
            // the session and opening a fresh one separates the two.
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let bankType = fujiSDKPropertyTypes[0xD18C] ?? 4
            let filmType = fujiSDKPropertyTypes[0xD001] ?? 4

            let slotTruth = try await ptp.getProperty(0xD18C, dataType: bankType)
            let filmTruth = try await ptp.getProperty(0xD001, dataType: filmType)
            print("before: slot C\(slotTruth), film simulation \(filmTruth)")

            let decoy: Int64 = slotTruth == 7 ? 6 : 7
            try await ptp.setProperty(0xD18C, value: decoy, dataType: bankType)
            let slotAfter = try await ptp.getProperty(0xD18C, dataType: bankType)
            let filmAfter = try await ptp.getProperty(0xD001, dataType: filmType)
            print("wrote C\(decoy): slot reads C\(slotAfter), film simulation \(filmAfter)")
            print(filmAfter == filmTruth
                  ? "  the look did not move, so the body is still on C\(slotTruth)"
                  : "  the look moved too — this really did switch slots")

            ptp.close()
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let slotFresh = try await ptp.getProperty(0xD18C, dataType: bankType)
            print("after reopening the session: slot reads C\(slotFresh)")
            print(slotFresh == slotTruth
                  ? "VERDICT: the stale value lives in this session — the Mac's imaging "
                  + "layer caches a property once written, and a fresh session tells the truth"
                  : "VERDICT: the camera itself is holding the written value (\(slotFresh)); "
                  + "it accepts the setting without acting on it")
            ptp.close()
            return 0
        }

        if command == "usb-selectbank" {
            // Fujifilm's own SDK does not switch custom settings by writing
            // 0xD18C at all. SDK_SetCustomSetting is a switch on a mode: mode 1
            // writes 0xD34C, mode 2 writes 0xD260, and 3 and 4 write 0xD261 and
            // 0xD262. This body does not support 0xD34C, so 0xD260 is the one
            // worth trying.
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)

            let target = Int64(option("--bank") ?? "") ?? 6
            guard target >= 4 else {
                print("refusing to select C\(target): limited to C4 and above")
                return 1
            }
            let bankType = fujiSDKPropertyTypes[0xD18C] ?? 4
            let before = try await ptp.getProperty(0xD18C, dataType: bankType)
            print("camera reports slot C\(before)")

            // 0xD18C cannot be trusted to say whether the body moved: it echoes
            // whatever is written to it. The picture settings can't lie — a real
            // slot change brings that slot's look with it — so watch the film
            // simulation instead.
            let filmType = fujiSDKPropertyTypes[0xD001] ?? 4
            let filmBefore = try await ptp.getProperty(0xD001, dataType: filmType)
            print("film simulation here: \(filmBefore)")

            for code in [UInt16(0xD260), 0xD261, 0xD262] {
                let type = fujiSDKPropertyTypes[code] ?? 4
                do {
                    try await ptp.setProperty(code, value: target, dataType: type)
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    let slot = try await ptp.getProperty(0xD18C, dataType: bankType)
                    let film = try await ptp.getProperty(0xD001, dataType: filmType)
                    print(String(format: "  0x%04X ← %d: slot register says C%d, film simulation %d",
                                 code, target, slot, film))
                    if film != filmBefore {
                        print("  the look changed, so this really did move the camera")
                        ptp.close()
                        return 0
                    }
                } catch {
                    print(String(format: "  0x%04X refused: %@", code,
                                 error.localizedDescription as NSString))
                }
            }
            print("the look never changed — none of these switch the slot, whatever "
                + "the slot register claims")
            ptp.close()
            return 0
        }

        if command == "usb-readlook" {
            // Reads back the picture settings exactly as the camera holds them.
            // Useful when a look has been dialled in by hand: the numbers here
            // are the ground truth for what a recipe should send, including the
            // units, which are not the menu's.
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let watched: [(UInt16, String)] = [
                (0xD001, "film simulation"), (0xD02E, "DR priority"),
                (0xD007, "dynamic range"), (0xD320, "highlight tone"),
                (0xD321, "shadow tone"), (0xD008, "colour"),
                (0x5015, "sharpness"), (0xD01C, "noise reduction"),
                (0xD023, "grain"), (0xD029, "colour chrome"),
                (0xD030, "colour chrome FX blue"), (0xD032, "clarity"),
                (0x5005, "white balance"), (0xD017, "colour temperature"),
                (0xD00B, "WB shift red"), (0xD00C, "WB shift blue"),
                (0xD104, "mono warm-cool"), (0xD031, "mono magenta-green"),
                (0xD322, "long exposure NR"), (0xD00A, "colour space"),
                (0xD189, "smooth skin"), (0xD18C, "custom slot"),
            ]
            for (code, label) in watched {
                let type = fujiSDKPropertyTypes[code] ?? 4
                if let value = try? await ptp.getProperty(code, dataType: type) {
                    let shown = FujiPropertyValues.label(code: code, value: value)
                    print(String(format: "  0x%04X %-24@ = %6d  %@", code, label as NSString,
                                 value, (shown ?? "") as NSString))
                } else {
                    print(String(format: "  0x%04X %-24@ = unreadable", code, label as NSString))
                }
            }
            ptp.close()
            return 0
        }

        if command == "usb-apply" {
            // Writes one look into whatever custom slot the camera is showing.
            // The slot cannot be chosen from here — the body ignores writes to
            // its bank register — so the photographer selects it and this fills
            // it in.
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)

            // Kodak Ultramax 400, from fujixweekly.com, in camera units.
            let look: [(UInt16, Int64, String)] = [
                (0xD001, 11,    "film simulation Classic Chrome"),
                // The tone curves are refused outright while D-Range Priority is
                // on, so it has to be switched off before them.
                (0xD02E, 0,     "DR priority off"),
                (0xD320, 10,    "highlight +1"),
                (0xD321, 10,    "shadow +1"),
                (0xD008, 40,    "colour +4"),
                (0x5015, 0,     "sharpness 0"),
                (0xD01C, 32768, "noise reduction -4"),
                (0xD023, 5,     "grain strong large"),
                (0xD029, 2,     "colour chrome weak"),
                (0xD030, 1,     "colour chrome FX blue off"),
                (0xD032, 30,    "clarity +3"),
                (0x5005, 2,     "white balance auto"),
                (0xD00B, 1,     "WB shift red +1"),
                (0xD00C, -5,    "WB shift blue -5"),
            ]
            for (code, value, label) in look {
                let type = fujiSDKPropertyTypes[code] ?? 4
                do {
                    try await ptp.setProperty(code, value: value, dataType: type)
                    let back = try await ptp.getProperty(code, dataType: type)
                    print("  \(label): \(back == value ? "✓" : "✗ camera kept \(back)")")
                } catch {
                    print("  \(label): refused (\(error.localizedDescription))")
                }
            }

            if args.contains("--name-limit") {
                // How long a slot name may be is not documented, and a name
                // that is silently truncated would misrepresent the recipe on
                // the body. Grow one until the camera objects.
                print("finding the longest name the camera accepts")
                var longest = 0
                for length in 1...40 {
                    let probe = String(repeating: "A", count: length)
                    do {
                        try await ptp.setStringProperty(0xD18D, value: probe)
                        longest = length
                    } catch {
                        print("  \(length) characters refused: \(error.localizedDescription)")
                        break
                    }
                }
                print("longest accepted name: \(longest) characters")

                // Characters outside plain ASCII are the other question: a
                // recipe named in Korean should either work or be transliterated
                // rather than written as rubbish.
                for sample in ["Ultramax 400", "코닥 울트라맥스", "Ultra-max_400!"] {
                    do {
                        try await ptp.setStringProperty(0xD18D, value: sample)
                        print("  accepted: \"\(sample)\"")
                    } catch {
                        print("  refused: \"\(sample)\" (\(error.localizedDescription))")
                    }
                }
            }

            let slotName = option("--slot-name") ?? "ULTRAMAX400"
            do {
                try await ptp.setStringProperty(0xD18D, value: slotName)
                print("slot name set to \"\(slotName)\"")
            } catch {
                print("slot name refused: \(error.localizedDescription)")
            }

            print("")
            print("CHECK THE CAMERA: the slot you had selected should now be "
                + "Classic Chrome, colour +4, clarity +3, strong large grain")
            ptp.close()
            return 0
        }

        if command == "usb-writable" {
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let codes = (try? await ptp.supportedPropertyCodes()) ?? []
            var ok: [UInt16] = [], refused = 0
            for code in codes {
                guard let d = try? await ptp.getPropertyDesc(code, name: "?"),
                      !d.isLocked, d.allowed.count > 1,
                      let target = d.allowed.first(where: { $0 != d.current }) else { continue }
                do {
                    try await ptp.setProperty(code, value: target, dataType: d.dataType)
                    try await ptp.setProperty(code, value: d.current, dataType: d.dataType)
                    ok.append(code)
                    let nm = fujiName(code) ?? "?"
                    print(String(format: "WRITABLE 0x%04X %@ (%d options)", code, nm, d.allowed.count))
                } catch { refused += 1 }
            }
            print("writable: \(ok.count)  refused: \(refused)")
            print("codes: " + ok.map { String(format: "0x%04X", $0) }.joined(separator: ","))
            ptp.close()
            return 0
        }

        if command == "usb-maprecipe" {
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let includeNamed = args.contains("--all")
            do {
                let onlyCodes: [UInt16]? = option("--only").map { list in
                    list.split(separator: ",").compactMap { t -> UInt16? in
                        let t = t.trimmingCharacters(in: .whitespaces)
                        return t.hasPrefix("0x") ? UInt16(t.dropFirst(2), radix: 16) : UInt16(t)
                    }
                }
                try await ptp.mapUnnamedRecipe(includeNamed: includeNamed, only: onlyCodes) { m in
                    let label = fujiName(m.code).map { " (\($0))" } ?? ""
                    if m.changes.isEmpty {
                        print(String(format: "0x%04X%@  %ld->%ld  : no metadata change",
                                     m.code, label, m.from, m.to))
                    } else {
                        print(String(format: "0x%04X%@  %ld->%ld", m.code, label, m.from, m.to))
                        for c in m.changes { print("        \(c)") }
                    }
                }
            } catch {
                print("map failed: \(error.localizedDescription)")
            }
            ptp.close()
            return 0
        }

        if command == "usb-capture" {
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            do {
                let started = Date()
                let bytes = try await ptp.captureAndFetch()
                let out = option("--out") ?? "/Users/junsu/FujiKit/capture.raf"
                try bytes.write(to: URL(fileURLWithPath: out))
                print(String(format: "captured %d bytes in %.1fs -> %@",
                             bytes.count, Date().timeIntervalSince(started), out))
            } catch {
                print("capture failed: \(error.localizedDescription)")
            }
            ptp.close()
            return 0
        }

        if command == "usb-snapshot" {
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let codes = (try? await ptp.supportedPropertyCodes()) ?? []
            var lines: [String] = []
            for code in codes {
                if let v = try? await ptp.getProperty(code) {
                    lines.append(String(format: "0x%04X=%ld", code, v))
                }
            }
            let out = option("--out") ?? "/Users/junsu/FujiKit/snapshot.txt"
            try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
            print("snapshot: \(lines.count) properties -> \(out)")
            ptp.close()
            return 0
        }

        if command == "usb-unknowns" {
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let codes = (try? await ptp.supportedPropertyCodes()) ?? []
            let unnamed = codes.filter { fujiPropertyNames[$0] == nil }
            print("unnamed properties: \(unnamed.count)")
            for code in unnamed {
                do {
                    let d = try await ptp.getPropertyDesc(code, name: "?")
                    let list = d.allowed.count <= 40
                        ? d.allowed.map(String.init).joined(separator: ",")
                        : "\(d.allowed.count) values [\(d.allowed.first ?? 0)…\(d.allowed.last ?? 0)]"
                    print(String(format: "  0x%04X type=%d current=%ld  allowed: %@",
                                 code, Int(d.dataType), d.current, list))
                } catch {
                    print(String(format: "  0x%04X — %@", code, error.localizedDescription))
                }
            }
            ptp.close()
            return 0
        }

        if command == "usb-setcap" {
            // Set one property, shoot, and dump the frame's full Fuji metadata.
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let codeStr = option("--code") ?? "0xD01C"
            let code = codeStr.hasPrefix("0x") ? UInt16(codeStr.dropFirst(2), radix: 16)! : UInt16(codeStr)!
            let value = Int64(option("--value") ?? "0") ?? 0
            let desc = try await ptp.getPropertyDesc(code, name: "?")
            try await ptp.setProperty(code, value: value, dataType: desc.dataType)
            try await Task.sleep(nanoseconds: 1_500_000_000)
            let back = try await ptp.getProperty(code, dataType: desc.dataType)
            print("set \(value) -> readback \(back)")
            let data = try await ptp.captureAndFetch()
            let out = option("--out") ?? "/Users/junsu/FujiKit/probe.raf"
            try data.write(to: URL(fileURLWithPath: out))
            print("captured \(data.count) bytes -> \(out)")
            try? await ptp.setProperty(code, value: desc.current, dataType: desc.dataType)
            ptp.close()
            return 0
        }

        if command == "usb-d185test" {
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            // Read D185 as the camera hands it out right now.
            let blob: Data
            do {
                blob = try await ptp.getRawProperty(0xD185)
            } catch {
                print("cannot read D185: \(error.localizedDescription)")
                ptp.close(); return 0
            }
            print("D185 size: \(blob.count) bytes")
            guard blob.count >= 2 else { print("too short"); ptp.close(); return 0 }
            let numParams = UInt16(blob[0]) | (UInt16(blob[1]) << 8)
            let offset = blob.count - Int(numParams) * 4
            print("numParams=\(numParams)  params start at offset \(offset)")
            func paramAt(_ index: Int) -> Int32 {
                let base = offset + index * 4
                var value: UInt32 = 0
                for byte in 0..<4 { value |= UInt32(blob[base + byte]) << (byte * 8) }
                return Int32(bitPattern: value)
            }
            let filmIdx = 8
            let originalFilm = paramAt(filmIdx)
            print("current D185 FilmSimulation (idx 8) = \(originalFilm)")

            // Point at C7 and record what the slot holds right now.
            _ = try? await ptp.setProperty(0xD18C, value: 7, dataType: 4)
            let slotFilmBefore = (try? await ptp.getProperty(0xD192, dataType: 4)) ?? -1
            print("C7 slot D192 before = \(slotFilmBefore)")

            // Patch FilmSimulation to 20 (REALA ACE) — distinct from anything else it might be.
            var patched = Array(blob)
            let target: Int32 = 20
            let base = offset + filmIdx * 4
            for byte in 0..<4 {
                patched[base + byte] = UInt8((UInt32(bitPattern: target) >> (byte * 8)) & 0xFF)
            }
            do {
                try await ptp.setRawProperty(0xD185, data: Data(patched))
                print("D185 patched write accepted")
            } catch {
                print("D185 write failed: \(error.localizedDescription)")
                ptp.close(); return 0
            }

            // Re-point cursor to C7 and read slot again.
            _ = try? await ptp.setProperty(0xD18C, value: 7, dataType: 4)
            let slotFilmAfter = (try? await ptp.getProperty(0xD192, dataType: 4)) ?? -1
            print("C7 slot D192 after  = \(slotFilmAfter)")

            // Also re-read D185 to see whether the change stuck there.
            let after = try? await ptp.getRawProperty(0xD185)
            if let after, after.count == blob.count {
                var v: UInt32 = 0
                for b in 0..<4 { v |= UInt32(after[base + b]) << (b * 8) }
                print("D185 FilmSimulation after write = \(Int32(bitPattern: v))")
            }

            // Verdict
            if slotFilmAfter == 20 {
                print("VERDICT: D185 blob write updated the stored slot")
            } else if slotFilmAfter == slotFilmBefore {
                print("VERDICT: D185 write did NOT touch the stored slot (probably a live/conversion state)")
            } else {
                print("VERDICT: slot changed but not to the value we asked for (\(slotFilmAfter))")
            }
            ptp.close()
            return 0
        }

        if command == "usb-modetest" {
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let codes = (try? await ptp.supportedPropertyCodes()) ?? []
            print("advertised properties: \(codes.count)")
            // The three questions this mode has to answer.
            let liveFilm: UInt16 = 0xD001
            let slotCursor: UInt16 = 0xD18C
            let slotFilm: UInt16 = 0xD192
            func reachable(_ code: UInt16, _ label: String) async {
                do {
                    let v = try await ptp.getProperty(code, dataType: fujiSDKPropertyTypes[code])
                    let listed = codes.contains(code) ? "listed" : "not listed"
                    print(String(format: "  0x%04X %@ = %ld (%@)", code, label, v, listed))
                } catch {
                    print(String(format: "  0x%04X %@ (err: %@)", code, label, error.localizedDescription))
                }
            }
            await reachable(liveFilm, "live film simulation")
            await reachable(slotCursor, "slot cursor")
            // Point the cursor at C1 first so the read has something to compare to.
            _ = try? await ptp.setProperty(slotCursor, value: 1, dataType: 4)
            await reachable(slotFilm, "slot film simulation")
            ptp.close()
            return 0
        }

        if command == "usb-probe" {
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let codeStr = option("--code") ?? "0xD001"
            let code = codeStr.hasPrefix("0x")
                ? UInt16(codeStr.dropFirst(2), radix: 16) ?? 0xD001
                : UInt16(codeStr) ?? 0xD001
            let limit = Int(option("--limit") ?? "") ?? 12
            print("probing 0x\(String(code, radix:16)) \(fujiName(code) ?? "?") — shooting a frame per value")
            do {
                try await ptp.probeValues(code: code, limit: limit) { value, changes in
                    if changes.isEmpty {
                        print("  \(value): (no metadata change)")
                    } else {
                        print("  \(value): \(changes.joined(separator: " | "))")
                    }
                }
            } catch {
                print("probe failed: \(error.localizedDescription)")
            }
            ptp.close()
            return 0
        }

        if command == "usb-values" {
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let codes = (try? await ptp.supportedPropertyCodes()) ?? []
            for code in codes {
                guard let d = try? await ptp.getPropertyDesc(code, name: fujiName(code) ?? "?") else { continue }
                guard d.allowed.count > 1 else { continue }
                let name = fujiName(code) ?? "?"
                print(String(format: "0x%04X %@ type=%d current=%ld", code, name, Int(d.dataType), d.current))
                let shown = d.allowed.map { v -> String in
                    if let label = FujiPropertyValues.label(code: code, value: v) {
                        return "\(v)=\(label)"
                    }
                    return String(v)
                }
                print("   values: \(shown.joined(separator: ", "))")
            }
            ptp.close()
            return 0
        }

        if command == "usb-survey" {
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let codes = (try? await ptp.supportedPropertyCodes()) ?? []
            print("supported device properties: \(codes.count)")
            var writable = 0, locked = 0
            for code in codes {
                let name = fujiName(code) ?? "?"
                do {
                    let d = try await ptp.getPropertyDesc(code, name: name)
                    let flag = d.isLocked ? "LOCKED" : (d.allowed.count > 1 ? "SET(\(d.allowed.count))" : "GET")
                    if !d.isLocked && d.allowed.count > 1 { writable += 1 }
                    if d.isLocked { locked += 1 }
                    print(String(format: "  0x%04X %-26@ = %-12ld %@", code, name, d.current, flag))
                } catch {
                    print(String(format: "  0x%04X %-26@   (err %@)", code, name, error.localizedDescription))
                }
            }
            print("writable now: \(writable)  locked: \(locked)  total: \(codes.count)")
            ptp.close()
            return 0
        }

        if command == "usb-setprop" {
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let codeStr = option("--code") ?? "0xD001"
            let code = codeStr.hasPrefix("0x")
                ? UInt16(codeStr.dropFirst(2), radix: 16) ?? 0xD001
                : UInt16(codeStr) ?? 0xD001
            do {
                let before = try await ptp.getPropertyDesc(code, name: "prop")
                print(String(format: "current = %ld  type=%d  %@", before.current, Int(before.dataType),
                             before.isLocked ? "[LOCKED]" : "allowed: \(before.allowed.prefix(20))"))
                if before.isLocked { print("locked to a physical dial; not writable now"); ptp.close(); return 0 }
                let target = Int64(option("--value") ?? "") ?? before.allowed.first { $0 != before.current } ?? before.current
                try await ptp.setProperty(code, value: target, dataType: before.dataType)
                let after = try await ptp.getProperty(code, dataType: before.dataType)
                print(String(format: "set %ld -> readback %ld : %@", target, after, after == target ? "PASS" : "FAIL"))
                try await ptp.setProperty(code, value: before.current, dataType: before.dataType)
                let restored = try await ptp.getProperty(code, dataType: before.dataType)
                print(String(format: "restore -> %ld %@", restored, restored == before.current ? "(ok)" : "(FAILED)"))
            } catch {
                print("failed: \(error.localizedDescription)")
            }
            ptp.close()
            return 0
        }

        if command == "usb-settings" {
            // Settings need only an open session, not the card — tether mode
            // exposes the properties but hides the files.
            try await ptp.open(cameras[0])
            try? await Task.sleep(nanoseconds: 1_500_000_000)

            let props: [(UInt16, String)] = [
                (FujiPTPCode.exposureIndex, "ISO"),
                (FujiPTPCode.exposureTime, "ShutterSpeed"),
                (FujiPTPCode.fNumber, "Aperture"),
                (FujiPTPCode.filmSimulation, "FilmSimulation"),
                (FujiPTPCode.whiteBalance, "WhiteBalance"),
                (FujiPTPCode.exposureBiasCompensation, "ExposureComp"),
                (FujiPTPCode.dRangeMode, "DynamicRange"),
                (FujiPTPCode.noiseReduction, "NoiseReduction"),
            ]
            for (code, name) in props {
                do {
                    let d = try await ptp.getPropertyDesc(code, name: name)
                    let lock = d.isLocked ? " [LOCKED]" : ""
                    let allowed = d.allowed.count > 8
                        ? "\(d.allowed.count) options"
                        : d.allowed.map(String.init).joined(separator: ",")
                    print(String(format: "  0x%04X %@ = %ld  type=%d%@  allowed: %@",
                                 code, name, d.current, Int(d.dataType), lock, allowed))
                } catch {
                    print(String(format: "  0x%04X %@ — %@", code, name, error.localizedDescription))
                }
            }
            ptp.close()
            return 0
        }

        // Fujifilm bodies can present more than one ImageCaptureCore device
        // (the named camera plus an unnamed storage entry), and only one of
        // them exposes the card. Try each and keep the first with contents.
        var files: [FujiPTPFile] = []
        var camera = cameras[0]
        for candidate in cameras {
            print("opening \(candidate.describeLine)…")
            do {
                try await ptp.open(candidate)
                try? await ptp.waitForContents(timeout: 15)
                print("session: \(ptp.describeSession())")
                let found = ptp.files()
                if !found.isEmpty {
                    files = found
                    camera = candidate
                    break
                }
                ptp.close()
            } catch {
                print("  could not open: \(error.localizedDescription)")
            }
        }
        guard !files.isEmpty else {
            print("no files exposed by any device — set the camera's CONNECTION MODE "
                  + "to USB CARD READER (tether and raw-conversion modes hide the card)")
            ptp.close()
            return 1
        }
        print("using \(camera.describeLine) — files on card: \(files.count)")
        for file in files.suffix(10) {
            print("  \(file.name)  \(file.sizeText)\(file.isRaw ? "  RAW" : "")")
        }

        if command == "usb-get" {
            let directory = URL(fileURLWithPath: "/Users/junsu/FujiKit/downloads")
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let wanted: [FujiPTPFile]
            if let name = option("--name") {
                wanted = files.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            } else {
                wanted = Array(files.suffix(Int(option("--count") ?? "") ?? 1))
            }
            guard !wanted.isEmpty else {
                print("no matching file")
                ptp.close()
                return 1
            }
            for file in wanted {
                let started = Date()
                let url = try await ptp.download(file, to: directory)
                let seconds = Date().timeIntervalSince(started)
                let rate = Double(file.size) / max(seconds, 0.001) / 1_000_000
                print(String(format: "  -> %@  %.1fs  %.1f MB/s", url.path, seconds, rate))
            }
        }
        ptp.close()
        return 0
    } catch {
        print("failed: \(error.localizedDescription)")
        ptp.close()
        return 1
    }
}

do {
    guard commands.contains(command) else {
        usage()
        exit(2)
    }

    if command.hasPrefix("usb-") {
        exit(await runUSB(command))
    }

    if command == "wifi-discover" {
        // No Bluetooth needed: this only listens on the WiFi the Mac is already
        // joined to, so scanning first would waste ten seconds and fail when the
        // camera has switched off BLE to run its access point.
        let discovery = FujiWiFiDiscovery()
        discovery.onLog = { print("  \($0)") }
        print("waiting for the camera to announce itself…")
        do {
            let found = try await discovery.waitForCamera(timeout: 120)
            print("camera: \(found.cameraModel.isEmpty ? "?" : found.cameraModel)")
            print("  ip: \(found.cameraIP)")
            print("  expects client name: \(found.clientName)")
            print("  announced on port: \(found.arrivedOn)")
        } catch {
            print("discovery failed: \(error.localizedDescription)")
        }
        exit(0)
    }

    if command == "usb-banktest" {
        // Does selecting a custom bank and then writing a picture setting store
        // that setting in the bank, or does it only change the live state?
        // Everything a recipe app promises rests on the answer, and nothing
        // documents it. Writes are confined to the bank given by --bank.
        exit(await runUSB("usb-banktest"))
    }

    if command == "netcheck" {
        // Control experiment. Run this on a network known to have other devices
        // on it: if the discovery finds nothing there either, the problem is
        // this tool or its Local Network permission, not the camera.
        print("interface en0 = \(FujiWirelessMonitor.localAddress() ?? "no address")")

        // Raw BSD sockets do not make macOS ask for Local Network access — it
        // simply denies them, which is why every probe came back empty and the
        // ARP table read as blank. Network.framework is the path that raises
        // the prompt, so go through it once to get the permission granted.
        let gateway = (FujiWirelessMonitor.localAddress() ?? "192.168.0.1")
            .split(separator: ".").dropLast().joined(separator: ".") + ".1"
        print("asking for Local Network access by connecting to \(gateway):80")
        let connection = NWConnection(
            host: NWEndpoint.Host(gateway),
            port: 80,
            using: .tcp)
        let permission = DispatchSemaphore(value: 0)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                print("  reached \(gateway) — Local Network access is granted")
                permission.signal()
            case .failed(let error):
                print("  connection failed: \(error)")
                permission.signal()
            case .waiting(let error):
                print("  waiting: \(error) — answer the permission prompt if one appeared")
            default:
                break
            }
        }
        connection.start(queue: .global())
        _ = permission.wait(timeout: .now() + 20)
        connection.cancel()

        let hosts = FujiWirelessMonitor.liveHosts()
        if hosts.isEmpty {
            print("no hosts answered — on a normal network this means the probes "
                + "never left, so Local Network access is the thing to check")
        } else {
            print("hosts that answered (\(hosts.count)):")
            hosts.forEach { print("  \($0.ip) [\($0.mac)]") }
        }
        exit(0)
    }

    if command == "wifi-join" {
        // No Bluetooth: for when the camera's AP is already up (its screen says
        // waiting for connection) but BLE has gone quiet — the camera stops
        // advertising while it runs the access point.
        let ssid = option("--ssid") ?? "FUJIFILM-GFX100RF-41E2"
        let pass = option("--pass") ?? "VyE+OAEyfdQDy5s+h7DJ"
        print("skipping BLE — joining \(ssid) directly")
        runXAppValidation(ssid: ssid, passphrase: pass)
        exit(0)
    }

    let cameras = try await client.scan(timeout: scanSeconds)
    guard let camera = client.bestCandidate(from: cameras) else {
        print("no Fujifilm camera found — is the camera's Bluetooth on?")
        exit(1)
    }
    print("selected: \(camera.describeLine)")
    // Persisting this is what lets the app skip the scan next launch.
    print("identifier: \(camera.id.uuidString)")

    if command == "scan" { exit(0) }

    if command == "pair" {
        print(">>> put the camera in PAIRING REGISTRATION and confirm the passkey on both devices")
    }

    try await client.connect(camera)
    try await client.performHandshake(clientName: clientName)
    print("handshake complete — camera should list \"\(clientName)\"")
    try await Task.sleep(nanoseconds: 2_000_000_000)  // let the camera settle

    switch command {
    case "wifi":
        let info = try await client.startCameraWiFi(opcode: wifiOpcode)
        print("SSID: \(info.ssid)")
        print("passphrase: \(info.passphrase ?? "(none reported)")")
        print("hidden network: \(info.isHidden)")
        // Stay connected over Bluetooth while the caller joins the access
        // point. Exiting here drops the BLE link, and the camera reads that as
        // the client having gone away — it takes the access point back down
        // before there is time to join it.
        if let hold = Double(option("--hold") ?? "") {
            print("holding the Bluetooth link for \(Int(hold))s")
            try await Task.sleep(nanoseconds: UInt64(hold * 1_000_000_000))
            print("hold over")
        }
    case "wifi-connect":
        let info = try await client.startCameraWiFi()
        print("SSID: \(info.ssid)")
        print("passphrase: \(info.passphrase ?? "(none reported)")")
        runXAppValidation(ssid: info.ssid, passphrase: info.passphrase)
    case "wifi-sweep":
        // Every opcode over one Bluetooth session. Reconnecting per opcode cost
        // a minute each time — scan, connect, twelve subscriptions, geotag —
        // and made the camera unfindable in between, because it stops
        // advertising while its access point is up.
        let opcodes: [[UInt8]] = (option("--opcodes") ?? "0100,0200,0300,0400,0500,0600,0700,0800")
            .split(separator: ",")
            .map { text in
                var bytes: [UInt8] = []
                var index = text.startIndex
                while index < text.endIndex,
                      let next = text.index(index, offsetBy: 2, limitedBy: text.endIndex) {
                    bytes.append(UInt8(text[index..<next], radix: 16) ?? 0)
                    index = next
                }
                return bytes
            }
            .filter { !$0.isEmpty }

        let homeSSID = option("--home") ?? "Junsu5G"
        let interestingPorts: [UInt16] = [80, 443, 554, 5000, 8000, 8080, 8443, 9000,
                                          15740, 51540, 51541, 51542, 51550, 51552,
                                          51560, 51562, 55740, 55741, 55742, 55743]
        var verdicts: [String] = []
        // Printed the moment each opcode is decided. Collecting them for a
        // final summary alone loses everything if the run dies part-way, which
        // is exactly when the record matters most.
        func record(_ line: String) {
            verdicts.append(line)
            print("VERDICT \(line)")
        }

        func run(_ tool: String, _ arguments: [String]) {
            let process = Process()
            process.launchPath = tool
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }

        for opcode in opcodes {
            let name = opcode.map { String(format: "%02x", $0) }.joined()
            print("\n=========== opcode \(name) ===========")

            let info: FujiBLEClient.CameraWiFi
            do {
                info = try await client.startCameraWiFi(opcode: opcode)
            } catch {
                record("opcode \(name): no access point — \(error.localizedDescription)")
                print("  \(error.localizedDescription)")
                continue
            }
            print("  access point up: \(info.ssid)")

            guard let pass = info.passphrase else {
                record("opcode \(name): access point up but no passphrase given")
                continue
            }
            run("/usr/sbin/networksetup", ["-setairportnetwork", "en0", info.ssid, pass])

            // Wait for an address, then confirm by the gateway's MAC that this
            // is the camera and not the house router — they share the subnet.
            var address: String?
            var joined: String?
            for _ in 0..<25 {
                joined = currentSSID()
                address = FujiWirelessMonitor.localAddress()
                if joined == info.ssid, address != nil { break }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            FujiWirelessMonitor.sendProbe(to: "192.168.0.1", interface: "en0")
            let gateway = arpEntry(for: "192.168.0.1", on: "en0")
            print("  joined: ssid=\(joined ?? "none") en0=\(address ?? "none") "
                + "gateway=\(gateway ?? "unresolved")")

            // Deliberately no gate here. Three different "are we really on the
            // camera" tests — ARP, CoreWLAN's SSID, ipconfig's SSID — each
            // wrongly reported failure on a link that was in fact up, and each
            // time the scan was skipped for nothing. The context is recorded
            // with the result instead, so a scan that found nothing can be
            // judged on what network it actually ran on.
            var context = "ssid=\(joined ?? "?") ip=\(address ?? "none") gw=\(gateway ?? "?")"
            guard address != nil else {
                record("opcode \(name): access point up but en0 had no address (\(context))")
                run("/usr/sbin/networksetup", ["-setairportnetwork", "en0", homeSSID])
                continue
            }

            // Find out who is actually on this network before assuming the
            // camera answers at 192.168.0.1.
            let hosts = FujiWirelessMonitor.liveHosts()
            print("  live hosts: " + (hosts.isEmpty ? "none answered ARP"
                : hosts.map { "\($0.ip) [\($0.mac)]" }.joined(separator: ", ")))
            let target = hosts.first(where: { $0.ip == "192.168.0.1" })?.ip
                ?? hosts.first?.ip ?? "192.168.0.1"
            if target != "192.168.0.1" { print("  scanning \(target) instead of 192.168.0.1") }

            print("  scanning the ports worth knowing about")
            let early = FujiWirelessMonitor.scan(host: target, ports: interestingPorts)
            print("  first pass: \(early.isEmpty ? "nothing answered" : early.map(String.init).joined(separator: ", "))")

            // The full sweep takes minutes and the camera's access point does
            // not last that long. Scanning past the point where it drops turns
            // "we lost the network" into a silent "nothing was open", so the
            // scan is bounded and checks the link is still there as it goes.
            print("  scanning the rest, while the access point lasts")
            let rest = (UInt16(1)...UInt16(65535)).filter { !interestingPorts.contains($0) }
            var found: [UInt16] = []
            var scanned = 0
            var lostLink = false
            let block = 3000
            for start in stride(from: 0, to: rest.count, by: block) {
                // Stop if the address goes away — that is the one signal that
                // has never lied about the link being gone.
                guard FujiWirelessMonitor.localAddress() != nil else {
                    lostLink = true
                    break
                }
                let chunk = Array(rest[start..<min(start + block, rest.count)])
                found += FujiWirelessMonitor.scan(host: target, ports: chunk)
                scanned += chunk.count
                print("    … \(scanned + interestingPorts.count)/65535, open so far: "
                      + (found.isEmpty && early.isEmpty ? "none" : (early + found).sorted().map(String.init).joined(separator: ", ")))
            }
            let all = (early + found).sorted()
            let coverage = "\(scanned + interestingPorts.count)/65535 scanned"
            let note = lostLink ? ", ACCESS POINT DROPPED PART-WAY — the unscanned ports are unknown" : ""
            record("opcode \(name): \(context), \(coverage)\(note), OPEN = "
                          + (all.isEmpty ? "none" : all.map(String.init).joined(separator: ", ")))

            run("/usr/sbin/networksetup", ["-setairportnetwork", "en0", homeSSID])
            // Give the camera time to drop the access point before the next one.
            try? await Task.sleep(nanoseconds: 15_000_000_000)
        }

        print("\n================ VERDICTS ================")
        verdicts.forEach { print($0) }
        print("==========================================")
        print("SWEEP COMPLETE")
    case "wifi-slots":
        // The camera's address depends on whether it raises its own access
        // point or joins one already there, and which of those the tethering
        // mode does is not established — so both are reachable from here.
        let slotHost = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "192.168.0.1"
        let slotInterface = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : "en0"
        runWirelessSlots(host: slotHost, interface: slotInterface)
    case "wifi-monitor":
        // Listeners go up BEFORE the access point is asked for: the camera only
        // holds it open for a few seconds, and a join that takes seven seconds
        // was missing the whole window.
        let monitor = FujiWirelessMonitor()
        monitor.onLog = { print($0) }
        monitor.start()

        let info = try await client.startCameraWiFi()
        print("SSID: \(info.ssid)")
        print("passphrase: \(info.passphrase ?? "(none reported)")")

        // Join on its own thread so the watch loop keeps recording throughout.
        if let pass = info.passphrase {
            let ssid = info.ssid
            Thread.detachNewThread {
                let join = Process()
                join.launchPath = "/usr/sbin/networksetup"
                join.arguments = ["-setairportnetwork", "en0", ssid, pass]
                try? join.run(); join.waitUntilExit()
                print("  networksetup join finished (status \(join.terminationStatus))")
            }
        }

        let opened = monitor.run(seconds: listenSeconds)
        print(opened ? "PTP port opened — starting session" : "PTP port never opened")
        print("channels heard from: \(Set(monitor.sightings.map(\.channel)).sorted())")
        if opened {
            let session = FujiXAppSession()
            session.onLog = { print("  \($0)") }
            defer { session.close() }
            do {
                try session.connect()
                let camName = try session.initHandshake(deviceName: clientName)
                print("camera answered as \"\(camName)\"")
                try session.openSession()
                let summary = try session.xappSetup()
                print("camera state: \(summary.cameraState)")
                if let count = summary.objectCount { print("importable objects: \(count)") }
                if let handle = summary.handles.first {
                    let thumb = try session.getThumb(handle)
                    let out = "/Users/junsu/Desktop/fuji-wifi-thumb.jpg"
                    try thumb.write(to: URL(fileURLWithPath: out))
                    print("thumbnail pulled over WiFi → \(out) (\(thumb.count) bytes)")
                }
            } catch {
                print("session failed: \(error.localizedDescription)")
            }
        }
        monitor.stop()
    case "focus":
        try await client.focus()
        print("focus held")
        try await Task.sleep(nanoseconds: 1_500_000_000)
        try await client.releaseShutter()
        print("focus released")
    case "listen":
        print("listening \(Int(listenSeconds))s — every notification the camera sends will be logged")
        try await Task.sleep(nanoseconds: UInt64(listenSeconds * 1_000_000_000))
        print("listen window over")
    case "dump":
        let entries = await client.dumpReadable()
        print("readable characteristics: \(entries.count)")
        var lastService: CBUUID?
        for entry in entries {
            if entry.service != lastService {
                print("\nsvc \(entry.service)")
                lastService = entry.service
            }
            let ascii = String(entry.value.map { (32..<127).contains($0) ? Character(UnicodeScalar($0)) : "." })
            print("  \(entry.characteristic)")
            print("    hex   \(entry.value.map { String(format: "%02x", $0) }.joined())")
            print("    ascii \(ascii)")
        }
    case "interval":
        print("interval: \(frameCount) frames, \(frameSpacing)s apart")
        try await client.shootInterval(count: frameCount, seconds: frameSpacing) { frame in
            print("  frame \(frame)/\(frameCount)")
        }
        print("interval complete")
    default:
        try await client.fireShutter()
    }

    try await Task.sleep(nanoseconds: 1_000_000_000)
    client.disconnect()
    print("done.")
    exit(0)
} catch {
    print("failed: \(error.localizedDescription)")
    exit(1)
}


// MARK: - FUJIFILM SDK probe (WIRELESS-TETHER-SDK WT-01/WT-02)

/// Loads the vendor SDK, finds the camera over wireless tether (or USB), and
/// reports what can be controlled — optionally writing one exposure value,
/// saving liveview frames, and taking one picture.
func runXSDKProbe() -> Int32 {
    func flag(_ name: String) -> Bool { CommandLine.arguments.contains(name) }
    func say(_ s: String) { print(s); fflush(stdout) }
    do {
        let dir = try FujiXSDK.load(dir: option("--dir"))
        say("SDK loaded from \(dir)")
        defer { FujiXSDK.shutdown() }
        let iface: FujiXSDK.Interface = flag("--usb") ? .usb : (option("--ip").map { .wifiIP($0) } ?? .wifiLocal)
        let t0 = Date()
        let count = try FujiXSDK.detect(iface)
        say(String(format: "detect %@ → %d camera(s) in %.1f s", "\(iface)", count, Date().timeIntervalSince(t0)))
        if flag("--load-only") || count == 0 {
            if count == 0 {
                say("no camera — CONNECTION MODE must be WIRELESS TETHER SHOOTING FIXED and the lamp blinking orange;")
                say("if this Mac and the camera share a hotspot, try --ip with the address the camera shows")
            }
            return flag("--load-only") ? 0 : 2
        }
        let cam = XSDKCamera()
        let info = try cam.open()
        say("opened: \(info.product) fw \(info.firmware) via \(info.framework) name \"\(info.deviceName)\"")
        defer { cam.close() }

        func report<T>(_ name: String, cap: () throws -> [Int], cur: () throws -> Int, label: (Int) -> String) -> T? {
            let c = (try? cap()) ?? []
            let v = try? cur()
            say("\(name): now \(v.map(label) ?? "unreadable") — \(c.count) value(s) offered\(c.isEmpty ? "" : ": " + c.prefix(40).map(label).joined(separator: " "))")
            return nil
        }
        let _: Int? = report("AE mode", cap: cam.capAEMode, cur: cam.aeMode, label: XSDKValues.aeModeLabel)
        let _: Int? = report("shutter", cap: cam.capShutter, cur: cam.shutter, label: XSDKValues.shutterLabel)
        let _: Int? = report("ISO", cap: cam.capISO, cur: cam.iso, label: XSDKValues.isoLabel)
        let _: Int? = report("aperture", cap: cam.capAperture, cur: cam.aperture, label: XSDKValues.apertureLabel)
        let _: Int? = report("EV", cap: cam.capEV, cur: cam.ev, label: XSDKValues.evLabel)

        func write(_ name: String, _ opt: String, set: (Int) throws -> Void, get: () throws -> Int, label: (Int) -> String) {
            guard let raw = option(opt), let v = Int(raw) else { return }
            do {
                let before = try? get()
                try set(v)
                let after = try? get()
                say("\(name): \(before.map(label) ?? "?") → wrote \(label(v)) → now \(after.map(label) ?? "?") \(after == v ? "OK" : "DID NOT TAKE")")
            } catch { say("\(name): write \(label(v)) refused — \(error.localizedDescription)") }
        }
        write("EV", "--set-ev", set: cam.setEV, get: cam.ev, label: XSDKValues.evLabel)
        write("shutter", "--set-shutter", set: cam.setShutter, get: cam.shutter, label: XSDKValues.shutterLabel)
        write("ISO", "--set-iso", set: cam.setISO, get: cam.iso, label: XSDKValues.isoLabel)
        write("aperture", "--set-f", set: cam.setAperture, get: cam.aperture, label: XSDKValues.apertureLabel)

        let out = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/FujiTether")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        if let n = option("--liveview").flatMap(Int.init), n > 0 {
            try cam.startLiveView()
            let start = Date(); var got = 0, bytes = 0, empty = 0
            while got < n, Date().timeIntervalSince(start) < 20 {
                if let img = try cam.nextImage() {
                    if img.kind == .live {
                        got += 1; bytes += img.data.count
                        if got <= 3 { try? img.data.write(to: out.appendingPathComponent(String(format: "lv-%03d.jpg", got))) }
                    }
                } else { empty += 1; usleep(10_000) }
            }
            let secs = Date().timeIntervalSince(start)
            say(String(format: "liveview: %d frame(s) in %.1f s (%.1f fps, avg %d B); first frames saved to %@", got, secs, Double(got) / max(secs, 0.001), got > 0 ? bytes / got : 0, out.path))
            try? cam.stopLiveView()
        }
        if flag("--shoot") {
            let af = try cam.release()
            say("release: done (AF status \(af)) — waiting up to 30 s for the file(s)")
            let start = Date(); var saved = 0
            while Date().timeIntervalSince(start) < 30 {
                if let img = try cam.nextImage() {
                    if img.kind == .live { continue }
                    let name = img.name.isEmpty ? "shot-\(Int(Date().timeIntervalSince1970)).\(img.kind.fileExtension)" : img.name
                    try img.data.write(to: out.appendingPathComponent(name))
                    saved += 1
                    say("received \(img.kind) \(img.data.count) B → \(out.appendingPathComponent(name).path)")
                } else if saved > 0 { break } else { usleep(100_000) }
            }
            if saved == 0 { say("no file arrived in 30 s") }
        }
        return 0
    } catch {
        print("xsdk-probe failed: \(error.localizedDescription)")
        return 1
    }
}
