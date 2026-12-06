import ImageIO
import Darwin
import FujiPTP
import FujiXSDK
import SwiftUI
import UIKit

/// The macOS app's own SDK layer (FujiXSDK + CFujiXSDK), running on the phone.
/// Set up the way the Mac app does it: on connect the camera is kept awake
/// and liveview starts; one pump thread
/// reads the camera's buffer (liveview frames and shots alike) for the whole
/// session; settings and the shutter go through their own queue, the SDK's lock
/// keeps the calls apart. On disconnect, or when the app leaves the screen,
/// the camera gets back what it had.
@MainActor
final class TetherTest: ObservableObject {
    struct Shot: Identifiable {
        let id = UUID()
        let name: String
        let label: String
        let thumb: UIImage?
        let url: URL?
    }
    struct Exposure {
        var shutter: Int?, aperture: Int?, iso: Int?, ev: Int?, ae: Int?, focus: Int?
        /// In M: the camera's metered exposure (raw SDK_GetPhotometryLevel value).
        var meter: Int?
        var shutters: [Int] = [], apertures: [Int] = [], isos: [Int] = [], evs: [Int] = [], aes: [Int] = [], focuses: [Int] = []
        /// MF is 0x0001 (XSDKValues.focusModeLabel).
        var isManualFocus: Bool { focus == 1 }
        /// Shutter is refused (COMBINATION) in A and P, aperture in S and P.
        var shutterFree: Bool { ae == nil || ae == 1 || ae == 4 }
        var apertureFree: Bool { ae == nil || ae == 1 || ae == 3 }
    }

    @Published var status = "Not connected"
    /// Why the last connect did not work, in words for the person holding the
    /// phone, with what to do about it. The log keeps the technical line.
    struct Problem: Equatable { let title: String; let steps: [String] }
    @Published var problem: Problem?

    static func explain(_ link: Link, _ error: Error?) -> Problem {
        let code = (error as? FujiXSDK.Failure)?.errCode
        let text = error?.localizedDescription ?? ""
        if text.hasPrefix("No camera found") || error == nil {
            return link == .usb
                ? Problem(title: "No camera on the cable", steps: [
                    "Camera on, cable plugged in at both ends",
                    "On the camera: CONNECTION SETTING › CONNECTION MODE › USB TETHER SHOOTING AUTO",
                    "Unlock the phone; if it asks whether to allow the accessory, allow it"])
                : Problem(title: "Camera not found on the hotspot", steps: [
                    "The camera must be joined to this phone's Personal Hotspot (the phone shows 1 connection)",
                    "On the camera, start wireless tethering (PC connection) so it waits for the phone",
                    "Keep this app open while it searches"])
        }
        if code == 0x9001 || code == 0x1016 {
            return Problem(title: "The camera answered but would not open", steps: [
                "It may still hold an earlier session: turn wireless tethering off and on, or switch the camera off and on",
                "Then tap Connect again"])
        }
        if text.contains("rebinding") {
            return Problem(title: "Wireless could not start", steps: ["Close the app fully and open it again"])
        }
        return Problem(title: "Could not connect", steps: [text, "Tap Connect to try again"])
    }
    /// The liveview picture and its histogram live in their own object, so a new
    /// frame redraws only the picture: published from here it rebuilt the whole
    /// screen 15 to 30 times a second, and a button pressed during a rebuild was lost.
    final class LiveFrame: ObservableObject {
        @Published var image: UIImage?
        @Published var histogram: [Double] = []
    }
    let liveFrame = LiveFrame()
    var frame: UIImage? {
        get { liveFrame.image }
        set { liveFrame.image = newValue }
    }
    @Published var fps = 0.0
    @Published var shots: [Shot] = []
    @Published var transfer: String?
    @Published var log: [String] = []
    @Published var connected = false
    @Published var connecting = false
    @Published var live = false
    @Published var exposure = Exposure()
    @Published var battery: Int?
    enum Link: String, CaseIterable { case usb = "USB", hotspot = "Hotspot" }
    @Published var link = Link(rawValue: UserDefaults.standard.string(forKey: "link") ?? "") ?? .usb {
        didSet { UserDefaults.standard.set(link.rawValue, forKey: "link") }
    }
    private let beacon = BeaconState()
    private let relay = RelayState()
    private let sniffer = UDPSniffer()
    private var sessionLink: Link = .usb
    /// When Connect was tapped, for the timeline in the log.
    private var connectStarted: Date?
    @Published var viewing: Shot?
    /// PC priority (2): the phone sets the camera and the body's dials are
    /// frozen. Camera priority (1): the body's dials lead. As the Mac app's
    /// "Mac sets the camera", back to 1 when the session ends.
    // Default on, as the Mac app's "Mac sets the camera" (tether.pcPriority, true):
    // in camera priority the body's dials lead and aperture writes answer COMBINATION.
    /// Off: what the phone changed is put back on the camera when the session
    /// closes, so the body is left as it was found.
    @Published var keepOnCamera = UserDefaults.standard.object(forKey: "keepOnCamera") as? Bool ?? true {
        didSet { UserDefaults.standard.set(keepOnCamera, forKey: "keepOnCamera") }
    }
    /// The value each setting had before the phone first changed it this session.
    private var originalControls: [String: Int] = [:]
    private var originalExposure: [Setting: Int] = [:]
    private func exposureValue(_ s: Setting) -> Int? {
        switch s {
        case .shutter: return exposure.shutter; case .aperture: return exposure.aperture; case .iso: return exposure.iso
        case .ev: return exposure.ev; case .ae: return exposure.ae; case .focus: return exposure.focus
        }
    }

    /// The colour temperature the last RAF's white balance came to (estimated
    /// from its own gains): what the COLOR TEMP tile shows outside K.
    @Published var shotKelvin: Int?

    /// What lies over the picture, stepped through by tapping the status block
    /// (as a camera's DISP button): 0 everything, 1 focus frames only, 2 the bare picture.
    @Published var display = UserDefaults.standard.integer(forKey: "display") {
        didSet { UserDefaults.standard.set(display, forKey: "display") }
    }
    static let displayNames = ["All", "Focus only", "Clean"]

    @Published var phoneSets = UserDefaults.standard.object(forKey: "phoneSets") as? Bool ?? true {
        didSet { UserDefaults.standard.set(phoneSets, forKey: "phoneSets"); applyPriority() }
    }

    /// Settings, shutter, connect and close. The pump has its own thread.
    private let queue = DispatchQueue(label: "probe.sdk")
    private var camera: XSDKCamera?
    private let pump = PumpState()
    /// What the camera had before this session, put back on close.
    private var originalMedia: Int?
    private var originalPowerOff: Int?
    /// Set when the session should end while it is still opening.
    private var cancelOpen = false
    private var poll: Task<Void, Never>?

    /// Read by the pump thread, written from the main actor.
    final class PumpState: @unchecked Sendable {
        private let lock = NSLock()
        private var _running = false
        private var _done: DispatchSemaphore?
        private var _showing = false
        private var _receive = "Everything"
        private var _tools = LiveTools()
        private var _histogram = false
        var tools: LiveTools { get { lock.lock(); defer { lock.unlock() }; return _tools } set { lock.lock(); _tools = newValue; lock.unlock() } }
        var histogram: Bool { get { lock.lock(); defer { lock.unlock() }; return _histogram } set { lock.lock(); _histogram = newValue; lock.unlock() } }
        /// False when the camera writes nothing to its card (media record 4):
        /// then a dropped picture would be lost, so nothing is dropped.
        var cardKeeps = true
        /// Set while the liveview is stopped and started again for a size or
        /// quality change: buffer reads fail then (INTERNAL 0x9001), which is expected.
        var restarting = false
        var receive: String { get { lock.lock(); defer { lock.unlock() }; return _receive } set { lock.lock(); _receive = newValue; lock.unlock() } }
        var running: Bool { lock.lock(); defer { lock.unlock() }; return _running }
        /// One frame on its way to the screen at a time; the rest are dropped,
        /// so a slow main thread never builds a queue of old frames.
        func claimFrame() -> Bool { lock.lock(); defer { lock.unlock() }; if _showing { return false }; _showing = true; return true }
        func frameShown() { lock.lock(); _showing = false; lock.unlock() }
        func start() -> DispatchSemaphore {
            lock.lock(); defer { lock.unlock() }
            _running = true
            let s = DispatchSemaphore(value: 0); _done = s; return s
        }
        func stop() -> DispatchSemaphore? {
            lock.lock(); defer { lock.unlock() }
            _running = false
            // Handed out once: a later stop with no pump running gets nil, not
            // an old semaphore that would hold the close for its full timeout.
            defer { _done = nil }
            return _done
        }
    }

    func say(_ s: String) {
        let t = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        log.insert("\(t) \(s)", at: 0); if log.count > 300 { log.removeLast() }
        // Kept as a file too, so it can be pulled over the cable without the screen.
        if let docs = Self.documents {
            try? log.reversed().joined(separator: "\n").write(to: docs.appendingPathComponent("tether.txt"), atomically: true, encoding: .utf8)
        }
    }
    var logText: String { log.reversed().joined(separator: "\n") }
    nonisolated static var documents: URL? { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first }

    // MARK: Connect and close

    func connect() {
        guard !connected, !connecting else { return }
        connecting = true
        cancelOpen = false
        problem = nil
        status = "Connecting…"
        sessionLink = link
        connectStarted = Date()
        if link == .hotspot { connectHotspot(); return }
        // ImageCaptureCore lists the camera on the main run loop first; the
        // SDK's Detect finds it after that.
        // The browser is kept from one connect to the next: a camera it already
        // lists needs no wait. Checked every 50 ms rather than 250.
        if ic_found() == 0 { ic_start(); say("ImageCaptureCore browser started") }
        Task { @MainActor in
            let t0 = Date()
            while ic_found() == 0 && Date().timeIntervalSince(t0) < 10 {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            self.say(ic_found() != 0 ? String(format: "ImageCaptureCore lists the camera after %.2f s", Date().timeIntervalSince(t0)) : "ImageCaptureCore did not list a camera in 10 s")
            self.detectAndOpen(.usb, tries: 12)
        }
    }

    // MARK: Wireless, through the phone's Personal Hotspot

    /// The camera joins the phone's Personal Hotspot (bridge100, 172.20.10.1/28).
    /// The SDK only takes interfaces named en*, so its getifaddrs and ioctl are
    /// rebound to show the bridge as en99; it then listens on 172.20.10.1:51560.
    /// Its own broadcast needs the multicast entitlement, so the beacon goes to
    /// each of the 13 client addresses instead (the camera takes a unicast
    /// beacon: measured from the Mac 2026-11-13).
    private func connectHotspot() {
        let host = Self.hotspotAddress()
        guard let host else {
            connecting = false; status = "Not connected"
            say("No Personal Hotspot address (bridge100)")
            problem = Problem(title: "Personal Hotspot is off", steps: [
                "Settings › Personal Hotspot › Allow Others to Join: on",
                "On the camera, join the phone's hotspot (its name and password are on that settings page)",
                "Start wireless tethering on the camera, then tap Connect"])
            return
        }
        // What worked (2026-11-13 17:22, 17:37, 18:01): the SDK sees the hotspot
        // as en99, the beacon goes to each client, and Detect finds the camera,
        // at its known address when there is one. Nothing else in the way.
        connectStarted = Date()
        say("Hotspot \(host)")
        nic_alias("bridge")
        sniffer.start { note in Task { @MainActor in self.say(note) } }
        beacon.start(host: host) { note in Task { @MainActor in self.say(note) } }
        // The camera answers the beacon only as it comes onto the network (seen
        // 2026-11-13 23:03: switched off and on, it connected at once; joined and
        // idle, it never did). So the search runs until it is cancelled.
        status = "Waiting for the camera"
        detectAndOpen(.wifiLocal, tries: Int.max)
    }

    /// Without the SDK: the beacon, and this app's own listener on the hotspot
    /// address, port 51560, for 60 s. A camera that hears the beacon connects
    /// here and sends its NOTIFY (as it did to the Mac's relay). Tells a network
    /// problem from an SDK one.
    /// Finds which tether-mode properties move with the light: every numeric
    /// one read over and over for 40 s while the camera is turned from warm
    /// to cool light. A live white balance result, if the camera has one,
    /// shows as a value that follows. Each change goes to the log.
    @Published var watchingProps = false
    func watchProperties() {
        guard let cam = camera, !watchingProps else { return }
        watchingProps = true
        // The liveview takes most of each round trip over Wi-Fi (2 rounds in 40 s
        // with it on): paused for the watch, the camera's own screen still shows.
        let wasLive = live
        if wasLive { toggleLive() }
        say("Property watch: 60 s, liveview paused. Look through the camera: warm light, then daylight or a white screen, and back")
        queue.async {
            func read() -> [Int: Int] {
                var out: [Int: Int] = [:]
                for p in TetherProps.numeric {
                    guard let b = cam.ptpBytes(p.code, type: p.type) else { continue }
                    let n = [1: 1, 2: 1, 3: 2, 4: 2, 5: 4, 6: 4][p.type] ?? 2
                    guard b.count >= n else { continue }
                    var v = 0
                    for i in 0..<n { v |= Int(b[i]) << (8 * i) }
                    if p.type == 3 && v >= 0x8000 { v -= 0x10000 }
                    if p.type == 5 && v >= 0x8000_0000 { v -= 0x1_0000_0000 }
                    out[p.code] = v
                }
                return out
            }
            let t0 = Date()
            var last = read()
            var moved: [Int: Set<Int>] = [:]
            var rounds = 1
            while Date().timeIntervalSince(t0) < 60 {
                let now = read(); rounds += 1
                let lines = now.keys.sorted().compactMap { code -> String? in
                    guard let a = last[code], let b = now[code], a != b else { return nil }
                    moved[code, default: [a]].insert(b)
                    return String(format: "0x%04X %d → %d", code, a, b)
                }
                let at = Date().timeIntervalSince(t0)
                if !lines.isEmpty { Task { @MainActor in self.say(String(format: "[%4.1fs] ", at) + lines.joined(separator: "; ")) } }
                last = now
            }
            let summary = moved.keys.sorted().map { String(format: "0x%04X (%d values)", $0, moved[$0]!.count) }.joined(separator: ", ")
            Task { @MainActor in
                self.say(String(format: "Property watch done, %d rounds (%.1f s each): ", rounds, 60 / Double(max(1, rounds - 1))) + (summary.isEmpty ? "nothing moved" : "moved: " + summary))
                self.watchingProps = false
                if wasLive && !self.live { self.toggleLive() }
            }
        }
    }

    func listenTest() {
        guard !connected, !connecting else { return }
        guard let host = Self.hotspotAddress() else { say("No Personal Hotspot address (bridge100)"); return }
        connecting = true
        status = "Listening on \(host):51560…"
        say("Listen test: \(host):51560 for 60 s, beacon on")
        beacon.start(host: host) { note in Task { @MainActor in self.say(note) } }
        sniffer.start { note in Task { @MainActor in self.say(note) } }
        // Delivery check: a datagram to a closed port (9, discard) of each client
        // address on a connected UDP socket. A host that receives it answers ICMP
        // port unreachable, which comes back as ECONNREFUSED on the next send or
        // receive: proof that this app's packets reach that host.
        Thread.detachNewThread { [weak self] in
            Thread.sleep(forTimeInterval: 3)
            let prefix = host.split(separator: ".").prefix(3).joined(separator: ".")
            for k in 2...14 {
                let t = "\(prefix).\(k)"
                let fd = socket(AF_INET, SOCK_DGRAM, 0); defer { close(fd) }
                var to = sockaddr_in(); to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); to.sin_family = sa_family_t(AF_INET)
                to.sin_port = UInt16(9).bigEndian; to.sin_addr.s_addr = inet_addr(t)
                guard withUnsafePointer(to: &to, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0 else { continue }
                var tv = timeval(tv_sec: 1, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                let ping: [UInt8] = [0x46, 0x4b]
                let s1 = send(fd, ping, 2, 0); let e1 = errno
                var b = [UInt8](repeating: 0, count: 16)
                let r = recv(fd, &b, 16, 0); let e2 = errno
                let verdict: String
                if r < 0 && e2 == ECONNREFUSED { verdict = "REACHED (port unreachable came back)" }
                else if s1 < 0 { verdict = "send failed: \(String(cString: strerror(e1)))" }
                else if r < 0 && e2 == EAGAIN { verdict = "no answer in 1 s" }
                else { verdict = r < 0 ? String(cString: strerror(e2)) : "answered \(r) bytes" }
                if s1 >= 0 || e1 != EHOSTDOWN { Task { @MainActor in self?.say("Delivery check \(t):9: \(verdict)") } }
            }
        }
        Thread.detachNewThread { [weak self] in
            func note(_ s: String) { Task { @MainActor in self?.say(s) } }
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(fd) }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, 4)
            var here = sockaddr_in(); here.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); here.sin_family = sa_family_t(AF_INET)
            here.sin_port = UInt16(51560).bigEndian; here.sin_addr.s_addr = inet_addr(host)
            let bound = withUnsafePointer(to: &here) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            guard bound == 0, listen(fd, 4) == 0 else { note("Listen failed: \(String(cString: strerror(errno)))"); self?.endListenTest(); return }
            note("Listening")
            var tv = timeval(tv_sec: 60, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var peer = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let c = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &len) } }
            if c < 0 { note("No connection in 60 s (\(String(cString: strerror(errno))))"); self?.endListenTest(); return }
            defer { close(c) }
            var buf = [CChar](repeating: 0, count: 64)
            inet_ntop(AF_INET, &peer.sin_addr, &buf, 64)
            note("Connection from \(String(cString: buf))")
            var rtv = timeval(tv_sec: 8, tv_usec: 0)
            setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &rtv, socklen_t(MemoryLayout<timeval>.size))
            var data = [UInt8](repeating: 0, count: 2048)
            let n = recv(c, &data, data.count, 0)
            note(n > 0 ? "It says: \(String(decoding: data[0..<n], as: UTF8.self).debugDescription)" : "It sent nothing")
            self?.endListenTest()
        }
    }

    nonisolated private func endListenTest() {
        beacon.stop(); sniffer.stop()
        Task { @MainActor in self.connecting = false; self.status = "Not connected" }
    }

    /// The IPv4 address of the Personal Hotspot bridge, if it is up.
    nonisolated static func hotspotAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var p = list
        while let i = p {
            defer { p = i.pointee.ifa_next }
            guard String(cString: i.pointee.ifa_name).hasPrefix("bridge"), let a = i.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET) else { continue }
            var buf = [CChar](repeating: 0, count: 64)
            var sin = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            inet_ntop(AF_INET, &sin.sin_addr, &buf, 64)
            return String(cString: buf)
        }
        return nil
    }

    /// Holds TCP 51560 on the hotspot address and carries each camera's NOTIFY
    /// to the SDK's own listener, then the SDK's answer back (the Mac app's
    /// relay, TetherHotspot.carry).
    final class RelayState: @unchecked Sendable {
        private let lock = NSLock()
        private var fd: Int32 = -1
        func stop() { lock.lock(); let f = fd; fd = -1; lock.unlock(); if f >= 0 { shutdown(f, SHUT_RDWR); close(f) } }
        func start(host: String, sdk: String, say: @escaping @Sendable (String) -> Void) {
            lock.lock(); if fd >= 0 { lock.unlock(); return }
            let s = socket(AF_INET, SOCK_STREAM, 0); fd = s; lock.unlock()
            var on: Int32 = 1
            setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &on, 4)
            var here = Self.addr(host, 51560)
            guard withUnsafePointer(to: &here, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0, listen(s, 4) == 0 else {
                say("Relay could not listen on \(host):51560: \(String(cString: strerror(errno)))"); stop(); return
            }
            say("Relay listening on \(host):51560")
            Thread.detachNewThread {
                while true {
                    let c = accept(s, nil, nil)
                    if c < 0 { break }
                    Thread.detachNewThread { Self.carry(c, to: sdk, say: say) }
                }
                say("Relay closed")
            }
        }
        static func addr(_ ip: String, _ port: UInt16) -> sockaddr_in {
            var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
            a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr(ip); return a
        }
        static func carry(_ camera: Int32, to target: String, say: @Sendable (String) -> Void) {
            defer { close(camera) }
            var timeout = timeval(tv_sec: 8, tv_usec: 0)
            setsockopt(camera, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var buffer = [UInt8](repeating: 0, count: 2048)
            let count = recv(camera, &buffer, buffer.count, 0)
            guard count > 0 else { say("Relay: camera sent nothing"); return }
            say("Camera says: " + String(decoding: buffer[0..<count], as: UTF8.self).debugDescription)
            // The SDK listens only during a Detect: wait up to 15 s for it.
            for _ in 0..<60 {
                let sdk = socket(AF_INET, SOCK_STREAM, 0)
                defer { close(sdk) }
                var there = addr(target, 51560)
                let linked = withUnsafePointer(to: &there) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(sdk, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
                guard linked == 0 else { Thread.sleep(forTimeInterval: 0.25); continue }
                setsockopt(sdk, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                _ = send(sdk, buffer, count, 0)
                var answer = [UInt8](repeating: 0, count: 512)
                let got = recv(sdk, &answer, answer.count, 0)
                if got > 0 {
                    say("SDK answers: " + String(decoding: answer[0..<got], as: UTF8.self).debugDescription)
                    _ = send(camera, answer, got, 0)
                } else { say("SDK gave no answer") }
                return
            }
            say("SDK was not listening within 15 s")
        }
    }

    /// Listens for datagrams the camera sends on its own (the SDK has a
    /// camera-to-computer "DISCOVER * HTTP/1.1 / DSCADDR:" path besides the
    /// computer's DISCOVERY beacon) on UDP 51562 and 51560, and logs each one:
    /// whether the camera announces itself, and whether iOS lets it through.
    final class UDPSniffer: @unchecked Sendable {
        private let lock = NSLock()
        private var fds: [Int32] = []
        func stop() { lock.lock(); let f = fds; fds = []; lock.unlock(); for fd in f { shutdown(fd, SHUT_RDWR); close(fd) } }
        func start(say: @escaping @Sendable (String) -> Void) {
            for port in [UInt16(51562), 51560] {
                let fd = socket(AF_INET, SOCK_DGRAM, 0)
                guard fd >= 0 else { continue }
                var on: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, 4)
                setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, 4)
                var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
                a.sin_port = port.bigEndian; a.sin_addr.s_addr = INADDR_ANY
                let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
                if !ok { say("UDP \(port): cannot listen (\(String(cString: strerror(errno))))"); close(fd); continue }
                lock.lock(); fds.append(fd); lock.unlock()
                say("Listening for the camera's own announcements on UDP \(port)")
                Thread.detachNewThread {
                    var seen = 0
                    var buf = [UInt8](repeating: 0, count: 2048)
                    var from = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                    while true {
                        let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) } }
                        if n <= 0 { break }
                        var ip = [CChar](repeating: 0, count: 64); inet_ntop(AF_INET, &from.sin_addr, &ip, 64)
                        seen += 1
                        if seen <= 20 {
                            let text = String(decoding: buf[0..<n].prefix(300), as: UTF8.self)
                            say("UDP \(port) from \(String(cString: ip)): \(text.debugDescription)")
                        }
                    }
                }
            }
        }
    }

    /// Sends the discovery beacon (UDP 51562) to each hotspot client address
    /// every 2 s from the bridge address, IPv4 only, until stopped.
    final class BeaconState: @unchecked Sendable {
        private let lock = NSLock()
        private var running = false
        private var _answering: [String] = []
        var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
        /// Hotspot clients whose sends went through in the last round (the camera among them).
        var answering: [String] { lock.lock(); defer { lock.unlock() }; return _answering }
        func stop() { lock.lock(); running = false; lock.unlock() }
        func start(host: String, say: @escaping @Sendable (String) -> Void) {
            lock.lock(); if running { lock.unlock(); return }; running = true; lock.unlock()
            Thread.detachNewThread { [self] in
                let fd = socket(AF_INET, SOCK_DGRAM, 0)
                guard fd >= 0 else { say("Beacon socket: \(String(cString: strerror(errno)))"); return }
                defer { close(fd) }
                var here = sockaddr_in(); here.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); here.sin_family = sa_family_t(AF_INET)
                here.sin_addr.s_addr = inet_addr(host)
                _ = withUnsafePointer(to: &here) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
                let message = FujiDiscoveryMessage.beacon(host: host)
                let prefix = host.split(separator: ".").prefix(3).joined(separator: ".")
                let targets = (2...14).map { "\(prefix).\($0)" }.filter { $0 != host }
                say("Beacon to \(targets.first!)…\(targets.last!) every 0.2 s")
                var reported = Set<String>(), rounds = 0, lastReach = "-", known: Set<String>? = nil
                while self.isRunning {
                    // An address whose send succeeds has answered ARP: someone is
                    // there. Said whenever that set changes.
                    var reach: [String] = []
                    for t in targets {
                        var to = sockaddr_in(); to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); to.sin_family = sa_family_t(AF_INET)
                        to.sin_port = UInt16(51562).bigEndian; to.sin_addr.s_addr = inet_addr(t)
                        let sent = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, message, message.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
                        // Empty addresses answer "No route to host"; an error other than that is worth a line, once.
                        if sent >= 0 { reach.append(String(t.split(separator: ".").last!)) }
                        if sent < 0 {
                            let e = String(cString: strerror(errno))
                            if errno != EHOSTUNREACH && reported.insert(e).inserted { say("Beacon to \(t): \(e)") }
                        }
                    }
                    rounds += 1
                    // A send to an address with no ARP entry yet (at the start, and each
                    // time the entries expire) is queued and reports success for every
                    // address alike. Such a round says nothing; only a round where some
                    // addresses fail tells who is there. The last such round stands.
                    if reach.count < targets.count {
                        known = Set(reach)
                        let list = reach.sorted { Int($0)! < Int($1)! }
                        self.lock.lock(); self._answering = list.map { "\(prefix).\($0)" }; self.lock.unlock()
                        let now = list.isEmpty ? "none" : list.map { "." + $0 }.joined(separator: " ")
                        if now != lastReach { lastReach = now; say("Hotspot clients answering: \(now)") }
                    }
                    _ = known
                    // Every 0.2 s for the whole search: 13 datagrams of under 100 bytes,
                    // and the camera connects as soon as one reaches it.
                    Thread.sleep(forTimeInterval: 0.2)
                }
                say("Beacon stopped after \(rounds) rounds")
            }
        }
    }

    private func detectAndOpen(_ interface: FujiXSDK.Interface, tries: Int) {
        let wireless = interface.isWireless
        queue.async {
            do {
                let dir = try FujiXSDK.load(dir: Bundle.main.bundlePath + "/sdk-ios")
                if wireless {
                    // After the load: the rebinding patches FTLPTPIP, which must be in memory.
                    let hooked = nic_hook(1)
                    Task { @MainActor in self.say(hooked >= 2 ? "SDK sees the hotspot as en99 (\(hooked) imports rebound)" : "Rebinding failed (\(hooked) imports): the SDK will not see the hotspot") }
                    guard hooked >= 2 else { throw NSError(domain: "probe", code: 2, userInfo: [NSLocalizedDescriptionKey: "SDK interface rebinding failed"]) }
                    let fast = detect_fast_hook()
                    Task { @MainActor in self.say("Detect ends on the camera's answer (\(fast) imports rebound)") }
                }
                var count = 0
                // Wireless: up to 1 s for the hotspot's clients to show (the beacon
                // goes every 0.2 s); the address to look at is one that answers now.
                var target: String?
                if wireless {
                    let wait = Date()
                    while self.beacon.answering.isEmpty && Date().timeIntervalSince(wait) < 1 { Thread.sleep(forTimeInterval: 0.05) }
                    let now = self.beacon.answering, saved = UserDefaults.standard.string(forKey: "hotspotCameraIP")
                    target = saved.flatMap { now.isEmpty || now.contains($0) ? $0 : nil } ?? now.first
                    let picked = target
                    Task { @MainActor in self.say("Hotspot clients now: \(now.isEmpty ? "none" : now.joined(separator: ", ")); saved \(saved ?? "none"); looking at \(picked ?? "everyone")") }
                }
                for i in 0..<tries {
                    let started = Date()
                    var failure: String?
                    // Wireless: every other try asks the SDK to look for the camera at a
                    // known address (XSDK_Detect 0x20 with the IP), as the Mac app does with
                    // the camera's DHCP lease; the address is the hotspot client that answers.
                    // The camera's address from the last session, or the hotspot client
                    // that answers now, goes first; the open search every third try.
                    var tryInterface = interface
                    var where_ = ""
                    if wireless, let ip = target { tryInterface = .wifiIP(ip); where_ = " at " + ip }
                    if wireless { detect_fast(1) }
                    do { count = try FujiXSDK.detect(tryInterface) } catch { count = 0; failure = error.localizedDescription }
                    let shortened = wireless && detect_fast_fired() != 0
                    if wireless { detect_fast(0) }
                    if shortened { Task { @MainActor in self.say("Detect: the camera answered, the rest of the wait skipped") } }
                    let n = count, took = Date().timeIntervalSince(started)
                    Task { @MainActor in self.say(String(format: "Detect %@%@ try %d: %d (%.1f s)%@", wireless ? "Wi-Fi" : "USB", where_, i + 1, n, took, failure.map { ", " + $0 } ?? "")) }
                    if count > 0 {
                        if case .wifiIP(let ip) = tryInterface { UserDefaults.standard.set(ip, forKey: "hotspotCameraIP") }
                        else if wireless, let ip = self.beacon.answering.first { UserDefaults.standard.set(ip, forKey: "hotspotCameraIP") }
                        break
                    }
                    // An address that did not answer the SDK: search openly from the next try.
                    if wireless, case .wifiIP = tryInterface { target = nil }
                    let cancelled = DispatchQueue.main.sync { self.cancelOpen }
                    if cancelled { break }
                    // 추측: the first Connect of 23:04 failed for 80 s and the next one,
                    // which started the beacon afresh, found the camera in 6 s. Every
                    // minute without an answer the beacon and listener start again.
                    if wireless && (i + 1) % 6 == 0, let host = Self.hotspotAddress() {
                        self.beacon.stop(); self.sniffer.stop()
                        Thread.sleep(forTimeInterval: 0.3)
                        self.beacon.start(host: host) { note in Task { @MainActor in self.say(note) } }
                        self.sniffer.start { note in Task { @MainActor in self.say(note) } }
                        Task { @MainActor in self.say("No answer for a minute: beacon started again") }
                    }
                    // Wireless: straight into the next Detect, which itself waits 10 s;
                    // a pause here is a gap with no one on 51560. USB Detect returns at
                    // once, so it gets a short pause instead of a busy loop.
                    if !wireless { Thread.sleep(forTimeInterval: 0.3) }
                }
                self.beacon.stop(); self.sniffer.stop()
                let found = Date()
                // Cancelled while Detect ran: the camera it found is not opened.
                if DispatchQueue.main.sync(execute: { self.cancelOpen }) {
                    throw NSError(domain: "probe", code: 3, userInfo: [NSLocalizedDescriptionKey: "Cancelled"])
                }
                guard count > 0 else { throw NSError(domain: "probe", code: 1, userInfo: [NSLocalizedDescriptionKey: "No camera found (SDK from \(dir))"]) }
                let cam = XSDKCamera()
                // Opened once more if the first answer is an error (INTERNAL 0x9001 was seen once).
                var info: XSDKCamera.Info?
                var lastOpen: Error?
                for k in 0..<2 {
                    do { info = try cam.open(); break } catch {
                        lastOpen = error
                        let e = error.localizedDescription
                        Task { @MainActor in self.say("OpenEx try \(k + 1): \(e)") }
                    }
                }
                guard let info else { throw lastOpen ?? NSError(domain: "probe", code: 3) }
                // Read only: on the Mac, 1 (Mac + Card) and 4 (Mac only) both deliver
                // to the computer, so the card setting is left as the user has it.
                let media = try? cam.mediaRecord()
                let mediaNote = "media record \(media.map(String.init) ?? "unread")"
                let wantPriority = (UserDefaults.standard.object(forKey: "phoneSets") as? Bool ?? true) ? 2 : 1
                cam.preferredPriority = wantPriority
                var priorityNote = "priority \(wantPriority)"
                do { try cam.whenReady { try cam.setPriority(wantPriority) } } catch { priorityNote += " refused: \(error.localizedDescription)" }
                // Liveview first, so the picture is up at once; values, the lists the
                // camera offers and the battery follow once the pump runs.
                let liveNote: String
                do { try cam.startLiveView(); liveNote = "liveview on" } catch { liveNote = "liveview: \(error.localizedDescription)" }
                let apo = cam.holdAwake()
                let exposure = Self.readExposure(cam, caps: false)
                let battery: Int? = nil
                Task { @MainActor in
                    self.camera = cam
                    // Over USB the Mac app leaves AUTO POWER OFF at Off for good: once
                    // asleep the body leaves the bus and nothing over USB wakes it.
                    // Over Wi-Fi the body's own value comes back when the session ends.
                    self.originalPowerOff = self.sessionLink == .hotspot && apo != 3 ? apo : nil
                    self.battery = battery
                    if self.cancelOpen {
                        // The app left the screen while opening: close at once.
                        self.connected = true; self.connecting = false
                        self.disconnect("Opened after leaving the screen")
                        return
                    }
                    self.connected = true
                    self.connecting = false
                    self.live = liveNote == "liveview on"
                    self.exposure = exposure
                    self.status = "\(info.product) \(info.firmware)"
                    self.say("Connected: \(info.product) \(info.firmware); \(mediaNote); \(priorityNote); auto power off held (was \(apo.map(String.init) ?? "n/a")); \(liveNote)")
                    if let t0 = self.connectStarted {
                        self.say(String(format: "Timeline: found %.1f s, open %.1f s after Connect", found.timeIntervalSince(t0), Date().timeIntervalSince(t0)))
                    }
                    self.pump.cardKeeps = media != 4
                    self.pump.tools = self.tools
                    self.pump.histogram = self.showHistogram
                    if self.showHistogram { self.startCameraHistogram() }
                    self.loadLiveQuality()
                    self.readLiveZoom()
                    self.startPump(cam)
                    self.startPolling(cam)
                    self.refreshExposure()
                    // Every page read now, so swiping shows values at once.
                    self.readControls(Self.pages.flatMap { $0.ids })
                    self.refreshAF(force: true)
                    UIApplication.shared.isIdleTimerDisabled = true
                    self.reconnectTries = 0
                }
            } catch {
                self.beacon.stop(); self.relay.stop(); self.sniffer.stop()
                Task { @MainActor in
                    self.connecting = false
                    self.status = "Not connected"
                    let cancelled = (error as NSError).domain == "probe" && (error as NSError).code == 3
                    self.say(cancelled ? "Cancelled" : "Connect failed: \(error.localizedDescription)")
                    // A search stopped by hand needs no advice.
                    self.problem = cancelled || self.cancelOpen ? nil : Self.explain(self.sessionLink, error)
                }
            }
        }
    }

    /// Stops the pump, puts back what the camera had, closes. Safe to call twice.
    func disconnect(_ why: String = "Disconnect") {
        if demo { stopDemo(); return }
        if connecting && camera == nil { cancelOpen = true; beacon.stop(); relay.stop(); sniffer.stop(); say("\(why): will stop once the current try ends"); return }
        guard let cam = camera else { return }
        poll?.cancel(); poll = nil
        UIApplication.shared.isIdleTimerDisabled = false
        camera = nil
        connected = false
        live = false
        fps = 0
        say("\(why): closing")
        let done = pump.stop()
        let media = originalMedia, apo = originalPowerOff
        originalMedia = nil; originalPowerOff = nil
        let putBack = keepOnCamera ? ([:], [:]) : (originalExposure, originalControls)
        originalExposure = [:]; originalControls = [:]
        // iOS suspends an app soon after it leaves the screen: ask for the time
        // to finish closing, or the camera is left in PC priority with a session open.
        var bg = UIBackgroundTaskIdentifier.invalid
        bg = UIApplication.shared.beginBackgroundTask(withName: "close camera") { UIApplication.shared.endBackgroundTask(bg); bg = .invalid }
        queue.async {
            _ = done?.wait(timeout: .now() + 3)
            try? cam.stopLiveView()
            var notes: [String] = []
            // "Keep changes on the camera" off: each setting the phone touched goes
            // back to what it was, exposure mode first (it decides what the rest accept).
            if !putBack.0.isEmpty || !putBack.1.isEmpty {
                var back = 0, failed: [String] = []
                let order: [Setting] = [.ae, .focus, .shutter, .aperture, .iso, .ev]
                for s in order { if let v = putBack.0[s] {
                    let ok = (try? cam.whenReady {
                        switch s {
                        case .shutter: try cam.setShutter(v); case .aperture: try cam.setAperture(v); case .iso: try cam.setISO(v)
                        case .ev: try cam.setEV(v); case .ae: try cam.setAEMode(v); case .focus: try cam.setProp(0x2201, v)
                        }
                    }) != nil
                    if ok { back += 1 } else { failed.append(s.rawValue) }
                } }
                for (id, v) in putBack.1 {
                    guard let c = Self.control(id) else { continue }
                    if (try? cam.whenReady { try c.write(cam, v) }) != nil { back += 1 } else { failed.append(c.title) }
                }
                notes.append("\(back) settings put back" + (failed.isEmpty ? "" : ", not: " + failed.joined(separator: ", ")))
            }
            // The body's own dials work again once the session is over.
            notes.append((try? cam.whenReady { try cam.setPriority(1) }) != nil ? "camera priority back" : "priority not put back")
            if let media { notes.append((try? cam.whenReady { try cam.setMediaRecord(media) }) != nil ? "media record back to \(media)" : "media record not restored") }
            if let apo { notes.append((try? cam.restoreAutoPowerOff(apo)) != nil ? "auto power off back to \(apo)" : "auto power off not restored") }
            cam.close()
            Task { @MainActor in
                self.status = "Not connected"
                self.frame = nil
                self.say("Closed" + (notes.isEmpty ? "" : "; " + notes.joined(separator: ", ")))
                if bg != .invalid { UIApplication.shared.endBackgroundTask(bg) }
            }
        }
    }

    // MARK: The buffer pump

    private func startPump(_ cam: XSDKCamera) {
        let done = pump.start()
        pump.receive = receive.rawValue
        let pump = self.pump
        let thread = Thread { [weak self] in
            var frames = 0, total = 0, t0 = Date(), lastError = ""
            var linkDownSince: Date?
            while pump.running {
                do {
                    guard let info = try cam.peekImage() else { linkDownSince = nil; usleep(3_000); continue }
                    lastError = ""
                    linkDownSince = nil
                    if info.kind == .live {
                        let data = try cam.readImage(size: info.size)
                        frames += 1; total += 1
                        let n = total
                        let elapsed = Date().timeIntervalSince(t0)
                        var rate: Double?
                        if elapsed >= 1 { rate = Double(frames) / elapsed; frames = 0; t0 = Date() }
                        if let rate { Task { @MainActor in self?.fps = rate } }
                        // The pump only reads; decoding and the monitoring aids run on their
                        // own queue, so the next frame is asked for at once (as the Mac app).
                        // While one frame is still on its way, the next is dropped.
                        guard pump.claimFrame() else { continue }
                        let tools = pump.tools, wantHistogram = pump.histogram && n % 3 == 0
                        Self.decodeQueue.async {
                            guard let raw = UIImage(data: data), var cg = raw.cgImage else { pump.frameShown(); return }
                            if n == 1 || n % 300 == 0 {
                                if let docs = Self.documents { try? data.write(to: docs.appendingPathComponent("live.jpg")) }
                                let note = String(format: "Frame %d: %d bytes, %dx%d, mean brightness %.0f", n, data.count, cg.width, cg.height, Self.mean(raw))
                                Task { @MainActor in self?.say(note) }
                            }
                            let histogram = wantHistogram ? LiveHistogram.compute(cg) : nil
                            if tools.any, let worked = LiveProcessing.apply(cg, tools) { cg = worked }
                            let ui = UIImage(cgImage: cg).preparingForDisplay() ?? UIImage(cgImage: cg)
                            Task { @MainActor in
                                defer { pump.frameShown() }
                                guard let self, self.connected, self.live else { return }
                                self.frame = ui
                                if self.frameSize.width != CGFloat(cg.width) { self.frameSize = CGSize(width: cg.width, height: cg.height) }
                                if let histogram { self.histogram = histogram }
                                let a = Double(cg.width) / Double(max(1, cg.height))
                                if abs(a - self.frameAspect) > 0.01 { self.frameAspect = a }
                            }
                        }
                        continue
                    }
                    // A shot: preview first (a RAF has no picture iOS can show), then the file.
                    let label = String(format: "%@ %.1f MB", info.kind.fileExtension, Double(info.size) / 1_048_576)
                    let choice = pump.receive
                    // Nothing at all: not even the preview is read; the card keeps the file.
                    if pump.cardKeeps && choice == Receive.nothing.rawValue {
                        try? cam.discardImage()
                        Task { @MainActor in self?.say("Left on the card: \(info.name) (\(label))") }
                        continue
                    }
                    var thumb: UIImage?
                    if info.previewSize > 0, let d = try? cam.readPreview(size: info.previewSize) { thumb = UIImage(data: d) }
                    if pump.cardKeeps && (choice == Receive.preview.rawValue || (choice == Receive.jpegOnly.rawValue && info.kind == .raw)) {
                        // Not fetched: dropped from the camera's buffer (the card keeps it).
                        try? cam.discardImage()
                        if let thumb {
                            let shot = Shot(name: info.name.isEmpty ? "preview" : info.name, label: label + " (not fetched)", thumb: thumb, url: nil)
                            Task { @MainActor in self?.shots.insert(shot, at: 0) }
                        }
                        Task { @MainActor in self?.say("Skipped \(info.name) (\(label)): \(choice)") }
                        continue
                    }
                    Task { @MainActor in self?.transfer = "Receiving \(label)…" }
                    let started = Date()
                    let data = try cam.readImage(size: info.size)
                    if thumb == nil { thumb = UIImage(data: data)?.preparingThumbnail(of: CGSize(width: 240, height: 240)) }
                    let name = info.name.isEmpty ? "shot-\(Int(Date().timeIntervalSince1970)).\(info.kind.fileExtension)" : info.name
                    var url: URL?
                    if let docs = Self.documents {
                        let folder = docs.appendingPathComponent("Shots", isDirectory: true)
                        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        // The camera's own names start again (DSCF0001…) on another card or
                        // after a reset: never write over an earlier picture.
                        var u = folder.appendingPathComponent(name)
                        let stem = u.deletingPathExtension().lastPathComponent, ext = u.pathExtension
                        var n = 1
                        while FileManager.default.fileExists(atPath: u.path) { u = folder.appendingPathComponent("\(stem)-\(n).\(ext)"); n += 1 }
                        if (try? data.write(to: u)) != nil { url = u }
                    }
                    let seconds = Date().timeIntervalSince(started)
                    let shot = Shot(name: name, label: label, thumb: thumb, url: url)
                    let wbKelvin = RAFWhiteBalance.kelvin(data)
                    Task { @MainActor in
                        self?.transfer = nil
                        if let wbKelvin { self?.shotKelvin = wbKelvin }
                        self?.shots.insert(shot, at: 0)
                        self?.say(String(format: "Received %@ (%@) in %.1f s%@", name, label, seconds, url == nil ? ", not saved" : ", saved to Shots"))
                    }
                } catch {
                    // A cable pulled or a camera switched off answers COMMUNICATION
                    // to everything: after 3 s of it the session is closed.
                    if let f = error as? FujiXSDK.Failure, f.isCommunication {
                        let since = linkDownSince ?? Date(); linkDownSince = since
                        if Date().timeIntervalSince(since) > 3 {
                            Task { @MainActor in self?.linkLost() }
                            break
                        }
                    }
                    let note = error.localizedDescription
                    if pump.restarting { usleep(100_000); continue }
                    if note != lastError {
                        lastError = note
                        Task { @MainActor in self?.say("Buffer: " + note) }
                    }
                    usleep(100_000)
                }
            }
            done.signal()
        }
        thread.name = "probe.pump"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Mean brightness 0-255 of a frame, from an 8x8 reduction.
    nonisolated static func mean(_ image: UIImage) -> Double {
        guard let cg = image.cgImage else { return -1 }
        var px = [UInt8](repeating: 0, count: 8 * 8 * 4)
        guard let ctx = CGContext(data: &px, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return -1 }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        var sum = 0
        for i in stride(from: 0, to: px.count, by: 4) { sum += Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) }
        return Double(sum) / Double(8 * 8 * 3)
    }

    /// Dials turned on the body show here: values every 2 s, the lists and the
    /// battery every 20 s. On the settings queue, between the pump's calls.
    private func startPolling(_ cam: XSDKCamera) {
        poll?.cancel()
        poll = Task { @MainActor [weak self] in
            var n = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, self.connected, !Task.isCancelled else { return }
                n += 1
                let caps = n % 10 == 0 || n == 1, old = self.exposure
                let (fresh, battery) = await withCheckedContinuation { (c: CheckedContinuation<(Exposure, Int?), Never>) in
                    self.queue.async { c.resume(returning: (Self.readExposure(cam, caps: caps, into: old), caps ? cam.batteryPercent() : nil)) }
                }
                guard self.connected else { return }
                if let m = fresh.meter, m != old.meter { self.sayOnce("meter", "Meter in M (GetPhotometryLevel, raw): \(m)") }
                self.exposure = fresh
                if let battery { self.battery = battery }
                if fresh.isManualFocus && !self.focusSending { self.refreshFocus() }
                self.refreshAF()
            }
        }
    }

    private func applyPriority() {
        guard let cam = camera else { return }
        let p = phoneSets ? 2 : 1
        cam.preferredPriority = p
        let old = exposure
        queue.async {
            var failure: String?
            do { try cam.whenReady { try cam.setPriority(p) } } catch { failure = error.localizedDescription }
            // Each priority keeps its own values of some settings.
            let fresh = Self.readExposure(cam, caps: true, into: old)
            Task { @MainActor in
                self.exposure = fresh
                self.say(failure.map { "Priority \(p): \($0)" } ?? (p == 2 ? "The phone sets the camera (PC priority)" : "The camera's dials lead (camera priority)"))
            }
        }
    }

    // MARK: Liveview and shutter

    // MARK: Self test

    /// Launched with --autotest: waits up to 5 min for the camera, connects,
    /// keeps liveview on, and saves what is really on the screen (a snapshot of
    /// the window) beside the raw frame, then shoots once and waits for the
    /// picture. Everything goes to Documents/autotest/ to be pulled over the cable.
    func autotest() {
        guard let docs = Self.documents else { return }
        let out = docs.appendingPathComponent("autotest", isDirectory: true)
        try? FileManager.default.removeItem(at: out)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var report: [String] = []
        func note(_ s: String) {
            report.append(String(format: "%@ %@", DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium), s))
            try? report.joined(separator: "\n").write(to: out.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
            say("Autotest: " + s)
        }
        Task { @MainActor in
            note("waiting for the camera (plug it in)")
            ic_start()
            var waited = 0.0
            while ic_found() == 0 && waited < 300 { try? await Task.sleep(nanoseconds: 500_000_000); waited += 0.5 }
            guard ic_found() != 0 else { note("no camera in 5 min"); return }
            note(String(format: "camera listed after %.0f s", waited))
            connect()
            var t = 0.0
            while !connected && t < 40 { try? await Task.sleep(nanoseconds: 500_000_000); t += 0.5 }
            guard connected else { note("connect failed: \(status)"); return }
            note("connected: \(status), live=\(live)")
            for i in 1...3 {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                let shown = frame
                note(String(format: "after %d s: fps %.1f, frame on screen %@%@", i * 3, fps, shown == nil ? "NONE" : "yes",
                            shown.map { String(format: " %.0fx%.0f mean %.0f", $0.size.width * $0.scale, $0.size.height * $0.scale, Self.mean($0)) } ?? ""))
                if let png = Self.snapshotWindow() {
                    try? png.write(to: out.appendingPathComponent("screen\(i).png"))
                    note("screen\(i).png saved")
                } else { note("window snapshot failed") }
            }
            if let live = try? Data(contentsOf: docs.appendingPathComponent("live.jpg")) { try? live.write(to: out.appendingPathComponent("raw-frame.jpg")) }
            let before = shots.count
            shoot()
            var w = 0.0
            while shots.count == before && w < 40 { try? await Task.sleep(nanoseconds: 500_000_000); w += 0.5 }
            note(shots.count > before ? String(format: "picture received after %.1f s: %@ %@", w, shots[0].name, shots[0].label) : "no picture in 40 s")
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if let png = Self.snapshotWindow() { try? png.write(to: out.appendingPathComponent("screen-after-shot.png")) }
            try? logText.write(to: out.appendingPathComponent("log.txt"), atomically: true, encoding: .utf8)
            note("done")
        }
    }

    /// What the window shows right now, as a PNG.
    static func snapshotWindow() -> Data? {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first(where: \.isKeyWindow) else { return nil }
        let r = UIGraphicsImageRenderer(bounds: window.bounds)
        return r.pngData { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
    }

    func toggleLive() {
        if demo { live.toggle(); if !live { frame = nil }; return }
        guard let cam = camera else { return }
        let on = !live
        queue.async {
            do {
                // Right after a shot the body answers busy (0x20) for a moment.
                try cam.whenReady { if on { try cam.startLiveView() } else { try cam.stopLiveView() } }
                Task { @MainActor in self.live = on; if !on { self.frame = nil; self.fps = 0 }; self.say(on ? "Liveview on" : "Liveview off") }
            } catch {
                Task { @MainActor in self.say("Liveview \(on ? "start" : "stop"): \(error.localizedDescription)") }
            }
        }
    }

    /// The pump collects the picture whether liveview is on or not.
    /// A release waiting for the SDK. Presses are not queued: a picture being
    /// read holds the SDK's lock for the whole transfer (one ReadImage call), and
    /// presses stacked behind it went off together once it had arrived.
    @Published var shutterPending = false

    func shoot() {
        if demo { if transfer == nil { demoShoot() }; return }
        guard let cam = camera else { return }
        if shutterPending { say("Shutter ignored: the last one has not gone yet"); return }
        if let tr = transfer { say("Shutter ignored: \(tr.lowercased())"); return }
        shutterPending = true
        say("Shutter")
        queue.async {
            var note: String
            do {
                var af = 0
                try cam.whenReady { af = try cam.release() }
                note = "Released (AF status \(af))"
            } catch {
                note = "Release: \(error.localizedDescription)"
            }
            Task { @MainActor in self.shutterPending = false; self.say(note) }
        }
    }

    /// What is fetched of each picture. RAW+JPEG fetches all; JPEG only drops
    /// RAF files unread (they stay on the card); preview only keeps the small
    /// picture the camera sends with each file. As the Mac app's save targets.
    enum Receive: String, CaseIterable { case all = "Everything", jpegOnly = "JPEG / HEIF only", preview = "Previews only", nothing = "Nothing (card only)" }
    @Published var receive = Receive(rawValue: UserDefaults.standard.string(forKey: "receive") ?? "") ?? .all {
        didSet { UserDefaults.standard.set(receive.rawValue, forKey: "receive"); pump.receive = receive.rawValue }
    }

    // MARK: Focus

    enum AFState { case working, locked, failed }
    @Published var afBox: (h: Int, v: Int)?
    /// The AF frame's size field as the camera has it.
    @Published var afSize: Int?
    /// Faces and eyes the camera reports, fractions of the picture.
    @Published var faces: [XSDKCamera.Face] = []
    @Published var afState: AFState?
    @Published var frameAspect: Double = 4.0 / 3.0
    /// --render only: opens a value dial on screen.
    @Published var renderEditing: Setting?
    private var areaLimits: (h: ClosedRange<Int>, v: ClosedRange<Int>, size: ClosedRange<Int>)?
    /// The AF grid's cell pitch: 117 points (812 px) or 425 points (half).
    @Published var afPitch = FujiAFGrid.pitch117

    /// Tap on the picture (fractions of it): move the AF frame there, then
    /// focus with a half press, as the Mac app does. In MF only the frame moves.
    func focus(atX x: Double, y: Double) {
        if demo {
            afBox = FujiAFGrid.cell(x: x, y: y, aspect: frameAspect)
            afState = exposure.isManualFocus ? nil : .working
            Task { @MainActor in try? await Task.sleep(nanoseconds: 400_000_000); if self.afState == .working { self.afState = .locked } }
            return
        }
        guard let cam = camera else { return }
        let limits = areaLimits
        let (h, v) = FujiAFGrid.cell(x: x, y: y, aspect: frameAspect, h: limits?.h ?? -6...6, v: limits?.v ?? -4...4)
        afBox = (h, v)
        let manual = exposure.isManualFocus
        afState = manual ? nil : .working
        queue.async {
            if limits == nil, let l = cam.focusAreaLimits() { Task { @MainActor in self.areaLimits = l } }
            let size = cam.focusAreaWithSize()?.size ?? 3
            var failure: String?
            do { try cam.whenReady { try cam.setFocusArea(h: h, v: v, size: size) } } catch { failure = error.localizedDescription }
            var status = 0
            if failure == nil && !manual {
                do { status = try cam.halfPress(true) } catch { failure = error.localizedDescription }
                if status != 2, status != 3, let polled = cam.afStatus() { status = polled }
                Thread.sleep(forTimeInterval: 0.3)
                _ = try? cam.halfPress(false)
            }
            let st = status, fail = failure
            Task { @MainActor in
                if let fail { self.afState = nil; self.say("AF: \(fail)"); return }
                guard !manual else { return }
                self.afState = st == 3 ? .failed : .locked
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if self.afState != .working { self.afState = nil }
            }
        }
    }

    // MARK: Demo, without a camera

    /// Everything on screen works against made-up values: a moving picture that
    /// goes through the same aids as liveview, dials that take any value, a
    /// shutter that adds a picture.
    @Published var demo = false
    @Published var showMonitorSettings = false
    private var demoTimer: Timer?
    private var demoT = 0.0
    /// A real picture for the demo: the newest one received from the camera
    /// (for a RAF, the full-size preview inside it), read once.
    private var demoSource: CGImage?
    /// The pictures shipped for the demo, shown in turn (DSCF1425: people and
    /// water; DSCF4575: fine branches, for peaking; DSCF4606: the sun, for
    /// zebra and false color).
    private var demoSources: [CGImage] = []
    private var demoIndex = 0

    nonisolated static func newestReceivedPicture() -> CGImage? {
        guard let docs = documents else { return nil }
        let folder = docs.appendingPathComponent("Shots", isDirectory: true)
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { ["RAF", "JPG", "JPEG", "HEIC", "HEIF"].contains($0.pathExtension.uppercased()) }
            .sorted { (a, b) in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }
        for url in files {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { continue }
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceThumbnailMaxPixelSize: 2400,
                                         kCGImageSourceCreateThumbnailWithTransform: true]
            if let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) { return img }
        }
        return nil
    }

    func startDemo() {
        guard !connected, !connecting else { return }
        demo = true
        loadDemo()
        status = "Demo camera"
        link = .usb
        log = ["Demo: no camera, nothing is sent anywhere"]
        controls = [:]
        // A real GFX100RF picture shipped with the app (DSCF1425, its full-size preview).
        demoSources = ["demo-liveview", "demo-liveview-2", "demo-liveview-3"].compactMap { name in
            Bundle.main.url(forResource: name, withExtension: "jpg")
                .flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
                .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        }
        demoIndex = 0
        demoSource = demoSources.first ?? Self.newestReceivedPicture()
        say("Demo: no camera; liveview made from a GFX100RF picture")
        demoTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.demoFrame() }
        }
    }

    func stopDemo() {
        demoTimer?.invalidate(); demoTimer = nil
        demo = false; connected = false; live = false; frame = nil; shots = []; faces = []
        status = "Not connected"
    }

    /// A drawn scene with sky, a bright sun (for zebra and false color), a dark
    /// shape (for the shadows) and fine stripes that move (for peaking).
    /// Stops brighter (+) or darker (-) than the picture as shot, from the
    /// demo's exposure settings: in M, shutter, aperture and ISO against their
    /// starting values (1/250, f/5.6, ISO 400); in A, S and P the camera's
    /// metering holds the exposure and only compensation moves it.
    nonisolated static func demoStops(_ e: Exposure) -> Double {
        let ev = Double(e.ev ?? 0) / 30
        guard e.ae == 1 else { return ev }
        let shutter = log2(Double(max(1, e.shutter ?? 4000)) / 4000)
        let aperture = 2 * log2(560 / Double(max(1, e.aperture ?? 560)))
        let iso = log2(Double(max(1, abs(e.iso ?? 400))) / 400)
        return shutter + aperture + iso
    }

    /// The next demo picture (also every 20 s by itself).
    func nextDemoPicture() {
        guard demo, !demoSources.isEmpty else { return }
        demoIndex = (demoIndex + 1) % demoSources.count
        demoSource = demoSources[demoIndex]
    }

    /// A frame being made: the next is not started until it is done, so a slow
    /// frame never queues more behind it (that queue is what ran out of memory).
    private var demoBusy = false
    private static let demoContext = CIContext(options: [.cacheIntermediates: false])

    private func demoFrame() {
        guard demo, live, !demoBusy, let source = demoSource else { return }
        demoBusy = true
        demoT += 1.0 / 15
        if Int(demoT * 15) % (15 * 20) == 0 { nextDemoPicture() }
        let t = demoT, tools = self.tools, wantHist = showHistogram, stops = Self.demoStops(exposure)
        Self.decodeQueue.async {
            // One Core Image pass: a drifting crop of the picture, scaled to 800 x 600,
            // the exposure on the dials, then the aids.
            let w = Double(source.width), h = Double(source.height)
            let zoom = 1.08 + 0.06 * sin(t / 5)
            let cw = w / zoom, ch = min(h, cw * 3 / 4)
            let cx = (w - cw) / 2 + (w - cw) / 2 * 0.8 * sin(t / 7), cy = (h - ch) / 2 + (h - ch) / 2 * 0.8 * cos(t / 9)
            var ci = CIImage(cgImage: source)
                .cropped(to: CGRect(x: cx, y: cy, width: cw, height: ch))
            ci = ci.transformed(by: CGAffineTransform(translationX: -cx, y: -cy))
                .transformed(by: CGAffineTransform(scaleX: 800 / cw, y: 600 / ch))
            if abs(stops) > 0.01 { ci = ci.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: stops]) }
            var cg = Self.demoContext.createCGImage(ci, from: CGRect(x: 0, y: 0, width: 800, height: 600))
            let hist = (wantHist && cg != nil) ? LiveHistogram.compute(cg!) : nil
            if let base = cg, tools.any, let worked = LiveProcessing.apply(base, tools) { cg = worked }
            let ui = cg.map { UIImage(cgImage: $0) }
            Task { @MainActor in
                self.demoBusy = false
                guard self.demo, let ui, let cg else { return }
                self.frame = ui
                if self.fps != 15 { self.fps = 15 }
                if self.frameSize.width != CGFloat(cg.width) { self.frameSize = CGSize(width: cg.width, height: cg.height) }
                if let hist { self.histogram = hist }
            }
        }
    }

    private func demoSet(_ setting: Setting, _ value: Int) {
        switch setting {
        case .shutter: exposure.shutter = value
        case .aperture: exposure.aperture = value
        case .iso: exposure.iso = value
        case .ev: exposure.ev = value
        case .ae: exposure.ae = value
        case .focus: exposure.focus = value; if value == 1 { focusPos = focusPos ?? 900; focusScale = focusScale ?? 0.8 }
        }
    }

    private func demoShoot() {
        transfer = "Receiving RAF 105.2 MB…"
        let thumb = frame?.preparingThumbnail(of: CGSize(width: 320, height: 240))
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)
            let n = 1200 + self.shots.count
            self.shots.insert(Shot(name: String(format: "DSCF%04d.RAF", n), label: "RAF 105.2 MB", thumb: thumb, url: nil), at: 0)
            self.transfer = nil
            self.say(String(format: "Demo: received DSCF%04d.RAF", n))
        }
    }

    /// The demo's choices for the later pages: each setting's real values, the
    /// ones its label names (the Mac app's tables), not made-up numbers.
    private func demoControls(_ ids: [String]) {
        for id in ids where controls[id] == nil {
            guard let c = Self.control(id) else { continue }
            var options: [Int]
            switch id {
            case "afsize": options = [1, 2, 3, 4, 5, 6, 17, 18, 19, 20, 0]
            case "highlight", "shadow": options = stride(from: -20, through: 40, by: 5).map { $0 }
            case "color", "sharpness": options = stride(from: -40, through: 40, by: 10).map { $0 }
            case "clarity": options = stride(from: -50, through: 50, by: 10).map { $0 }
            case "kelvin": options = stride(from: 2500, through: 10000, by: 100).map { $0 }
            // The camera's own codes for these, as the label tables name them.
            case "wb": options = [0x0002, 0x8020, 0x8021, 0x0004, 0x8006, 0x0006, 0x8001, 0x8002, 0x8003, 0x0008, 0x8007, 0x8008]
            case "dr": options = [0xFFFF, 100, 200, 400]
            case "nr": options = [0x8000, 0x7000, 0x4000, 0x3000, 0x2000, 0x1000, 0x0000, 0x6000, 0x5000]
            default:
                // Every value its label knows by name.
                let candidates = Array(-10...300) + Array(0x8000...0x8020) + Array(0x1000...0x1010)
                options = candidates.filter { c.label($0) != "\($0)" }
                if options.isEmpty { options = [1, 2] }
            }
            let start: Int
            switch id {
            case "afsize": start = afSize ?? 3
            case "highlight", "shadow", "color", "sharpness", "clarity": start = 0
            case "nr": start = 0x2000
            case "kelvin": start = 5500
            case "wb": start = 0x0002
            case "dr": start = 100
            default: start = options[0]
            }
            controls[id] = ControlValue(value: start, options: options)
        }
    }

    // MARK: Reconnect

    /// Tries in a row since the link was last up.
    var reconnectTries = 0
    @Published var autoConnect = UserDefaults.standard.object(forKey: "autoConnect") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoConnect, forKey: "autoConnect") }
    }

    /// The link dropped: close what is left and open again the same way,
    /// up to five times, a little longer apart each time.
    func linkLost() {
        let link = sessionLink
        disconnect("Camera link lost")
        guard autoConnect, reconnectTries < 5 else { say("Not reconnecting (\(reconnectTries) tries)"); return }
        reconnectTries += 1
        let wait = UInt64(2 + 2 * reconnectTries)
        say("Reconnecting in \(wait) s (try \(reconnectTries))")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
            guard !self.connected, !self.connecting else { return }
            self.link = link
            self.connect()
        }
    }

    // MARK: Background

    private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    func enteredBackground() {
        guard connected else { return }
        say("App in background: session kept")
        // Asks iOS for time to finish what is running (a picture being received).
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "tether") { [weak self] in
            guard let self else { return }
            UIApplication.shared.endBackgroundTask(self.backgroundTask); self.backgroundTask = .invalid
        }
    }

    /// Back in front: one light call tells whether the session lived through
    /// the suspension; if not, it is closed and opened again the same way.
    func returnedToForeground() {
        if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask); backgroundTask = .invalid }
        guard connected, let cam = camera else { return }
        let link = sessionLink
        queue.async {
            var alive = true
            do { _ = try cam.priority() } catch {
                if let f = error as? FujiXSDK.Failure, f.isCommunication { alive = false }
            }
            Task { @MainActor in
                if alive { self.say("Back: session alive"); if self.live { self.toggleLiveIfStopped(cam) }; return }
                self.say("Back: session lost, reconnecting")
                self.disconnect("Session lost while in background")
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                self.link = link
                self.connect()
            }
        }
    }

    /// Liveview may have stopped on the camera's side while the app slept.
    private func toggleLiveIfStopped(_ cam: XSDKCamera) {
        queue.async {
            if cam.isLiveViewOn() == false { try? cam.whenReady { try cam.startLiveView() } }
        }
    }

    // MARK: Monitoring aids and liveview

    static let decodeQueue = DispatchQueue(label: "probe.decode", qos: .userInitiated)
    @Published var tools = TetherTest.loadSaved(LiveTools.self, "liveTools") ?? LiveTools() {
        didSet { pump.tools = tools; Self.save(tools, "liveTools") }
    }
    @Published var guides = TetherTest.loadSaved(LiveGuides.self, "liveGuides") ?? LiveGuides() {
        didSet { Self.save(guides, "liveGuides") }
    }
    static func loadSaved<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    static func save<T: Encodable>(_ v: T, _ key: String) {
        if let d = try? JSONEncoder().encode(v) { UserDefaults.standard.set(d, forKey: key) }
    }
    /// The size of the frames arriving, to show what the liveview setting gives.
    @Published var frameSize: CGSize = .zero
    @Published var showHistogram = false {
        didSet {
            pump.histogram = showHistogram && !cameraHistogram
            if !showHistogram { histogram = [] }
            if showHistogram { startCameraHistogram() }
        }
    }
    /// True while the camera answers GetHistogramData: then its histogram is
    /// shown and the app's own count from the liveview JPEG is not needed.
    private var cameraHistogram = false
    private var histogramTask: Task<Void, Never>?

    /// The camera's own histogram (SDK GetHistogramData), four times a second,
    /// resampled to the 64 bins the view draws. If the camera refuses it, the
    /// app falls back to counting the liveview frames itself.
    private func startCameraHistogram() {
        histogramTask?.cancel()
        guard !demo, let cam = camera else { return }
        histogramTask = Task { @MainActor [weak self] in
            var failures = 0
            while let self, !Task.isCancelled, self.showHistogram, self.connected {
                let got = await withCheckedContinuation { (c: CheckedContinuation<[Double]?, Never>) in
                    self.queue.async { c.resume(returning: cam.histogram().map(Self.resample)) }
                }
                if let got {
                    if !self.cameraHistogram { self.cameraHistogram = true; self.pump.histogram = false; self.say("Histogram from the camera (GetHistogramData)") }
                    self.histogram = got
                    failures = 0
                } else {
                    failures += 1
                    if failures == 3 {
                        self.cameraHistogram = false; self.pump.histogram = true
                        self.say("The camera gives no histogram; counting the liveview instead")
                        return
                    }
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    /// The camera's bins (any number) to the view's layout: R, G, B, luminance
    /// at 64 bins each, then the shares crushed and blown at the ends.
    nonisolated static func resample(_ h: (lum: [Int], r: [Int], g: [Int], b: [Int])) -> [Double] {
        let n = LiveHistogram.bins
        func bin(_ a: [Int]) -> [Double] {
            guard !a.isEmpty else { return [Double](repeating: 0, count: n) }
            var out = [Double](repeating: 0, count: n)
            for (i, v) in a.enumerated() { out[min(n - 1, i * n / a.count)] += Double(v) }
            return out
        }
        let r = bin(h.r), g = bin(h.g), b = bin(h.b), y = bin(h.lum)
        let top = max(1, ([r, g, b, y].flatMap { $0.dropFirst().dropLast() }).max() ?? 1)
        func norm(_ a: [Double]) -> [Double] { a.map { min(1, $0 / top) } }
        let total = max(1, Double(h.lum.reduce(0, +)))
        let low = Double(h.lum.first ?? 0) / total, high = Double(h.lum.last ?? 0) / total
        return norm(r) + norm(g) + norm(b) + norm(y) + [low, high]
    }
    var histogram: [Double] {
        get { liveFrame.histogram }
        set { liveFrame.histogram = newValue }
    }

    /// Liveview picture against frame rate: size Large/Medium/Small (0x3325)
    /// and quality Fine/Normal (0x3323). Kept per link: Wi-Fi carries less.
    enum LiveQuality: String, CaseIterable {
        case best = "Best", balanced = "Balanced", fastest = "Fastest"
        var size: Int { [.best: 1, .balanced: 2, .fastest: 3][self]! }
        var quality: Int { [.best: 1, .balanced: 1, .fastest: 2][self]! }
    }
    /// The two camera settings themselves, for setting them one by one.
    @Published var liveSize = 1 { didSet { if liveSize != oldValue { applyLive(size: liveSize, quality: liveQ) } } }
    @Published var liveQ = 1 { didSet { if liveQ != oldValue { applyLive(size: liveSize, quality: liveQ) } } }
    @Published var liveQuality: LiveQuality = .best {
        didSet { UserDefaults.standard.set(liveQuality.rawValue, forKey: "liveQuality." + sessionLink.rawValue); applyLiveQuality() }
    }
    func loadLiveQuality() {
        let saved = UserDefaults.standard.string(forKey: "liveQuality." + link.rawValue)
        liveQuality = LiveQuality(rawValue: saved ?? "") ?? (link == .usb ? .best : .balanced)
    }
    func applyLiveQuality() {
        liveSize = liveQuality.size; liveQ = liveQuality.quality
    }
    func applyLive(size: Int, quality: Int) {
        if demo { return }
        guard let cam = camera else { return }
        let q = (size: size, quality: quality, rawValue: "size \(XSDKValues.liveSizeLabel(size)), \(XSDKValues.liveQualityLabel(quality))")
        queue.async {
            var note: String
            do {
                try cam.whenReady { try cam.setProp(0x3325, q.size); try cam.setProp(0x3323, q.quality) }
                note = "Liveview \(q.rawValue)"
            } catch {
                // Some bodies take these only with liveview stopped.
                do {
                    self.pump.restarting = true
                    defer { self.pump.restarting = false }
                    try? cam.stopLiveView()
                    try cam.whenReady { try cam.setProp(0x3325, q.size); try cam.setProp(0x3323, q.quality) }
                    try cam.whenReady { try cam.startLiveView() }
                    note = "Liveview \(q.rawValue) (restarted)"
                } catch { note = "Liveview quality: \(error.localizedDescription)" }
            }
            Task { @MainActor in self.say(note) }
        }
    }

    /// The camera's own liveview magnification (LIVE ZOOM, 0x3327): a real crop
    /// of the sensor, sharper than enlarging the frame here.
    @Published var liveZooms: [Int] = []
    @Published var liveZoom: Int?
    func readLiveZoom() {
        guard let cam = camera else { return }
        queue.async {
            let options = (try? cam.capProp(0x332B)) ?? []
            let now = try? cam.getProp(0x3328)
            Task { @MainActor in self.liveZooms = options; self.liveZoom = now }
        }
    }
    func stepLiveZoom() {
        if demo { let z = [1, 7, 2, 8]; liveZooms = z; liveZoom = z[((z.firstIndex(of: liveZoom ?? 1) ?? 0) + 1) % z.count]; return }
        guard let cam = camera, !liveZooms.isEmpty else { return }
        let i = liveZooms.firstIndex(of: liveZoom ?? liveZooms[0]) ?? 0
        let next = liveZooms[(i + 1) % liveZooms.count]
        queue.async {
            var failure: String?
            do { try cam.whenReady { try cam.setProp(0x3327, next) } } catch { failure = error.localizedDescription }
            let now = try? cam.getProp(0x3328)
            Task { @MainActor in
                self.liveZoom = now ?? next
                if let failure { self.say("Live zoom: \(failure)") }
            }
        }
    }

    // MARK: More settings, page by page

    /// The pages after exposure, by XSDKControl id (the Mac app's list).
    static let pages: [(title: String, ids: [String])] = [
        ("FOCUS", ["afmode", "afsize", "subject", "face", "eyeaf", "mfassist"]),
        ("PICTURE", ["wb", "kelvin", "film", "dr", "metering", "drive"]),
        ("TONE", ["highlight", "shadow", "color", "sharpness", "clarity", "nr"]),
        ("LOOK", ["grain", "chrome", "chromeblue", "skin", "widedr", "colorspace"]),
        ("FILE", ["file", "frame", "size", "rawcomp", "rawdepth", "longnr"]),
    ]
    struct ControlValue: Equatable { var value: Int?; var options: [Int] }
    @Published var controls: [String: ControlValue] = [:]

    static func control(_ id: String) -> XSDKControl? {
        if id == "afsize" { return afSizeControl }
        if id == "file" { return fileControl }
        if id == "frame" { return frameControl }
        if id == "size" { return sizeControl }
        return XSDKControl.all.first { $0.id == id }
    }

    /// The AF frame's size field (SetFocusArea), kept at the frame's place. Its
    /// range is CapFocusArea's; the meaning follows the AF mode (single 1 to 6,
    /// zone 17 to 20 = 3x3, 5x3, 5x5, 7x7, wide 0, tracking 3).
    static let afSizeControl = XSDKControl(
        id: "afsize", title: "AF SIZE", group: .focus,
        cap: { cam in cam.focusAreaLimits().map { Array($0.size) } ?? [] },
        read: { cam in guard let a = cam.focusAreaWithSize() else { throw FujiXSDK.Failure(what: "GetFocusArea", apiCode: 0, errCode: 0x1002) }; return a.size },
        write: { cam, v in
            let a = cam.focusAreaWithSize() ?? (0, 0, v)
            try cam.setFocusArea(h: a.h, v: a.v, size: v)
        },
        label: { v in
            switch v {
            case 0: return "Whole frame"
            case 17: return "Zone 3×3"; case 18: return "Zone 5×3"; case 19: return "Zone 5×5"; case 20: return "Zone 7×7"
            case 1: return "Point, smallest"
            case 6: return "Point, largest"
            case 2...5: return "Point \(v) of 6"
            default: return "\(v)"
            }
        })

    /// QUALITY and IMAGE FORMAT as one choice, as value quality * 100 + format
    /// (format 7 JPEG, 18 HEIF, 0 with RAW alone, where there is no such file).
    static let fileControl: XSDKControl = {
        func q() -> XSDKControl { XSDKControl.all.first { $0.id == "quality" }! }
        func f() -> XSDKControl { XSDKControl.all.first { $0.id == "imageformat" }! }
        return XSDKControl(
            id: "file", title: "FILE", group: .shooting,
            cap: { cam in
                let qs = try q().cap(cam)
                // RAW alone offers only its current format; both are there once a JPEG or HEIF is.
                return qs.flatMap { $0 == 1 ? [100] : [$0 * 100 + 7, $0 * 100 + 18] }
            },
            read: { cam in
                let qv = try q().read(cam)
                return qv == 1 ? 100 : qv * 100 + ((try? f().read(cam)) ?? 7)
            },
            write: { cam, v in
                let qv = v / 100, fv = v % 100
                if (try? q().read(cam)) != qv { try q().write(cam, qv) }
                if fv != 0, (try? f().read(cam)) != fv { try f().write(cam, fv) }
            },
            label: { v in
                let qv = v / 100, fv = v % 100
                let names = [1: "RAW", 2: "FINE", 3: "NORMAL", 4: "RAW + FINE", 5: "RAW + NORMAL", 6: "SUPER FINE", 7: "RAW + SUPER FINE"]
                let name = names[qv] ?? "\(qv)"
                return fv == 0 ? name : name + " " + (fv == 18 ? "HEIF" : "JPEG")
            })
    }()

    /// IMAGE SIZE holds both the size letter and the ratio (L 4:3, M 65:24…).
    /// Split here into FRAME (the ratio, at the size in use) and SIZE (the
    /// letter, at the ratio in use); both write the one IMAGE SIZE value.
    static func sizeParts(_ v: Int) -> (letter: String, ratio: String)? {
        let parts = XSDKValues.imageSizeLabel(v).split(separator: " ")
        guard parts.count == 2 else { return nil }
        return (String(parts[0]), String(parts[1]))
    }
    /// Megapixels at L, worked out from the sensor's 11648 x 8736: each ratio is
    /// the largest crop of it. M and S are left without, not being known here.
    static let megapixelsL: [String: Int] = ["4:3": 102, "3:2": 90, "16:9": 76, "1:1": 76, "65:24": 50, "5:4": 95, "7:6": 89, "3:4": 102]
    static let frameControl: XSDKControl = {
        func size() -> XSDKControl { XSDKControl.all.first { $0.id == "imagesize" }! }
        return XSDKControl(
            id: "frame", title: "FRAME", group: .shooting,
            cap: { cam in
                let all = try size().cap(cam), now = try size().read(cam)
                guard let letter = sizeParts(now)?.letter else { return all }
                return all.filter { sizeParts($0)?.letter == letter }
            },
            read: { try size().read($0) },
            write: { try size().write($0, $1) },
            label: { v in
                guard let p = sizeParts(v) else { return XSDKValues.imageSizeLabel(v) }
                if p.letter == "L", let mp = megapixelsL[p.ratio] { return "\(p.ratio) · \(mp) MP" }
                return p.ratio
            })
    }()
    static let sizeControl: XSDKControl = {
        func size() -> XSDKControl { XSDKControl.all.first { $0.id == "imagesize" }! }
        return XSDKControl(
            id: "size", title: "SIZE", group: .shooting,
            cap: { cam in
                let all = try size().cap(cam), now = try size().read(cam)
                guard let ratio = sizeParts(now)?.ratio else { return all }
                return all.filter { sizeParts($0)?.ratio == ratio }
            },
            read: { try size().read($0) },
            write: { try size().write($0, $1) },
            label: { v in
                guard let p = sizeParts(v) else { return XSDKValues.imageSizeLabel(v) }
                if p.letter == "L", let mp = megapixelsL[p.ratio] { return "L · \(mp) MP" }
                return p.letter
            })
    }()

    /// Reads a page's settings (values and what the camera offers).
    private var saidOnce = Set<String>()
    func sayOnce(_ key: String, _ line: String) { if saidOnce.insert(key).inserted { say(line) } }

    func readControls(_ ids: [String]) {
        if demo { demoControls(ids); return }
        guard let cam = camera else { return }
        queue.async {
            let t0 = Date()
            // Each one shown as soon as it is read: a whole batch held back until
            // the last left every page blank for seconds over Wi-Fi.
            for id in ids {
                guard let c = Self.control(id) else { continue }
                var why: String?
                let value: Int?
                do { value = try c.read(cam) } catch { value = nil; why = error.localizedDescription }
                let got = ControlValue(value: value, options: (try? c.cap(cam)) ?? [])
                Task { @MainActor in
                    self.controls[id] = got
                    if let why { self.sayOnce("read \(id)", "\(c.title): \(why)") }
                }
            }
            if ids.count > 8 { let dt = Date().timeIntervalSince(t0); Task { @MainActor in self.say(String(format: "Settings pages read: %d in %.1f s", ids.count, dt)) } }
        }
    }

    func setControl(_ id: String, _ v: Int) {
        if demo { controls[id]?.value = v; if id == "afsize" { afSize = v }; return }
        guard let cam = camera, let c = Self.control(id) else { return }
        if originalControls[id] == nil, let was = controls[id]?.value { originalControls[id] = was }
        queue.async {
            var failure: String?
            do { try cam.whenReady { try c.write(cam, v) } } catch { failure = error.localizedDescription }
            let now = try? c.read(cam)
            Task { @MainActor in
                self.controls[id, default: ControlValue(value: nil, options: [])].value = now ?? v
                if id == "afsize" || id == "afmode" || id == "focuspoints" { self.refreshAF(force: true) }
                // The colour temperature reads only once WB is on it.
                if id == "wb" { self.readControls(["kelvin"]) }
                if id == "file" || id == "frame" || id == "size" { self.readControls(["frame", "size"]) }
                if let failure { self.say("\(c.title) \(c.label(v)): \(failure)") }
            }
        }
    }

    // MARK: Manual focus

    /// Lens position in pulses and the travel the slider spans. The camera
    /// reports 545 to 1343 with over-travel 60, but the lens runs about 485 to
    /// 1452 and clamps by itself: the slider spans that, as the Mac app does.
    @Published var focusPos: Int?
    @Published var focusSpan: ClosedRange<Int> = 485...1452
    /// Where focus sits on the camera's own scale (0 nearest, 1 infinity), for a distance.
    @Published var focusScale: Double?
    private var focusTarget: Int?
    private var focusSending = false

    /// Drag on the slider: keeps only the newest target and sends one at a
    /// time, so a fast drag never queues a backlog of lens moves.
    func setFocus(_ target: Int) {
        if demo {
            focusPos = min(focusSpan.upperBound, max(focusSpan.lowerBound, target))
            focusScale = 1 - Double((focusPos ?? 900) - focusSpan.lowerBound) / Double(focusSpan.upperBound - focusSpan.lowerBound) * 0.95
            return
        }
        guard let cam = camera else { return }
        focusPos = target
        focusTarget = target
        guard !focusSending else { return }
        focusSending = true
        sendFocus(cam)
    }
    private func sendFocus(_ cam: XSDKCamera) {
        guard let target = focusTarget else { focusSending = false; return }
        focusTarget = nil
        queue.async {
            var failure: String?
            do { try cam.setFocusPosition(target) } catch { failure = error.localizedDescription }
            let scale = cam.focusScale()?.current
            Task { @MainActor in
                if let failure { self.say("Focus \(target): \(failure)") }
                if let scale { self.focusScale = scale }
                self.sendFocus(cam)
            }
        }
    }
    /// Read the lens and its travel, in MF.
    func refreshFocus() {
        guard let cam = camera, exposure.isManualFocus else { return }
        queue.async {
            let pos = try? cam.focusPosition()
            let range = cam.focusRange()
            let scale = cam.focusScale()?.current
            Task { @MainActor in
                if let pos, pos > 0 { self.focusPos = pos }
                if let r = range { self.focusSpan = (min(r.infinity, r.near) - 60)...max(max(r.infinity, r.near), 1452) }
                if let scale { self.focusScale = scale }
            }
        }
    }

    /// The AF frame (place and size) and any faces, from the camera.
    func refreshAF(force: Bool = false) {
        guard let cam = camera else { return }
        let wantFaces = (controls["face"]?.value ?? 1) != 0 || (controls["subject"]?.value ?? 0) != 0
        let needLimits = force || areaLimits == nil
        queue.async {
            let area = cam.focusAreaWithSize()
            // Each call takes a turn from the liveview (6 to 40 ms over USB, more over
            // Wi-Fi): faces only while face or subject detection is on, the grid's
            // range only until known or after an AF setting changed.
            let found = wantFaces ? cam.faces() : []
            let limits = needLimits ? cam.focusAreaLimits() : nil
            Task { @MainActor in
                if let limits { self.areaLimits = limits; self.afPitch = FujiAFGrid.pitch(forH: limits.h) }
                if let area, self.afState != .working { self.afBox = (area.h, area.v); self.afSize = area.size }
                self.faces = found
            }
        }
    }

    /// Fills every field with believable values so the screens can be judged
    /// without a camera (--render).
    func loadDemo() {
        let size = CGSize(width: 1200, height: 900)
        frame = UIGraphicsImageRenderer(size: size).image { ctx in
            let colors = [UIColor(red: 0.16, green: 0.22, blue: 0.30, alpha: 1).cgColor, UIColor(red: 0.62, green: 0.52, blue: 0.40, alpha: 1).cgColor]
            let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1])!
            ctx.cgContext.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            UIColor(white: 0.08, alpha: 1).setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 380, y: 300, width: 440, height: 520))
            UIColor(red: 0.95, green: 0.85, blue: 0.6, alpha: 1).setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 880, y: 110, width: 120, height: 120))
        }
        connected = true; live = true; fps = 24.6; battery = 82
        status = "GFX100RF 1.12"
        exposure = Exposure(shutter: 4000, aperture: 560, iso: 400, ev: 10, ae: 1, focus: 0x8001,
                            shutters: [500, 1000, 2000, 4000, 8000, 16000], apertures: [400, 450, 500, 560, 630, 710, 800],
                            isos: [80, 100, 200, 400, 800, 1600], evs: Array(stride(from: -30, through: 30, by: 10)),
                            aes: [1, 3, 4, 6], focuses: [1, 0x8001, 0x8002])
        afBox = (1, 0); afState = .locked; afSize = 3
        faces = [XSDKCamera.Face(x: 0.47, y: 0.40, width: 0.08, height: 0.11, isEye: false, isSelected: true)]
        focusPos = 900; focusScale = 0.82
        let thumb = frame?.preparingThumbnail(of: CGSize(width: 240, height: 180))
        shots = (0..<6).map { i in Shot(name: String(format: "DSCF%04d.RAF", 1200 + i), label: i % 2 == 0 ? "RAF 105.2 MB" : "JPG 18.4 MB", thumb: thumb, url: nil) }
        log = ["Connected: GFX100RF 1.12; priority 2; liveview on", "Received DSCF1205.RAF (RAF 105.2 MB) in 0.7 s"]
    }

    // MARK: Exposure

    nonisolated static func readExposure(_ cam: XSDKCamera, caps: Bool, into old: Exposure = Exposure()) -> Exposure {
        var e = old
        e.ae = try? cam.aeMode()
        e.shutter = try? cam.shutter()
        e.aperture = try? cam.aperture()
        e.iso = try? cam.iso()
        e.ev = try? cam.ev()
        e.focus = try? cam.getProp(0x2202)
        // M has no compensation to show; the EV tile shows the meter instead.
        if e.ae == 1, let mode = try? cam.metering() { e.meter = cam.photometryLevel(mode: mode) } else { e.meter = nil }
        if caps {
            e.focuses = (try? cam.capProp(0x2209)) ?? []
            e.shutters = (try? cam.capShutter()) ?? []
            e.apertures = (try? cam.capAperture()) ?? []
            e.isos = (try? cam.capISO()) ?? []
            e.evs = (try? cam.capEV()) ?? []
            e.aes = (try? cam.capAEMode()) ?? []
        }
        return e
    }

    enum Setting: String {
        case shutter = "Shutter", aperture = "Aperture", iso = "ISO", ev = "EV", ae = "Mode", focus = "Focus"
        var describeID: String { self == .ae ? "ae" : self == .focus ? "focus" : rawValue }
    }

    func set(_ setting: Setting, _ value: Int) {
        if demo { demoSet(setting, value); return }
        guard let cam = camera else { return }
        if originalExposure[setting] == nil, let was = exposureValue(setting) { originalExposure[setting] = was }
        let old = exposure
        queue.async {
            var failure: String?
            do {
                try cam.whenReady {
                    switch setting {
                    case .shutter: try cam.setShutter(value)
                    case .aperture: try cam.setAperture(value)
                    case .iso: try cam.setISO(value)
                    case .ev: try cam.setEV(value)
                    case .ae: try cam.setAEMode(value)
                    case .focus: try cam.setProp(0x2201, value)
                    }
                }
            } catch { failure = error.localizedDescription }
            // An ISO or mode change can change what the other dials accept.
            let fresh = Self.readExposure(cam, caps: true, into: old)
            Task { @MainActor in
                self.exposure = fresh
                if let failure { self.say("\(setting.rawValue) \(Self.label(setting, value)): \(failure)") }
                if setting == .focus { self.refreshFocus() }
            }
        }
    }

    func refreshExposure() {
        guard let cam = camera else { return }
        let old = exposure
        queue.async {
            let fresh = Self.readExposure(cam, caps: true, into: old)
            Task { @MainActor in self.exposure = fresh }
        }
    }

    nonisolated static func label(_ s: Setting, _ v: Int?) -> String {
        guard let v else { return "—" }
        switch s {
        case .shutter: return XSDKValues.shutterLabel(v)
        case .aperture: return XSDKValues.apertureLabel(v)
        case .iso: return XSDKValues.isoLabel(v)
        case .ev: return XSDKValues.evLabel(v)
        case .ae: return aeLabel(v)
        case .focus: return XSDKValues.focusModeLabel(v)
        }
    }
    nonisolated static func aeLabel(_ v: Int?) -> String { [1: "M", 3: "A", 4: "S", 6: "P"][v ?? 0] ?? "—" }
}

