import AppKit
import FujiPTP
import FujiXSDK
import SwiftUI

// Wireless tethered shooting through the FUJIFILM Camera Control SDK.
//
// A separate path from the XApp session in `Session`: the camera sits in
// WIRELESS TETHER SHOOTING FIXED on a shared network (a phone or Mac hotspot
// is enough) and offers its full control set.
//
// Order of work on the pump thread matters on Wi-Fi: every shot's preview is
// read first so the picture is on screen at once, then the full file. A full
// read cannot be split and holds the SDK, so liveview and settings really do
// stop for that long; the screen says so instead of looking frozen.

/// Where a shot should end up.
enum TetherSaveTarget: String, CaseIterable, Identifiable {
    case mac, macAndCard, card
    var id: String { rawValue }
    var label: String {
        switch self {
        case .mac: return "Mac"
        case .macAndCard: return "Mac + card"
        case .card: return "Card (preview here)"
        }
    }
    var help: String {
        switch self {
        case .mac: return "Files come to this Mac and are not written to the card."
        case .macAndCard: return "Files are written to the card and sent to this Mac. Liveview pauses while each one arrives."
        case .card: return "Files stay on the card. Only a small preview comes here, so liveview keeps running."
        }
    }
}

/// One picture in the filmstrip. A RAW + JPEG pair is one shot.
struct TetherShot: Identifiable {
    let id: UUID
    var preview: NSImage?
    var files: [URL] = []
    var isStillArriving = false
    var failed = false
}

enum TetherOverlay: String, CaseIterable, Identifiable {
    case histogram, grid, center, peaking, zebra, shadowZebra
    var id: String { rawValue }
    var label: String {
        switch self {
        case .histogram: return "Histogram"
        case .grid: return "Grid"
        case .center: return "Center mark"
        case .peaking: return "Focus peaking"
        case .zebra: return "Highlight zebra"
        case .shadowZebra: return "Shadow zebra"
        }
    }
}

@MainActor
final class TetherSession: ObservableObject {
    enum Phase: Equatable {
        case idle
        case searching(attempt: Int)
        case connected(String)
        case failed(String)
    }

    struct ControlState {
        var value: Int?
        var options: [Int] = []
    }

    struct Banner: Equatable {
        let text: String
        let tone: NoticeTone
        let id = UUID()
    }

    struct Transfer: Equatable {
        let label: String
        let started: Date
    }

    enum AFState { case working, locked, failed }

    @Published private(set) var phase: Phase = .idle
    /// Set while a lost connection is being re-established; the shooting
    /// screen stays up underneath.
    @Published private(set) var reconnectAttempt: Int?
    @Published private(set) var frame: NSImage?
    @Published private(set) var fps: Double = 0
    @Published private(set) var controls: [String: ControlState] = [:]
    /// Values on their way to the camera, shown dimmed until read back.
    @Published private(set) var pending: [String: Int] = [:]
    @Published private(set) var banner: Banner?
    @Published private(set) var transfer: Transfer?
    @Published private(set) var isShooting = false
    @Published private(set) var isFocusing = false
    @Published private(set) var afBox: (h: Int, v: Int)?
    @Published private(set) var afState: AFState?
    @Published private(set) var shots: [TetherShot] = []
    @Published var reviewShotID: UUID?
    @Published private(set) var battery: Int?
    @Published private(set) var framesLeft: Int?
    @Published private(set) var buffered = 0
    @Published private(set) var saveTarget: TetherSaveTarget = .macAndCard
    @Published var overlays: Set<TetherOverlay> {
        didSet { UserDefaults.standard.set(overlays.map(\.rawValue), forKey: "tether.overlays") }
    }
    @Published var autoReview: Bool {
        didSet { UserDefaults.standard.set(autoReview, forKey: "tether.autoReview") }
    }
    @Published var cameraIP: String {
        didSet { UserDefaults.standard.set(cameraIP, forKey: "tether.ip") }
    }
    @Published private(set) var saveFolder: URL
    @Published var lockCamera = false { didSet { if lockCamera != oldValue { applyPriority() } } }

    private var camera: XSDKCamera?
    private var searchTask: Task<Void, Never>?
    private var writers: Set<String> = []
    private var reviewCloseTask: Task<Void, Never>?
    private let shared = PumpShared()

    /// State the main actor and the pump thread both touch.
    private final class PumpShared: @unchecked Sendable {
        private let lock = NSLock()
        private var _running = false
        private var _framePending = false
        private var _previewOnly = false
        private var _folder: URL = FileManager.default.temporaryDirectory
        private var _releases = 0

        var running: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _running }
            set { lock.lock(); _running = newValue; lock.unlock() }
        }
        var previewOnly: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _previewOnly }
            set { lock.lock(); _previewOnly = newValue; lock.unlock() }
        }
        var folder: URL {
            get { lock.lock(); defer { lock.unlock() }; return _folder }
            set { lock.lock(); _folder = newValue; lock.unlock() }
        }
        var releases: Int {
            lock.lock(); defer { lock.unlock() }; return _releases
        }
        func addRelease() { lock.lock(); _releases += 1; lock.unlock() }
        /// True when the previous frame has reached the screen; a slow UI
        /// drops frames instead of queueing them.
        func claimFrame() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if _framePending { return false }
            _framePending = true
            return true
        }
        func frameShown() { lock.lock(); _framePending = false; lock.unlock() }
    }

    init() {
        let d = UserDefaults.standard
        cameraIP = d.string(forKey: "tether.ip") ?? ""
        autoReview = d.object(forKey: "tether.autoReview") as? Bool ?? true
        overlays = Set((d.stringArray(forKey: "tether.overlays") ?? ["histogram"]).compactMap(TetherOverlay.init(rawValue:)))
        saveFolder = d.url(forKey: "tether.folder")
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/FujiTether", isDirectory: true)
        shared.folder = saveFolder
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.disconnect() }
        }
    }

    private func show(_ text: String, _ tone: NoticeTone) {
        let b = Banner(text: text, tone: tone)
        banner = b
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if self.banner == b { self.banner = nil }
        }
    }

    // MARK: Network hint

    /// Where this Mac is right now, in the terms that matter for tethering.
    var networkHint: (text: String, ok: Bool) {
        if let shared = FujiTetherDiscovery.address(of: "bridge100") {
            return ("This Mac is sharing its own network (\(shared)). Join the camera to it.", true)
        }
        guard let ip = FujiTetherDiscovery.address(of: "en0") else {
            return ("This Mac is not on a Wi-Fi network. Join the same network as the camera first.", false)
        }
        if ip.hasPrefix("172.20.10.") {
            return ("This Mac is on an iPhone hotspot (\(ip)). Join the camera to the same hotspot.", true)
        }
        if ip.hasPrefix("192.168.0.") {
            return ("This Mac is on \(ip). If that is the camera's own Wi-Fi, tethering will not work there: both must join a shared network.", false)
        }
        return ("This Mac is on \(ip). The camera must join the same network.", true)
    }

    // MARK: Connecting

    func connect() {
        guard searchTask == nil, camera == nil else { return }
        phase = .searching(attempt: 1)
        startSearch(reconnecting: false)
    }

    private func startSearch(reconnecting: Bool) {
        let ip = cameraIP.trimmingCharacters(in: .whitespaces)
        let interface: FujiXSDK.Interface = ip.isEmpty ? .wifiLocal : .wifiIP(ip)
        searchTask = Task {
            defer { self.searchTask = nil }
            let loaded = await Task.detached { () -> String? in
                do { try FujiXSDK.load(); return nil } catch { return error.localizedDescription }
            }.value
            if let loaded {
                self.reconnectAttempt = nil
                self.phase = .failed(loaded)
                return
            }
            var attempt = 1
            while !Task.isCancelled {
                if reconnecting { self.reconnectAttempt = attempt } else { self.phase = .searching(attempt: attempt) }
                let found = await Task.detached { () -> Result<Int, Error> in
                    do { return .success(try FujiXSDK.detect(interface)) } catch { return .failure(error) }
                }.value
                switch found {
                case .failure(let e) where !reconnecting:
                    self.phase = .failed(e.localizedDescription)
                    return
                case .success(let n) where n > 0:
                    if await self.open() { return }
                default:
                    break
                }
                attempt += 1
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            if !reconnecting { self.phase = .idle }
        }
    }

    func cancelSearch() {
        searchTask?.cancel()
        if reconnectAttempt != nil { disconnect() }
    }

    /// Opens the session. The card setting is only read here: it changes
    /// when the user picks a destination, never as a side effect of connecting.
    private func open() async -> Bool {
        let cam = XSDKCamera()
        let priority = lockCamera ? 2 : 1
        let opened = await Task.detached { () -> Result<(XSDKCamera.Info, Int?), Error> in
            do {
                let info = try cam.open()
                try? cam.setPriority(priority)
                try? cam.startLiveView()
                return .success((info, try? cam.mediaRecord()))
            } catch { return .failure(error) }
        }.value
        switch opened {
        case .failure(let e):
            if reconnectAttempt == nil { phase = .failed(e.localizedDescription) }
            return false
        case .success(let (info, media)):
            camera = cam
            if reconnectAttempt == nil {
                phase = .connected(info.product)
                let saved = UserDefaults.standard.string(forKey: "tether.target").flatMap(TetherSaveTarget.init(rawValue:))
                saveTarget = saved == .card ? .card : (media == 4 ? .mac : .macAndCard)
                shared.previewOnly = saveTarget == .card
            } else {
                reconnectAttempt = nil
                show("Reconnected", .ok)
            }
            try? FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
            startPump(cam)
            return true
        }
    }

    func disconnect() {
        shared.running = false
        searchTask?.cancel()
        reconnectAttempt = nil
        let cam = camera
        camera = nil
        Task.detached {
            try? cam?.stopLiveView()
            cam?.close()
        }
        phase = .idle
        frame = nil
        fps = 0
        controls = [:]
        pending = [:]
        transfer = nil
        isShooting = false
        afBox = nil
    }

    private func connectionLost() {
        guard reconnectAttempt == nil, camera != nil else { return }
        shared.running = false
        let cam = camera
        camera = nil
        Task.detached { cam?.close() }
        transfer = nil
        isShooting = false
        fps = 0
        reconnectAttempt = 1
        startSearch(reconnecting: true)
    }

    private func applyPriority() {
        guard let cam = camera else { return }
        let on = lockCamera
        Task.detached { [weak self] in
            let failure = Self.attempt { try cam.setPriority(on ? 2 : 1) }
            await self?.show(failure.map { "Camera lock: \($0)" } ?? (on ? "Camera controls locked" : "Camera controls unlocked"),
                             failure == nil ? .ok : .warn)
        }
    }

    private nonisolated static func attempt(_ body: () throws -> Void) -> String? {
        do { try body(); return nil } catch { return error.localizedDescription }
    }

    // MARK: Destination

    func choose(_ target: TetherSaveTarget) {
        guard target != saveTarget else { return }
        let previous = saveTarget
        saveTarget = target
        shared.previewOnly = target == .card
        UserDefaults.standard.set(target.rawValue, forKey: "tether.target")
        guard let cam = camera else { return }
        // XSDK_MEDIAREC: 1 RAW + JPEG on the card, 4 nothing on the card.
        let record = target == .mac ? 4 : 1
        Task.detached { [weak self] in
            let failure = Self.attempt { try cam.setMediaRecord(record) }
            await self?.destinationResult(target, previous: previous, failure: failure)
        }
    }

    private func destinationResult(_ target: TetherSaveTarget, previous: TetherSaveTarget, failure: String?) {
        if let failure {
            saveTarget = previous
            shared.previewOnly = previous == .card
            show("Could not change the destination: \(failure)", .warn)
        } else {
            show("Saving to \(target.label)", .ok)
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = saveFolder
        panel.prompt = "Save here"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        saveFolder = url
        shared.folder = url
        UserDefaults.standard.set(url, forKey: "tether.folder")
    }

    // MARK: Pump

    private struct Snapshot: Sendable {
        var items: [(id: String, value: Int?, options: [Int]?)] = []
        var battery: Int??
        var framesLeft: Int??
        var buffered: Int?
    }

    private func startPump(_ cam: XSDKCamera) {
        shared.running = true
        let shared = self.shared
        let thread = Thread { [weak self] in
            var frames = 0, fpsStart = Date()
            var lastExposure = Date.distantPast, lastLook = Date.distantPast
            var lastCaps = Date.distantPast, lastStatus = Date.distantPast
            var shotID: UUID?, shotStem = "", shotAt = Date.distantPast, shotRelease = -1
            while shared.running {
                let now = Date()
                if now.timeIntervalSince(lastExposure) > 1 {
                    lastExposure = now
                    let look = now.timeIntervalSince(lastLook) > 5
                    if look { lastLook = now }
                    let caps = now.timeIntervalSince(lastCaps) > 3
                    if caps { lastCaps = now }
                    let status = now.timeIntervalSince(lastStatus) > 10
                    if status { lastStatus = now }
                    let snapshot = Self.read(cam, look: look, caps: caps, status: status)
                    Task { @MainActor in self?.merge(snapshot) }
                }
                do {
                    guard let info = try cam.peekImage() else {
                        usleep(10_000)
                        continue
                    }
                    if info.kind == .live {
                        let data = try cam.readImage(size: info.size)
                        frames += 1
                        let elapsed = Date().timeIntervalSince(fpsStart)
                        if elapsed >= 1 {
                            let rate = Double(frames) / elapsed
                            frames = 0
                            fpsStart = Date()
                            Task { @MainActor in self?.fps = rate }
                        }
                        if shared.claimFrame() {
                            let picture = NSImage(data: data)
                            Task { @MainActor in
                                self?.frame = picture
                                shared.frameShown()
                            }
                        }
                        continue
                    }
                    // A shot. RAW and JPEG of one release share a shot and a stem.
                    if shotID == nil || shotRelease != shared.releases || Date().timeIntervalSince(shotAt) > 5 {
                        shotID = UUID()
                        shotStem = Self.stem()
                        shotRelease = shared.releases
                    }
                    shotAt = Date()
                    let id = shotID!
                    var preview: NSImage?
                    if info.previewSize > 0, let d = try? cam.readPreview(size: info.previewSize) { preview = NSImage(data: d) }
                    let picture = preview
                    Task { @MainActor in self?.shotBegan(id, picture) }
                    if shared.previewOnly {
                        try cam.discardImage()
                        Task { @MainActor in self?.shotFinished(id, nil, nil, failed: false) }
                        continue
                    }
                    let label = "\(info.kind.fileExtension) · \(max(1, info.size / 1_048_576)) MB"
                    Task { @MainActor in self?.transfer = Transfer(label: label, started: Date()) }
                    let data = try cam.readImage(size: info.size)
                    let url = Self.write(data, stem: shotStem, ext: info.kind.fileExtension, folder: shared.folder)
                    let full = preview == nil && info.kind == .jpeg ? NSImage(data: data) : nil
                    Task { @MainActor in self?.shotFinished(id, url, full, failed: url == nil) }
                } catch {
                    if let f = error as? FujiXSDK.Failure, f.isCommunication {
                        Task { @MainActor in self?.connectionLost() }
                        return
                    }
                    usleep(100_000)
                }
            }
        }
        thread.name = "fuji.tether.pump"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private nonisolated static func read(_ cam: XSDKCamera, look: Bool, caps: Bool, status: Bool) -> Snapshot {
        var s = Snapshot()
        s.items = XSDKControl.all.filter { look || $0.group == .exposure }.map { control in
            (control.id, try? control.read(cam), (caps || look) ? ((try? control.cap(cam)) ?? []) : nil)
        }
        s.buffered = try? cam.bufferedFrames()
        if status {
            s.battery = .some(cam.batteryPercent())
            s.framesLeft = .some(cam.cardFramesLeft())
        }
        return s
    }

    private func merge(_ s: Snapshot) {
        for item in s.items {
            controls[item.id] = ControlState(value: item.value, options: item.options ?? controls[item.id]?.options ?? [])
        }
        if let b = s.battery { battery = b }
        if let f = s.framesLeft { framesLeft = f }
        if let b = s.buffered { buffered = b }
    }

    private nonisolated static func stem() -> String {
        let f = DateFormatter()
        f.dateFormat = "'GFX'_yyyyMMdd_HHmmss"
        return f.string(from: Date())
    }

    private nonisolated static func write(_ data: Data, stem: String, ext: String, folder: URL) -> URL? {
        var url = folder.appendingPathComponent("\(stem).\(ext)")
        var n = 1
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(stem)-\(n).\(ext)")
            n += 1
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: url)
            return url
        } catch { return nil }
    }

    private func shotBegan(_ id: UUID, _ preview: NSImage?) {
        isShooting = false
        if let i = shots.firstIndex(where: { $0.id == id }) {
            shots[i].isStillArriving = true
            if shots[i].preview == nil { shots[i].preview = preview }
            return
        }
        shots.insert(TetherShot(id: id, preview: preview, isStillArriving: true), at: 0)
        if shots.count > 60 { shots.removeLast(shots.count - 60) }
        if autoReview, preview != nil { review(id, autoClose: true) }
    }

    private func shotFinished(_ id: UUID, _ url: URL?, _ full: NSImage?, failed: Bool) {
        transfer = nil
        guard let i = shots.firstIndex(where: { $0.id == id }) else { return }
        shots[i].isStillArriving = false
        if let url { shots[i].files.append(url) }
        if shots[i].preview == nil, let full {
            shots[i].preview = full
            if autoReview, reviewShotID == nil { review(id, autoClose: true) }
        }
        if failed {
            shots[i].failed = true
            show("Could not save to \(saveFolder.path)", .error)
        } else if let url {
            show("Saved \(url.lastPathComponent)", .ok)
        }
    }

    func review(_ id: UUID, autoClose: Bool = false) {
        reviewCloseTask?.cancel()
        reviewShotID = id
        guard autoClose else { return }
        reviewCloseTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled, self.reviewShotID == id { self.reviewShotID = nil }
        }
    }

    /// The user is looking closely: the automatic close would be rude.
    func keepReviewOpen() { reviewCloseTask?.cancel() }

    // MARK: Settings

    var isBlocked: Bool { transfer != nil || reconnectAttempt != nil }

    /// One step along what the camera allows. Rapid steps coalesce: only the
    /// latest target goes out.
    func step(_ control: XSDKControl, by delta: Int) {
        guard let state = controls[control.id], state.options.count > 1, !isBlocked else { return }
        let base = pending[control.id] ?? state.value
        guard let base, let i = state.options.firstIndex(of: base) else { return }
        let next = i + delta
        guard state.options.indices.contains(next) else { return }
        set(control, to: state.options[next])
    }

    func set(_ control: XSDKControl, to value: Int) {
        guard let cam = camera, !isBlocked else { return }
        pending[control.id] = value
        guard !writers.contains(control.id) else { return }
        writers.insert(control.id)
        Task { await self.writeLoop(control, cam) }
    }

    private func writeLoop(_ control: XSDKControl, _ cam: XSDKCamera) async {
        defer { writers.remove(control.id) }
        while let wanted = pending[control.id] {
            let result = await Task.detached { () -> (Int?, String?) in
                do {
                    try control.write(cam, wanted)
                    return (try? control.read(cam), nil)
                } catch { return (nil, error.localizedDescription) }
            }.value
            if pending[control.id] != wanted { continue }    // a newer target arrived
            pending[control.id] = nil
            if let error = result.1 {
                show("\(control.title): \(error)", .warn)
            } else {
                if let now = result.0 { controls[control.id]?.value = now }
                if result.0 != wanted {
                    show("\(control.title): the camera kept \(result.0.map(control.label) ?? "its value"). Check its dial.", .warn)
                }
            }
        }
    }

    // MARK: Shooting

    func shoot() {
        guard let cam = camera, !isShooting, !isBlocked else { return }
        isShooting = true
        reviewShotID = nil
        shared.addRelease()
        Task.detached { [weak self] in
            let failure = Self.attempt { try cam.release() }
            await self?.shootDone(failure)
        }
    }

    private func shootDone(_ failure: String?) {
        if let failure {
            isShooting = false
            show("Shutter: \(failure)", .error)
            return
        }
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            self.isShooting = false
        }
    }

    func autofocus() {
        guard let cam = camera, !isFocusing, !isBlocked else { return }
        isFocusing = true
        afState = .working
        Task.detached { [weak self] in
            var failure: String?
            var status = 0
            do { status = try cam.halfPress(true) } catch { failure = error.localizedDescription }
            if status != 2, status != 3, let polled = cam.afStatus() { status = polled }
            try? await Task.sleep(nanoseconds: 300_000_000)
            _ = try? cam.halfPress(false)
            await self?.focusDone(status, failure)
        }
    }

    private func focusDone(_ status: Int, _ failure: String?) {
        isFocusing = false
        if let failure {
            afState = nil
            show("AF: \(failure)", .warn)
            return
        }
        afState = status == 3 ? .failed : .locked
        if status == 3 { show("Could not focus here", .warn) }
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !self.isFocusing { self.afState = nil }
        }
    }

    /// Tap on the picture: move the AF frame there, then focus.
    func focus(atX x: Double, y: Double) {
        guard let cam = camera, !isBlocked else { return }
        let (h, v) = FujiHelpers.tapToFujiGrid(xf: x, yf: y)
        afBox = (Int(h), Int(v))
        Task.detached { [weak self] in
            let failure = Self.attempt { try cam.setFocusArea(h: Int(h), v: Int(v), size: 3) }
            await self?.areaDone(failure)
        }
    }

    private func areaDone(_ failure: String?) {
        if let failure { show("AF frame: \(failure)", .warn) } else { autofocus() }
    }
}

// MARK: - Root

struct TetherView: View {
    @StateObject private var tether = TetherSession()

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            switch tether.phase {
            case .connected(let name):
                TetherShootingView(tether: tether, name: name)
            default:
                TetherConnectView(tether: tether)
            }
            if let banner = tether.banner {
                Text(banner.text)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(Capsule().fill(color(banner.tone)))
                    .padding(.top, 44)
                    .allowsHitTesting(false)
            }
        }
        .frame(minWidth: 960, minHeight: 640)
        // Closing the window ends the session; nothing keeps running behind it.
        .onDisappear { tether.disconnect() }
    }

    private func color(_ tone: NoticeTone) -> Color {
        switch tone {
        case .ok: return Color.green.opacity(0.85)
        case .info: return Color.gray.opacity(0.85)
        case .warn: return Color.orange.opacity(0.9)
        case .error: return Color.red.opacity(0.9)
        }
    }
}

// MARK: - Connecting

private struct TetherConnectView: View {
    @ObservedObject var tether: TetherSession

    private var attempt: Int? {
        if case .searching(let n) = tether.phase { return n }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Wireless Tether").font(.title).bold().foregroundStyle(.white)
            Text("Every camera setting from this Mac, with pictures sent here as you shoot. The camera and this Mac join one network; no router is needed, an iPhone hotspot is enough.")
                .foregroundStyle(.white.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)

            let hint = tether.networkHint
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: hint.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(hint.ok ? Color.green : Color.orange)
                Text(hint.text).foregroundStyle(.white.opacity(0.9)).fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 6) {
                step("1", "Camera: NETWORK SETTING ▸ ACCESS POINT SETTING, choose the same network.")
                step("2", "Camera: CONNECTION MODE ▸ WIRELESS TETHER SHOOTING FIXED.")
                step("3", "Wait for the camera lamp to blink orange, then connect.")
            }

            HStack(spacing: 10) {
                if let attempt {
                    ProgressView().controlSize(.small)
                    Text("Looking for the camera (\(attempt))").foregroundStyle(.white.opacity(0.75))
                    Button("Cancel") { tether.cancelSearch() }
                } else {
                    Button("Connect") { tether.connect() }
                        .keyboardShortcut(.defaultAction)
                }
                Spacer()
                TextField("Camera IP, if needed", text: $tether.cameraIP)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 170)
            }

            if let attempt, attempt >= 3 {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Not found yet. Check the camera lamp:").bold()
                    Text("Blinking red: it cannot find the network. Recheck the network name and password, and on an iPhone keep the hotspot screen open.")
                    Text("Blinking orange: it is waiting. Enter the IP address from the camera's network information screen above.")
                }
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
            }

            if case .failed(let why) = tether.phase {
                Text(why)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.orange)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(32)
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func step(_ n: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(n).bold().foregroundStyle(.white.opacity(0.5))
            Text(text).foregroundStyle(.white.opacity(0.85)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Shooting

private struct TetherShootingView: View {
    @ObservedObject var tether: TetherSession
    let name: String
    @State private var selectedDial = 0
    @State private var showInspector = true

    private static let dialIDs = ["shutter", "aperture", "iso", "ev"]
    private var dials: [XSDKControl] { Self.dialIDs.compactMap { id in XSDKControl.all.first { $0.id == id } } }
    private var others: [XSDKControl] { XSDKControl.all.filter { !Self.dialIDs.contains($0.id) } }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                TetherStatusBar(tether: tether, name: name, showInspector: $showInspector)
                TetherPreview(tether: tether)
                TetherFilmstrip(tether: tether)
                dialBar
            }
            if showInspector {
                Divider().overlay(Color.white.opacity(0.15))
                TetherInspector(tether: tether, controls: others)
                    .frame(width: 250)
            }
        }
        .background(keyboard)
    }

    private var dialBar: some View {
        HStack(spacing: 8) {
            ForEach(Array(dials.enumerated()), id: \.element.id) { index, control in
                TetherDial(control: control,
                           state: tether.controls[control.id],
                           pending: tether.pending[control.id],
                           isSelected: selectedDial == index,
                           isBlocked: tether.isBlocked,
                           select: { selectedDial = index },
                           step: { tether.step(control, by: $0) })
            }
            Spacer(minLength: 8)
            Button("AF") { tether.autofocus() }
                .disabled(tether.isFocusing || tether.isBlocked)
                .help("Focus (⌘F). Click the picture to focus there.")
            shutterButton
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var shutterButton: some View {
        let enabled = !tether.isShooting && !tether.isBlocked
        return Button(action: { tether.shoot() }) {
            Circle()
                .fill(enabled ? Color.red : Color.gray)
                .overlay(Circle().stroke(Color.white, lineWidth: 3))
                .frame(width: 52, height: 52)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help("Take a picture (⌘Return)")
    }

    /// Plain arrows move the selected dial; shooting needs ⌘ so that a stray
    /// key press never takes a picture.
    private var keyboard: some View {
        ZStack {
            Button("") { tether.shoot() }.keyboardShortcut(.return, modifiers: [.command])
            Button("") { tether.autofocus() }.keyboardShortcut("f", modifiers: [.command])
            Button("") { selectedDial = (selectedDial + 3) % 4 }.keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { selectedDial = (selectedDial + 1) % 4 }.keyboardShortcut(.rightArrow, modifiers: [])
            Button("") { tether.step(dials[selectedDial], by: 1) }.keyboardShortcut(.upArrow, modifiers: [])
            Button("") { tether.step(dials[selectedDial], by: -1) }.keyboardShortcut(.downArrow, modifiers: [])
            Button("") { tether.reviewShotID = nil }.keyboardShortcut(.escape, modifiers: [])
        }
        .opacity(0)
        .allowsHitTesting(false)
    }
}

private struct TetherStatusBar: View {
    @ObservedObject var tether: TetherSession
    let name: String
    @Binding var showInspector: Bool

    var body: some View {
        HStack(spacing: 14) {
            Text(name).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.9))
            if let b = tether.battery { item("BAT", "\(b)%", tint: b <= 20 ? .orange : .white) }
            if let f = tether.framesLeft { item("LEFT", "\(f)", tint: .white) }
            if tether.buffered > 0 { item("BUFFER", "\(tether.buffered)", tint: .yellow) }
            if tether.fps > 0 { item("LIVE", String(format: "%.0f fps", tether.fps), tint: .white) }
            Spacer()
            Menu("View") {
                ForEach(TetherOverlay.allCases) { overlay in
                    Toggle(overlay.label, isOn: Binding(
                        get: { tether.overlays.contains(overlay) },
                        set: { on in
                            if on { tether.overlays.insert(overlay) } else { tether.overlays.remove(overlay) }
                        }))
                }
                Divider()
                Toggle("Show each shot after taking it", isOn: $tether.autoReview)
            }
            .fixedSize()
            Button(showInspector ? "Hide settings" : "Settings") { showInspector.toggle() }
            Button("Disconnect") { tether.disconnect() }
        }
        .padding(.horizontal, 12).frame(height: 38)
    }

    private func item(_ title: String, _ value: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Text(title).font(.system(size: 9, weight: .bold)).foregroundStyle(tint.opacity(0.55))
            Text(value).font(.system(size: 12, weight: .semibold, design: .monospaced)).foregroundStyle(tint)
        }
    }
}

private struct TetherPreview: View {
    @ObservedObject var tether: TetherSession

    private var afColor: Color {
        switch tether.afState {
        case .locked: return .green
        case .failed: return .red
        default: return .yellow
        }
    }

    private var shown: NSImage? {
        guard let frame = tether.frame else { return nil }
        let peaking = tether.overlays.contains(.peaking)
        let zebra = tether.overlays.contains(.zebra)
        let shadow = tether.overlays.contains(.shadowZebra)
        guard peaking || zebra || shadow else { return frame }
        return ProcessedLiveview.applyEffects(frame, zebra: zebra, shadowZebra: shadow, peaking: peaking) ?? frame
    }

    var body: some View {
        GeometryReader { geo in
            let rect = fit(tether.frame?.size, in: geo.size)
            ZStack(alignment: .topLeading) {
                if let image = shown {
                    Image(nsImage: image)
                        .resizable().interpolation(.medium)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                } else {
                    ProgressView().controlSize(.large)
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)
                }
                if tether.frame != nil {
                    Group {
                        if tether.overlays.contains(.grid) { RuleOfThirdsOverlay() }
                        if tether.overlays.contains(.center) { CenterMarkerOverlay() }
                    }
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                    .allowsHitTesting(false)
                }
                if let box = tether.afBox {
                    AFBoxOverlay(point: (col: box.h + 4, row: 4 - box.v, cols: 7, rows: 7), size: 3, color: afColor, imageRect: rect)
                }
                if tether.overlays.contains(.histogram), tether.frame != nil {
                    HistogramOverlay(image: tether.frame)
                        .frame(width: 180, height: 90)
                        .position(x: rect.maxX - 100, y: rect.maxY - 55)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { point in
                guard rect.width > 0, rect.height > 0, rect.contains(point) else { return }
                tether.focus(atX: (point.x - rect.minX) / rect.width, y: (point.y - rect.minY) / rect.height)
            }
            .overlay { stateLayer }
            .overlay {
                if let id = tether.reviewShotID, let shot = tether.shots.first(where: { $0.id == id }) {
                    TetherReview(tether: tether, shot: shot)
                }
            }
        }
    }

    private func fit(_ size: CGSize?, in box: CGSize) -> CGRect {
        guard let size, size.width > 0, size.height > 0 else { return .zero }
        let scale = min(box.width / size.width, box.height / size.height)
        let w = size.width * scale, h = size.height * scale
        return CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
    }

    /// Says why the picture stopped moving.
    @ViewBuilder private var stateLayer: some View {
        if let attempt = tether.reconnectAttempt {
            notice {
                ProgressView().controlSize(.small)
                Text("Connection lost. Reconnecting (\(attempt))").bold()
                Text("Check that the camera is on and the hotspot is still up.").font(.system(size: 12))
                Button("Stop") { tether.cancelSearch() }
            }
        } else if let transfer = tether.transfer {
            notice {
                ProgressView().controlSize(.small)
                Text("Receiving \(transfer.label)").bold()
                HStack(spacing: 4) {
                    Text("Liveview is paused until it arrives.")
                    Text(transfer.started, style: .timer).monospacedDigit()
                }
                .font(.system(size: 12))
            }
        }
    }

    private func notice<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 6) { content() }
            .foregroundStyle(.white)
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.72)))
    }
}

/// Large look at a shot, with a click to see it at full pixels.
private struct TetherReview: View {
    @ObservedObject var tether: TetherSession
    let shot: TetherShot
    @State private var zoomed = false
    @State private var fullImage: NSImage?

    private var image: NSImage? { fullImage ?? shot.preview }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black
            if let image {
                if zoomed, let rep = image.representations.first {
                    ScrollView([.horizontal, .vertical]) {
                        Image(nsImage: image)
                            .resizable()
                            .frame(width: CGFloat(rep.pixelsWide), height: CGFloat(rep.pixelsHigh))
                    }
                    .onTapGesture { zoomed = false }
                } else {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                        .onTapGesture {
                            tether.keepReviewOpen()
                            zoomed = true
                        }
                }
            } else {
                Text("No preview for this shot").foregroundStyle(.white.opacity(0.6))
            }
            HStack(spacing: 8) {
                if shot.isStillArriving {
                    ProgressView().controlSize(.small)
                    Text(tether.saveTarget == .card ? "Preview" : "Preview, full file arriving")
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(0.8))
                }
                if let file = shot.files.first {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                }
                Button("Close") { tether.reviewShotID = nil }
            }
            .padding(10)
        }
        .task(id: shot.files.count) {
            guard let jpeg = shot.files.first(where: { $0.pathExtension == "JPG" }) else { return }
            fullImage = await Task.detached { NSImage(contentsOf: jpeg) }.value
        }
    }
}

private struct TetherFilmstrip: View {
    @ObservedObject var tether: TetherSession

    var body: some View {
        if !tether.shots.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(tether.shots) { shot in
                        Button { tether.review(shot.id) } label: {
                            ZStack {
                                Rectangle().fill(Color.white.opacity(0.08))
                                if let p = shot.preview {
                                    Image(nsImage: p).resizable().aspectRatio(contentMode: .fit)
                                } else {
                                    Text(shot.files.first?.pathExtension ?? "…")
                                        .font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(0.6))
                                }
                                if shot.isStillArriving { ProgressView().controlSize(.small) }
                                if shot.failed {
                                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                }
                            }
                            .frame(width: 72, height: 54)
                            .overlay(Rectangle().stroke(tether.reviewShotID == shot.id ? Color.yellow : .clear, lineWidth: 2))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 4)
            }
            .frame(height: 62)
        }
    }
}

/// An exposure control you can turn: scroll over it, click the arrows, or
/// select it and use the up and down keys.
private struct TetherDial: View {
    let control: XSDKControl
    let state: TetherSession.ControlState?
    let pending: Int?
    let isSelected: Bool
    let isBlocked: Bool
    let select: () -> Void
    let step: (Int) -> Void
    @State private var scrolled = 0.0

    private var canChange: Bool { (state?.options.count ?? 0) > 1 && !isBlocked }
    private var shown: Int? { pending ?? state?.value }

    var body: some View {
        VStack(spacing: 2) {
            Text(control.title).font(.system(size: 9, weight: .bold)).foregroundStyle(.white.opacity(0.6))
            HStack(spacing: 2) {
                arrow("chevron.left", -1)
                Text(shown.map(control.label) ?? "—")
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundStyle(pending == nil ? Color.white : Color.white.opacity(0.55))
                    .lineLimit(1).minimumScaleFactor(0.6)
                    .frame(width: 74)
                arrow("chevron.right", 1)
            }
            Text(caption).font(.system(size: 9)).foregroundStyle(.white.opacity(0.45))
        }
        .padding(.vertical, 6).padding(.horizontal, 4)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(canChange ? 0.11 : 0.04)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(isSelected ? Color.yellow.opacity(0.8) : Color.white.opacity(0.14), lineWidth: 1))
        .background(ScrollListener { delta in
            scrolled += delta
            if abs(scrolled) >= 12 {
                step(scrolled > 0 ? 1 : -1)
                scrolled = 0
            }
        })
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
    }

    private var caption: String {
        if state?.value == nil { return "not available" }
        if (state?.options.count ?? 0) < 2 { return "set on the camera" }
        return " "
    }

    private func arrow(_ symbol: String, _ delta: Int) -> some View {
        Button { step(delta) } label: {
            Image(systemName: symbol).font(.system(size: 10, weight: .bold)).frame(width: 16, height: 22)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white.opacity(canChange ? 0.8 : 0.2))
        .disabled(!canChange)
    }
}

private struct TetherInspector: View {
    @ObservedObject var tether: TetherSession
    let controls: [XSDKControl]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                section("Save to") {
                    Picker("", selection: Binding(get: { tether.saveTarget }, set: { tether.choose($0) })) {
                        ForEach(TetherSaveTarget.allCases) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    Text(tether.saveTarget.help)
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                    if tether.saveTarget != .card {
                        HStack {
                            Text(tether.saveFolder.lastPathComponent)
                                .font(.system(size: 11)).foregroundStyle(.white.opacity(0.85)).lineLimit(1)
                            Spacer()
                            Button("Change…") { tether.chooseFolder() }.controlSize(.small)
                            Button("Open") { NSWorkspace.shared.open(tether.saveFolder) }.controlSize(.small)
                        }
                    }
                }
                let exposure = available(.exposure)
                if !exposure.isEmpty { section("Exposure") { rows(exposure) } }
                let look = available(.look)
                if !look.isEmpty { section("Picture") { rows(look) } }
                section("Camera") {
                    Toggle("Lock the camera's own controls", isOn: $tether.lockCamera)
                        .toggleStyle(.checkbox)
                        .foregroundStyle(.white.opacity(0.85))
                        .help("Dials and buttons on the camera stop working while this is on.")
                }
            }
            .padding(12)
        }
        .background(Color.white.opacity(0.03))
    }

    /// Settings the camera does not answer for are left out rather than
    /// shown as dead rows.
    private func available(_ group: XSDKControl.Group) -> [XSDKControl] {
        controls.filter { $0.group == group && tether.controls[$0.id]?.value != nil }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased()).font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(0.5))
            content()
        }
    }

    private func rows(_ list: [XSDKControl]) -> some View {
        ForEach(list) { control in
            let state = tether.controls[control.id]
            let options = state?.options ?? []
            HStack {
                Text(control.title.capitalized).font(.system(size: 12)).foregroundStyle(.white.opacity(0.75))
                Spacer()
                let shown = tether.pending[control.id] ?? state?.value
                if options.count > 1 {
                    Menu(shown.map(control.label) ?? "—") {
                        ForEach(options, id: \.self) { value in
                            Button {
                                tether.set(control, to: value)
                            } label: {
                                if value == shown {
                                    Label(control.label(value), systemImage: "checkmark")
                                } else {
                                    Text(control.label(value))
                                }
                            }
                        }
                    }
                    .fixedSize()
                    .disabled(tether.isBlocked)
                } else {
                    Text(shown.map(control.label) ?? "—")
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.45))
                        .help("Set on the camera")
                }
            }
        }
    }
}
