import AppKit
import Foundation
import FujiPTP

func flagGiven(_ name: String) -> Bool { CommandLine.arguments.contains(name) }
import FujiXSDK

// The FUJIFILM SDK from a terminal: load it, find a camera, read and set
// exposure, count liveview frames, take a picture.

let args = Array(CommandLine.arguments.dropFirst())

func option(_ name: String) -> String? {
    guard let idx = args.firstIndex(of: name), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

guard args.first == "xsdk-probe" else {
    print("usage: fuji-cli xsdk-probe [--dir D] [--ip A | --usb] [--load-only] [--set-ev N] [--set-shutter N] [--set-iso N] [--set-f N] [--liveview N] [--shoot]")
    exit(2)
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
        // USB goes through ImageCaptureCore, whose device list fills on the
        // main run loop: the first detect starts it, the next one reads it.
        if flag("--usb") {
            _ = try? FujiXSDK.detect(iface)
            RunLoop.main.run(until: Date().addingTimeInterval(3))
        }
        let count = try FujiXSDK.detect(iface)
        say(String(format: "detect %@ → %d camera(s) in %.1f s", "\(iface)", count, Date().timeIntervalSince(t0)))
        if flag("--load-only") || count == 0 {
            if count == 0 {
                say(flag("--usb") ? "no camera — CONNECTION MODE must be USB TETHER SHOOTING AUTO, with the cable in"
                                  : "no camera — CONNECTION MODE must be WIRELESS TETHER SHOOTING FIXED and the lamp blinking orange;")
                if !flag("--usb") { say("if this Mac and the camera share a hotspot, try --ip with the address the camera shows") }
            }
            return flag("--load-only") ? 0 : 2
        }
        let cam = XSDKCamera()
        let info = try cam.open()
        if flag("--status") {
            print("raw status:", cam.rawStatus())
        }
        if let path = option("--script") {
            final class Done: @unchecked Sendable { var flag = false }
            let done = Done()
            let worker = Thread { runScript(cam, path: path); done.flag = true }
            worker.stackSize = 8 << 20
            worker.start()
            while !done.flag { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            return 0
        }
        if flag("--selftest") {
            // As in the app: calls on a thread of their own, the main run loop
            // free, because USB answers arrive through it.
            final class Done: @unchecked Sendable { var flag = false }
            let done = Done()
            let folder = option("--out") ?? NSTemporaryDirectory()
            let worker = Thread {
                do { try selfTest(cam, folder: folder) } catch { print("selftest: \(error.localizedDescription)") }
                done.flag = true
            }
            worker.stackSize = 8 << 20
            worker.start()
            while !done.flag { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            return 0
        }
        if flag("--tools") {
            print("lens:", cam.lensName() ?? "?")
            print("firmware:", cam.firmwareVersion() ?? "?")
            print("release modes:", cam.releaseModes().map { String($0, radix: 16) })
            print("locks:", cam.locks().map(String.init(describing:)) ?? "?")
            print("limiter range:", cam.limiterRange())
            do { print("backup bytes:", try cam.backupSettings().count) } catch { print("backup:", error.localizedDescription) }
        }
        if flag("--controls") {
            for control in XSDKControl.all {
                var value = "-", options = "-"
                do { value = control.label(try control.read(cam)) } catch { value = "ERR \(error.localizedDescription)" }
                do { options = "\(try control.cap(cam).count)" } catch { options = "ERR \(error.localizedDescription)" }
                print("\(control.id): \(value) | options \(options)")
            }
        }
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

exit(runXSDKProbe())

/// The whole app's worth of camera calls against a real camera. Everything
/// written goes back, and a read-only backup is taken first. Never formats,
/// resets, restores or powers off. Takes a few pictures.
func selfTest(_ cam: XSDKCamera, folder: String) throws {
    func say(_ s: String) { print(s); fflush(stdout) }
    let out = URL(fileURLWithPath: folder)
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    if flagGiven("--backup") { try cam.backupSettings().write(to: out.appendingPathComponent("before.fujisettings")) }
    say("priority was \((try? cam.priority()) ?? -1)")
    try cam.setPriority(2)
    try? cam.startLiveView()

    final class Pump: @unchecked Sendable {
        let lock = NSLock()
        var running = true, frames = 0, bytes = 0, files: [(String, Int)] = []
        var stem = "shot"
    }
    let pump = Pump()
    let thread = Thread {
        var n = 0
        while pump.running {
            do {
                guard let info = try cam.peekImage() else { usleep(5_000); continue }
                let data = try cam.readImage(size: info.size)
                pump.lock.lock()
                if info.kind == .live { pump.frames += 1; pump.bytes = data.count }
                else {
                    n += 1
                    pump.files.append((info.kind.fileExtension, data.count))
                    try? data.write(to: out.appendingPathComponent("\(pump.stem)-\(n).\(info.kind.fileExtension)"))
                }
                pump.lock.unlock()
            } catch { usleep(50_000) }
        }
    }
    thread.start()
    sleep(3)
    pump.lock.lock(); say("liveview: \(Double(pump.frames) / 3) fps, \(pump.bytes) bytes"); pump.lock.unlock()

    if let id = option("--only") , id == "none" {} else {
        say("--- controls")
        let before = Dictionary(uniqueKeysWithValues: XSDKControl.all.compactMap { c in (try? c.read(cam)).map { (c.id, $0) } })
        let skip: Set<String> = ["autopower"]
        for c in XSDKControl.all where !skip.contains(c.id) {
            guard let value = try? c.read(cam) else {
                do { _ = try c.read(cam) } catch { say("\(c.id): unreadable \(error.localizedDescription)") }
                continue
            }
            let options: [Int]
            do { options = try c.cap(cam) } catch { say("\(c.id): value \(c.label(value)), no options: \(error.localizedDescription)"); continue }
            guard options.count > 1, let i = options.firstIndex(of: value) ?? Optional(0) else {
                say("\(c.id): \(c.label(value)), \(options.count) option, not writable"); continue
            }
            let other = options[i + 1 < options.count ? i + 1 : i - 1]
            do {
                try cam.whenReady { try c.write(cam, other) }
                let now = try c.read(cam)
                try cam.whenReady { try c.write(cam, value) }
                let back = try c.read(cam)
                say("\(c.id): \(c.label(value)) -> \(c.label(other)) \(now == other ? "ok" : "KEPT \(c.label(now))"), back \(back == value ? "ok" : "NOT RESTORED \(c.label(back))") (\(options.count))")
            } catch { say("\(c.id): \(c.label(value)) -> \(c.label(other)) FAILED \(error.localizedDescription)") }
        }
        var drift = 0
        for c in XSDKControl.all {
            if let was = before[c.id], let now = try? c.read(cam), now != was { say("DRIFT \(c.id): \(c.label(was)) now \(c.label(now))"); drift += 1 }
        }
        say("settings changed after the sweep: \(drift)")
    }

    say("--- focus")
    let focusMode = try? cam.getProp(0x2202)
    do {
        try cam.whenReady { try cam.setProp(0x2201, 1) }
        usleep(400_000)
        let range = cam.focusRange()
        say("MF range \(String(describing: range)), scale \(String(describing: cam.focusScale()))")
        let at = try cam.focusPosition()
        let step = range?.step ?? 4
        try cam.whenReady { try cam.setFocusPosition(at - 20 * step) }
        usleep(500_000)
        say("position \(at) -> \(try cam.focusPosition()), scale \(String(describing: cam.focusScale()))")
        try cam.whenReady { try cam.setFocusPosition(at) }
        usleep(300_000)
        say("back at \(try cam.focusPosition())")
    } catch { say("MF FAILED \(error.localizedDescription)") }
    if let focusMode { try? cam.whenReady { try cam.setProp(0x2201, focusMode) } }
    usleep(400_000)
    do {
        let af = try cam.halfPress(true)
        usleep(300_000)
        _ = try cam.halfPress(false)
        say("AF status \(af), polled \(String(describing: cam.afStatus()))")
    } catch { say("AF FAILED \(error.localizedDescription)") }

    say("--- locks")
    for (name, lock, read) in [("AE", XSDKCamera.Lock.exposure, { (l: XSDKCamera.Locks) in l.exposure }),
                               ("AF", XSDKCamera.Lock.focus, { $0.focus }),
                               ("WB", XSDKCamera.Lock.whiteBalance, { $0.whiteBalance })] {
        do {
            try cam.whenReady { try cam.setLock(lock, on: true) }
            let on = cam.locks().map(read)
            try cam.whenReady { try cam.setLock(lock, on: false) }
            let off = cam.locks().map(read)
            say("\(name) lock: on \(String(describing: on)), off \(String(describing: off))")
        } catch { say("\(name) lock FAILED \(error.localizedDescription)") }
    }

    func files(wait: Double) -> [(String, Int)] {
        let end = Date().addingTimeInterval(wait)
        var last = -1, quiet = Date()
        while Date() < end {
            pump.lock.lock(); let n = pump.files.count; pump.lock.unlock()
            let buffered = (try? cam.bufferedFrames()) ?? 0
            if n != last || buffered > 0 { last = n; quiet = Date() }
            if n > 0, Date().timeIntervalSince(quiet) > 3 { break }
            usleep(100_000)
        }
        pump.lock.lock(); defer { pump.files = []; pump.lock.unlock() }
        return pump.files
    }

    say("--- shot")
    do {
        let t = Date()
        pump.stem = "single"
        let af = try cam.whenReadyValue { try cam.release() }
        let got = files(wait: 60)
        say("release af \(af): \(got.map { "\($0.0) \($0.1 / 1_048_576) MB" }) in \(String(format: "%.1f", Date().timeIntervalSince(t))) s")
    } catch { say("shot FAILED \(error.localizedDescription)") }

    say("--- bulb")
    let ae = try? cam.aeMode(), shutter = try? cam.shutter()
    do {
        try cam.whenReady { try cam.setAEMode(1) }
        usleep(300_000)
        let options = try cam.capShutter()
        say("bulb offered: \(options.contains(-1))")
        try cam.whenReady { try cam.setShutter(-1) }
        usleep(300_000)
        say("shutter reads \(try cam.shutter())")
        pump.stem = "bulb"
        try cam.beginBulb()
        usleep(500_000)
        say("locks during: \(String(describing: cam.locks()))")
        sleep(2)
        try cam.endBulb()
        say("bulb got: \(files(wait: 60).map { "\($0.0) \($0.1 / 1_048_576) MB" })")
    } catch { say("bulb FAILED \(error.localizedDescription)") }
    if let ae { try? cam.whenReady { try cam.setAEMode(ae) } }
    usleep(300_000)
    if let shutter { try? cam.whenReady { try cam.setShutter(shutter) } }
    say("mode back \(String(describing: try? cam.aeMode())), shutter back \(String(describing: try? cam.shutter()))")
    pump.running = false
    usleep(200_000)
    try? cam.stopLiveView()
}

/// Lines of `get id`, `cap id`, `set id <value or label>`, `lock ae|af|wb on|off`,
/// `locks`, `priority n`, `wait ms`, `live on|off`, `shot`, `bulb seconds`, `pos`, `focus n`.
func runScript(_ cam: XSDKCamera, path: String) {
    func say(_ s: String) { print(s); fflush(stdout) }
    final class Pump: @unchecked Sendable { var running = true; var frames = 0; var last = Data(); var files = 0 }
    let pump = Pump()
    Thread {
        while pump.running {
            do {
                guard let info = try cam.peekImage() else { usleep(5_000); continue }
                if info.kind == .live {
                    let data = try cam.readImage(size: info.size)
                    pump.frames += 1
                    pump.last = data
                    continue
                }
                if info.previewSize > 0 { say("  preview \((try? cam.readPreview(size: info.previewSize))?.count ?? -1) bytes") }
                let t = Date()
                let data = try cam.readImage(size: info.size)
                say("  file \(info.kind.fileExtension) \(data.count / 1_048_576) MB in \(String(format: "%.1f", Date().timeIntervalSince(t))) s")
                if let dir = option("--out") {
                    pump.files += 1
                    try? data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("s\(pump.files).\(info.kind.fileExtension)"))
                }
            } catch { usleep(50_000) }
        }
    }.start()
    func control(_ id: String) -> XSDKControl? { (XSDKControl.all + XSDKControl.movieAll).first { $0.id == id } }
    var kept: [String: Int] = [:]
    for line in ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n") {
        let w = line.split(separator: " ", maxSplits: 2).map(String.init)
        guard !w.isEmpty, !w[0].hasPrefix("#") else { continue }
        do {
            switch w[0] {
            case "get":
                let c = control(w[1])!
                let v = try c.read(cam)
                say("\(w[1]) = \(c.label(v)) (\(v))")
            case "cap":
                let c = control(w[1])!
                say("\(w[1]) options \(try c.cap(cam).map { "\(c.label($0))=\($0)" })")
            case "set":
                let c = control(w[1])!
                let options = try c.cap(cam)
                let value = options.first { c.label($0) == w[2] } ?? Int(w[2]) ?? 0
                try cam.whenReady { try c.write(cam, value) }
                say("\(w[1]) -> \(c.label(try c.read(cam)))")
            case "keep":
                for id in w.dropFirst().joined(separator: " ").split(separator: " ").map(String.init) {
                    guard let c = control(id) else { say("no control \(id)"); continue }
                    do { kept[id] = try c.read(cam); say("kept \(id) = \(c.label(kept[id]!))") }
                    catch { say("keep \(id): \(error)") }
                }
            case "putback":
                let ids = w.count > 1 ? w.dropFirst().joined(separator: " ").split(separator: " ").map(String.init) : Array(kept.keys)
                for id in ids {
                    guard let c = control(id), let v = kept[id] else { continue }
                    do { try cam.whenReady { try c.write(cam, v) }; say("put back \(id) = \(c.label(try c.read(cam)))") }
                    catch { say("put back \(id): \(error)") }
                }
            case "lock":
                let lock: XSDKCamera.Lock = w[1] == "ae" ? .exposure : w[1] == "af" ? .focus : .whiteBalance
                try cam.whenReady { try cam.setLock(lock, on: w[2] == "on") }
                say("lock \(w[1]) \(w[2]): \(String(describing: cam.locks()))")
            case "forceshoot":
                // SetForceMode: out of a menu or playback, back to shooting.
                say("force shoot \(cam.forceShoot())")
            case "modeinfo":
                do { say("GetMode \(String(try cam.readMode(), radix: 16))") } catch { say("GetMode: \(error)") }
                say("CapMode \(cam.modes().map { String($0, radix: 16) })")
            case "releasemodes": say("release modes \(cam.releaseModes().map { String($0, radix: 16) })")
            case "rel":
                let mode = Int(w[1].replacingOccurrences(of: "0x", with: ""), radix: 16) ?? 0
                do { say("rel \(w[1]) af \(try cam.releaseRaw(mode))") } catch { say("rel \(w[1]): \(error)") }
            case "recstatus": say("recording \(String(describing: cam.recording()))")
            case "dumpall":
                // Every control of a table: value and options, or the error.
                let table = w.count > 1 && w[1] == "movie" ? XSDKControl.movieAll : XSDKControl.all
                var ok = 0
                for c in table {
                    do {
                        let v = try c.read(cam)
                        let o = (try? c.cap(cam)) ?? []
                        ok += 1
                        say("  \(c.id) = \(c.label(v)) (\(v)) options \(o.count)\(o.count > 0 && o.count <= 8 ? " " + o.map(c.label).joined(separator: "|") : "")")
                    } catch { say("  \(c.id): \(error)") }
                }
                say("dump: \(ok) of \(table.count) read")
            case "probe", "probeall":
                // The model's own table: code, name, parameter shape, and calls never to make.
                let tsv = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                    .appendingPathComponent("Tools/sdk/gfx100rf_api_codes.tsv")
                let rows = ((try? String(contentsOf: tsv, encoding: .utf8)) ?? "").split(separator: "\n").dropFirst()
                    .map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
                let wanted: [[String]]
                if w[0] == "probe" {
                    let code = Int(w[1].replacingOccurrences(of: "0x", with: ""), radix: 16) ?? -1
                    wanted = rows.filter { Int($0[0].dropFirst(2), radix: 16) == code }
                } else {
                    wanted = rows.filter { ($0[2].first == "G" || $0[2].first == "C") && !$0[3].contains("refused") }
                }
                let inputs = w.count > 2 ? w[2].split(separator: " ").compactMap { Int($0) } : []
                for r in wanted {
                    if r[4] == "yes" { say("  \(r[0]) \(r[1]): never called"); continue }
                    do { say("  \(r[0]) \(r[1]) \(r[2]) = \(try cam.probe(code: Int(r[0].dropFirst(2), radix: 16)!, sig: r[2], inputs: inputs).joined(separator: " "))") }
                    catch { say("  \(r[0]) \(r[1]) \(r[2]): \(error)") }
                }
            case "changes":
                // D212, the list of properties that changed since it was last
                // read (libgphoto2's layout; X70's Wi-Fi remote fills it from 22
                // properties). If the GFX100RF answers it here, one read could
                // replace polling each setting. Reads only.
                guard let caps = cam.ptpPropertyFull(0xD212) else { say("changes: D212 not answered"); break }
                say(String(format: "changes: D212 type 0x%X form %d", caps.type, caps.form))
                let end = Date().addingTimeInterval(Double(w.count > 1 ? Int(w[1]) ?? 10 : 10))
                var reads = 0, lists = 0
                while Date() < end {
                    guard let b = cam.ptpBytes(0xD212, type: caps.type) else { say("  read failed"); break }
                    reads += 1
                    if reads == 1 { say("  first bytes: " + b.prefix(32).map { String(format: "%02x", $0) }.joined(separator: " ")) }
                    if let list = XSDKCamera.changeList(b), !list.isEmpty {
                        lists += 1
                        say("  " + list.map { String(format: "0x%04X=%d", $0.code, $0.value) }.joined(separator: ", "))
                    }
                    usleep(200_000)
                }
                say("changes: \(reads) reads, \(lists) with entries")
            case "banks":
                // The custom setting banks C1 to C7 as fujicli (X-T5) and FilmKit
                // (X100VI) have them: D18C picks the slot, D18D is its name, D18E
                // to D1A5 its contents. Both ran in USB RAW CONV./BACKUP RESTORE,
                // not tether mode. Reads only; D18C is put back.
                let names: [Int: String] = [0xD18C: "slot", 0xD18D: "name", 0xD18E: "image size", 0xD18F: "image quality",
                    0xD190: "dynamic range", 0xD191: "D-range priority", 0xD192: "film simulation", 0xD193: "mono warm/cool",
                    0xD194: "mono magenta/green", 0xD195: "grain", 0xD196: "color chrome", 0xD197: "color chrome blue",
                    0xD198: "smooth skin", 0xD199: "white balance", 0xD19A: "WB shift red", 0xD19B: "WB shift blue",
                    0xD19C: "WB kelvin", 0xD19D: "highlight", 0xD19E: "shadow", 0xD19F: "color", 0xD1A0: "sharpness",
                    0xD1A1: "high ISO NR (FilmKit: 0x8000, read-only)", 0xD1A2: "clarity",
                    0xD1A3: "lens modulation (fujicli) or long exposure NR (FilmKit)", 0xD1A4: "color space", 0xD1A5: "? (FilmKit: 7)"]
                func dump() {
                    for code in names.keys.sorted() {
                        guard let p = cam.ptpPropertyFull(code) else { say(String(format: "  0x%04X %@: no", code, names[code]!)); continue }
                        let shown = p.text.map { "\"\($0)\"" } ?? (p.value.map(String.init) ?? "-")
                        say(String(format: "  0x%04X %@ = %@  (type 0x%X form %d, %d options%@)", code, names[code]!, shown, p.type, p.form,
                                   p.options.count, p.options.isEmpty ? "" : ": " + p.options.prefix(24).map(String.init).joined(separator: " ")))
                    }
                }
                guard let slot = cam.ptpPropertyFull(0xD18C), let start = slot.value else { say("banks: D18C not answered"); dump(); break }
                say("banks: slot now \(start), offered \(slot.options)")
                let slots = w.count > 1 && w[1] == "all" ? (slot.options.isEmpty ? Array(1...7) : slot.options) : [start]
                for n in slots {
                    if n != start {
                        do { try cam.setPTPProperty(0xD18C, type: slot.type, to: n) } catch { say("  slot \(n): \(error)"); continue }
                        usleep(200_000)
                    }
                    say("slot \(n):")
                    dump()
                }
                if slots != [start] { try? cam.setPTPProperty(0xD18C, type: slot.type, to: start); say("slot back to \(start)") }
            case "ptpscan", "ptpwatch":
                // Every PTP property the camera answers for, then (watch) which ones move.
                var found: [Int: Int?] = [:]
                for code in Array(0x5000...0x50FF) + Array(0xD000...0xD3FF) {
                    if let p = cam.ptpProperty(code) {
                        found[code] = p.value
                        if w[0] == "ptpscan" { say(String(format: "  0x%04X type %d form %d options %d value ", code, p.type, p.form, p.options.count) + (p.value.map(String.init) ?? "-")) }
                    }
                }
                say("ptp properties: \(found.count)")
                // Against a 286-code property array read out of the GFX100RF
                // 1.13 firmware's data section (Tools/sdk/gfx100rf_firmware_ptp.txt).
                // Whether that array is this mode's GetDeviceInfo set is not
                // confirmed, so read the diff as a lead, not a verdict.
                let firmware286 = FujiTetherSupport.gfx100rfFirmwareProps
                if !firmware286.isEmpty {
                    let present = Set(found.keys)
                    let missing = firmware286.subtracting(present).sorted()
                    let extra = present.subtracting(firmware286).sorted()
                    say("vs firmware 286-array: \(present.intersection(firmware286).count)/\(firmware286.count) present")
                    if !missing.isEmpty { say("  in the 286-array but silent here: " + missing.map { String(format: "0x%04X", $0) }.joined(separator: " ")) }
                    if !extra.isEmpty { say("  present but not in the 286-array: " + extra.map { String(format: "0x%04X", $0) }.joined(separator: " ")) }
                }
                if w[0] == "ptpwatch" {
                    let end = Date().addingTimeInterval(Double(w.count > 1 ? Int(w[1]) ?? 20 : 20))
                    var last = found
                    while Date() < end {
                        for code in found.keys.sorted() {
                            var v: Int? = nil
                            if let p = cam.ptpProperty(code) { v = p.value }
                            if v != last[code] ?? nil { say(String(format: "  %@ 0x%04X %@ -> %@", "\(Date().timeIntervalSince1970)", code, String(describing: last[code] ?? nil), String(describing: v))); last[code] = v }
                        }
                    }
                }
            case "still":
                // Back to stills if a movie step left the camera in movie mode.
                if let m = cam.mode(), m >= 0x100 { try cam.setMode(0x1); usleep(1_500_000) }
                say("mode \(cam.mode().map { String($0, radix: 16) } ?? "?")")
            case "snapshot":
                // Every still setting the camera will read, saved in table order.
                var saved: [[String: Any]] = []
                for c in XSDKControl.all where !c.movie && c.id != "livezoom" {
                    if let v = try? c.read(cam) { saved.append(["id": c.id, "value": v, "label": c.label(v)]) }
                }
                let data = try JSONSerialization.data(withJSONObject: saved, options: [.prettyPrinted])
                try data.write(to: URL(fileURLWithPath: w[1]))
                say("snapshot \(saved.count) settings -> \(w[1])")
            case "restore":
                // Writes back only what differs, exposure mode first (table order).
                let data = try Data(contentsOf: URL(fileURLWithPath: w[1]))
                let saved = (try JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
                var fixed = 0, failed: [String] = []
                for _ in 0..<2 {
                    for item in saved {
                        guard let id = item["id"] as? String, let v = item["value"] as? Int, let c = control(id),
                              let now = try? c.read(cam), now != v else { continue }
                        do { try cam.whenReady { try c.write(cam, v) }; fixed += 1; say("restored \(id) \(c.label(now)) -> \(c.label(v))") }
                        catch { failed.append(id) }
                    }
                }
                let still = saved.filter { item in
                    guard let id = item["id"] as? String, let v = item["value"] as? Int, let c = control(id) else { return false }
                    return (try? c.read(cam)).map { $0 != v } ?? false
                }.compactMap { $0["id"] as? String }
                say("restore: \(fixed) written, still different: \(still.isEmpty ? "none" : still.joined(separator: ", "))")
            case "clock":
                let c = try cam.clock()
                say("camera clock \(c.year!)-\(c.month!)-\(c.day!) \(c.hour!):\(c.minute!):\(c.second!), Mac \(Date())")
            case "zones": say("zone custom limits \(cam.zoneCustomLimits().sorted { $0.key < $1.key }.map { "\($0.key): h \($0.value.h) v \($0.value.v)" })")
            case "locks": say("\(String(describing: cam.locks()))")
            case "priority":
                try cam.setPriority(Int(w[1])!)
                say("priority \(try cam.priority())")
            case "wait": usleep(UInt32(w[1])! * 1000)
            case "live":
                if w[1] == "on" { try cam.startLiveView() } else { try cam.stopLiveView() }
                say("live \(w[1])")
            case "shot": say("release \(try cam.whenReadyValue { try cam.release() })")
            case "bulb":
                try cam.beginBulb()
                say("bulb open: \(String(describing: cam.locks()))")
                usleep(UInt32(w[1])! * 1_000_000)
                try cam.endBulb()
                say("bulb closed")
            case "histogram":
                // GetHistogramData 0x3555: how many bins, and the shape of each channel.
                if let h = cam.histogram() {
                    say("histogram: \(h.lum.count) bins, luminance sum \(h.lum.reduce(0, +))")
                    for (name, a) in [("Y", h.lum), ("R", h.r), ("G", h.g), ("B", h.b)] {
                        let step = max(1, a.count / 16)
                        say("  \(name): " + stride(from: 0, to: a.count, by: step).map { String(a[$0]) }.joined(separator: " "))
                    }
                } else { say("histogram: refused") }
            case "wbarea":
                for (name, wb) in [("Custom 1", 0x8008), ("Custom 2", 0x8009), ("Custom 3", 0x800A)] {
                    say("  \(name) area \(String(describing: cam.customWBArea(wbMode: wb)))")
                }
            case "folders":
                for cat in 0...3 { say("  folder name category \(cat): \(String(describing: cam.folderName(category: cat)))") }
                if let f = cam.folders() {
                    say("  folders: \(f.list.count), current index \(f.current)")
                    for x in f.list.prefix(20) { say("    \(x.number) \(x.suffix) max \(x.maxFrame) status \(x.status)") }
                } else { say("  folder list: refused") }
            case "ptpget":
                // ptpget CODE TYPE...: XSDK_GetPropertyValue with the data type given
                // rather than taken from GetPropertyCaps (which reports 0 for some).
                let code = Int(w[1].replacingOccurrences(of: "0x", with: ""), radix: 16) ?? 0
                for t in w.dropFirst(2) {
                    let type = Int(t.replacingOccurrences(of: "0x", with: ""), radix: 16) ?? 0
                    if let b = cam.ptpBytes(code, type: type) {
                        let used = (b.lastIndex { $0 != 0 } ?? -1) + 1
                        say(String(format: "  0x%04X type 0x%X ok: %@", code, type, b.prefix(max(used, 4)).prefix(48).map { String(format: "%02x", $0) }.joined(separator: " ")))
                    } else { say(String(format: "  0x%04X type 0x%X: refused", code, type)) }
                }
            case "dist":
                // SDK_FocusPosToDistance across the lens's pulse range, beside the indicator.
                // zoomPos must be 1...54 (CheckParameter); find which indexes answer.
                for z in 1...54 {
                    if let r = XSDKCamera.focusDistance(pulse: 1000, zoom: z), r.rc == 0 {
                        say(String(format: "zoom %2d pulse 1000 -> num %ld den %ld%@", z, r.num, r.den,
                                   r.den != 0 ? String(format: " (= %.4f)", Double(r.num) / Double(r.den)) : ""))
                    }
                }
                let zoom = w.count > 1 ? Int(w[1]) ?? 1 : 1
                for p in stride(from: 1460, through: 480, by: -60) {
                    guard let r = XSDKCamera.focusDistance(pulse: p, zoom: zoom) else { say("SDK_FocusPosToDistance not found"); break }
                    say(String(format: "pulse %4d -> rc %ld num %ld den %ld%@", p, r.rc, r.num, r.den,
                               r.den != 0 ? String(format: "  (= %.4f)", Double(r.num) / Double(r.den)) : ""))
                }
            case "pos":
                say("pos \(try cam.focusPosition()) range \(String(describing: cam.focusRange())) scale \(String(describing: cam.focusScale()))")
            case "focus":
                try cam.setFocusPosition(Int(w[1])!)
                say("focus -> \(try cam.focusPosition())")
            case "raw": say(cam.rawStatus())
            case "prio": say("priority \(try cam.priority())")
            case "savefr":
                try? pump.last.write(to: URL(fileURLWithPath: w[1]))
                say("saved frame \(pump.last.count) bytes")
            case "sweep":
                // Position against the indicator's 0 (MOD) to 1 (infinity) scale.
                for p in stride(from: 1460, through: 470, by: -40) {
                    try? cam.setFocusPosition(p)
                    usleep(250_000)
                    let at = (try? cam.focusPosition()) ?? -1
                    say("pos \(at) scale \(cam.focusScale().map { String(format: "%.4f", $0.current) } ?? "-")")
                }
            case "transparent": say("transparent frame \(String(describing: cam.transparentFrame()))")
            case "changed":
                // Undocumented: what has changed since the last call.
                if let list = cam.changedProperties() {
                    say("changed \(list.count): " + list.prefix(40).map { String(format: "0x%04X=%@", $0.code, "\($0.values[0])") }.joined(separator: " "))
                } else { say("changed: call failed") }
            case "rawconv":
                // Undocumented: send a RAF, ask for a conversion, see what comes back.
                do {
                    let data = try Data(contentsOf: URL(fileURLWithPath: w[1]))
                    try cam.sendRAW(data)
                    say("sent \(data.count) bytes")
                    try cam.convertRAW(quality: Int(w.count > 2 ? w[2] : "1") ?? 1)
                    say("converted; image info \(String(describing: try? cam.peekImage()))")
                } catch { say("rawconv: \(error.localizedDescription)") }
            case "drive":
                try cam.startFocusDrive(nearer: w[1] == "near", speed: 3)
                usleep(800_000)
                try cam.stopFocusDrive()
                say("drove \(w[1]): pos \(String(describing: try? cam.focusPosition()))")
            case "limiter":
                try cam.setLimiterEnd(w[1] == "a")
                say("limiter end \(w[1]) set; range \(cam.limiterRange())")
            case "movie-extras":
                say("mic \(String(describing: cam.micLevels())) tc \(cam.timecode() ?? "-") heat \(String(describing: cam.temperatureWarning()))")
            case "cropframe": say("crop frame \(String(describing: cam.cropFrame()))")
            case "limits": say("area limits \(String(describing: cam.focusAreaLimits()))")
            case "area":
                if w.count > 1 {
                    let v = w[2].split(separator: " ").compactMap { Int($0) }
                    try cam.whenReady { try cam.setFocusArea(h: Int(w[1])!, v: v[0], size: v.count > 1 ? v[1] : 3) }
                }
                say("area \(String(describing: cam.focusArea()))")
            case "frame":
                if let rep = NSBitmapImageRep(data: pump.last) { say("liveview frame \(rep.pixelsWide) x \(rep.pixelsHigh), \(pump.last.count) bytes") }
                else { say("no frame") }
            case "time":
                // Round trip of the calls the app polls, with liveview running.
                func t(_ name: String, _ body: () -> Void) {
                    let start = Date()
                    for _ in 0..<10 { body() }
                    say("\(name): \(String(format: "%.1f", Date().timeIntervalSince(start) * 100)) ms")
                }
                t("ae") { _ = try? cam.aeMode() }
                t("shutter") { _ = try? cam.shutter() }
                t("aperture") { _ = try? cam.aperture() }
                t("iso") { _ = try? cam.iso() }
                t("ev") { _ = try? cam.ev() }
                t("wb") { _ = try? cam.wb() }
                t("dr") { _ = try? cam.dynamicRange() }
                t("focusmode") { _ = try? cam.getProp(0x2202) }
                t("buffered") { _ = try? cam.bufferedFrames() }
                t("position") { _ = try? cam.focusPosition() }
                t("scale") { _ = cam.focusScale() }
                t("faces") { _ = cam.faces() }
                t("locks") { _ = cam.locks() }
                t("capshutter") { _ = try? cam.capShutter() }
                t("capaperture") { _ = try? cam.capAperture() }
                t("peek") { _ = try? cam.peekImage() }
            case "fps":
                let start = Date(); let before = pump.frames
                usleep(UInt32(w[1])! * 1_000_000)
                say("fps \(String(format: "%.1f", Double(pump.frames - before) / Date().timeIntervalSince(start)))")
            case "media": say("media record \(try cam.mediaRecord())")
            case "lens":
                do { print("lens", cam.lensName() ?? "nil") }
            default: say("unknown \(line)")
            }
        } catch { say("\(line): \(error.localizedDescription)") }
    }
    pump.running = false
    usleep(100_000)
}
