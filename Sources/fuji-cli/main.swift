import Foundation
import FujiPTP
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
        if flag("--status") {
            print("raw status:", cam.rawStatus())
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
