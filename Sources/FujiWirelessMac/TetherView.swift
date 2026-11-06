import AppKit
import FujiPTP
import ImageIO
import FujiXSDK
import SwiftUI

// Wireless tethered shooting through the FUJIFILM Camera Control SDK.
//
// The camera sits in WIRELESS TETHER SHOOTING FIXED on a shared network (a
// phone or Mac hotspot is enough) and offers its full control set.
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
    @Published private(set) var cardSpace: String?
    @Published private(set) var buffered = 0
    @Published private(set) var saveTarget: TetherSaveTarget = .macAndCard
    @Published private(set) var faces: [XSDKCamera.Face] = []
    @Published private(set) var shutterCount: Int?
    @Published private(set) var cardProblem: String?
    @Published private(set) var focusPosition: Int?
    @Published private(set) var focusScale: XSDKCamera.FocusScale?
    @Published private(set) var focusRange: (infinity: Int, near: Int, step: Int)?
    @Published var comment: String { didSet { UserDefaults.standard.set(comment, forKey: "tether.comment") } }
    @Published var artist: String { didSet { UserDefaults.standard.set(artist, forKey: "tether.artist") } }
    @Published var copyright: String { didSet { UserDefaults.standard.set(copyright, forKey: "tether.copyright") } }
    @Published var filenamePrefix: String { didSet { UserDefaults.standard.set(filenamePrefix, forKey: "tether.prefix") } }
    @Published var overlays: Set<TetherOverlay> {
        didSet { UserDefaults.standard.set(overlays.map(\.rawValue), forKey: "tether.overlays") }
    }
    @Published var autoReview: Bool {
        didSet { UserDefaults.standard.set(autoReview, forKey: "tether.autoReview") }
    }
    @Published private(set) var saveFolder: URL
    /// PC priority, so a dial on the body cannot veto what is set here. The
    /// user turns it off, not on.
    @Published var lockCamera: Bool {
        didSet {
            if lockCamera != oldValue { applyPriority() }
        }
    }
    /// The user pressed Disconnect or Cancel: stop reconnecting until they ask
    /// or the camera rejoins.
    @Published private(set) var userStopped = false
    private var slowSeconds = 0
    private var liveViewAdapted = false

    let hotspot: TetherHotspot
    private var camera: XSDKCamera?
    private var searchTask: Task<Void, Never>?
    private var writers: Set<String> = []
    private var reviewCloseTask: Task<Void, Never>?
    private let shared = PumpShared()
    private let closing = DispatchGroup()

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

    init(hotspot: TetherHotspot? = nil) {
        self.hotspot = hotspot ?? TetherHotspot()
        let d = UserDefaults.standard
        // Every session starts with PC priority; a toggle lasts that session.
        lockCamera = true
        artist = d.string(forKey: "tether.artist") ?? ""
        comment = d.string(forKey: "tether.comment") ?? ""
        copyright = d.string(forKey: "tether.copyright") ?? ""
        filenamePrefix = d.string(forKey: "tether.prefix") ?? ""
        autoReview = d.object(forKey: "tether.autoReview") as? Bool ?? true
        overlays = Set((d.stringArray(forKey: "tether.overlays") ?? ["histogram"]).compactMap(TetherOverlay.init(rawValue:)))
        saveFolder = d.url(forKey: "tether.folder")
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/FujiTether", isDirectory: true)
        shared.folder = saveFolder
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.disconnect()
                // Quitting must not outrun the camera getting its setting back.
                _ = self?.closing.wait(timeout: .now() + 1.5)
            }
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

    // MARK: Connecting

    func connect() {
        guard camera == nil else { return }
        userStopped = false
        searchTask?.cancel()
        searchTask = nil
        phase = .searching(attempt: 1)
        startSearch(reconnecting: false, quiet: false)
    }

    /// Looks for the camera behind the instructions, which stay on screen.
    /// This is what makes Connect unnecessary on any network.
    func searchInBackground() {
        guard searchTask == nil, camera == nil, !userStopped, !hotspot.isDemo else { return }
        startSearch(reconnecting: false, quiet: true)
    }

    /// The camera took an address from the Mac: it is here, whatever came before.
    func cameraJoined() {
        userStopped = false
        searchInBackground()
    }

    private func startSearch(reconnecting: Bool, quiet: Bool) {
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
                if reconnecting {
                    self.reconnectAttempt = attempt
                } else if !quiet {
                    self.phase = .searching(attempt: attempt)
                }
                // The camera's lease takes turns with the local search:
                // whichever the SDK answers to wins.
                let known = self.hotspot.cameraIP ?? ""
                let interface: FujiXSDK.Interface = !known.isEmpty && attempt % 2 == 0 ? .wifiIP(known) : .wifiLocal
                let found = await Task.detached { () -> Result<Int, Error> in
                    do { return .success(try FujiXSDK.detect(interface)) } catch { return .failure(error) }
                }.value
                switch found {
                case .success(let n) where n > 0:
                    if await self.open() { return }
                default:
                    break
                }
                attempt += 1
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            if !reconnecting, !quiet { self.phase = .idle }
        }
    }

    func cancelSearch() {
        userStopped = true
        searchTask?.cancel()
        if reconnectAttempt != nil { disconnect() }
    }

    /// One line per setting: what the SDK answers for it on this camera.
    private nonisolated static func reportControls(_ cam: XSDKCamera) {
        var lines = ["priority \((try? cam.priority()).map(String.init) ?? "?")"]
        for control in XSDKControl.all {
            var value = "-", options = "-"
            do { value = "\(try control.read(cam))" } catch { value = "ERR \(error.localizedDescription)" }
            do { options = "\(try control.cap(cam).count)" } catch { options = "ERR \(error.localizedDescription)" }
            lines.append("\(control.id): value \(value), options \(options)")
        }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/FujiWireless/controls.log")
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    /// Everything the camera should already be set to when shooting starts.
    private func sendCameraSetup(_ cam: XSDKCamera, media: Int?) {
        let record = saveTarget == .mac ? 4 : 1
        let artist = artist, copyright = copyright, prefix = filenamePrefix
        Task.detached {
            Self.reportControls(cam)
            if media != record { try? cam.setMediaRecord(record) }
            try? cam.whenReady { try cam.setClock(to: Date()) }
            if !artist.isEmpty { try? cam.whenReady { try cam.setArtist(artist) } }
            if !copyright.isEmpty { try? cam.whenReady { try cam.setCopyright(copyright) } }
            if prefix.count == 4 { try? cam.whenReady { try cam.setFilenamePrefix(prefix) } }
        }
    }

    private func open() async -> Bool {
        let cam = XSDKCamera()
        let priority = lockCamera ? 2 : 1
        let opened = await Task.detached { () -> Result<(XSDKCamera.Info, Int?), Error> in
            do {
                let info = try cam.open()
                try? cam.setPriority(priority)
                try? cam.startLiveView()
                Self.holdCameraAwake(cam)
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
                saveTarget = saved ?? (media == 4 ? .mac : .macAndCard)
                shared.previewOnly = saveTarget == .card
                sendCameraSetup(cam, media: media)
            } else {
                reconnectAttempt = nil
                show("Reconnected", .ok)
            }
            try? FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
            loadEarlierShots()
            startPump(cam)
            Task.detached { [weak self] in
                let range = cam.focusRange()
                await self?.setFocusRange(range)
            }
            return true
        }
    }

    func disconnect() {
        userStopped = true
        shared.running = false
        searchTask?.cancel()
        reconnectAttempt = nil
        let cam = camera
        camera = nil
        closing.enter()
        Task.detached { [closing] in
            if let cam { Self.releaseCamera(cam) }
            try? cam?.stopLiveView()
            cam?.close()
            closing.leave()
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

    private func setFocusRange(_ range: (infinity: Int, near: Int, step: Int)?) { focusRange = range }

    /// The folder's last shots, so the filmstrip carries on from the last session.
    private func loadEarlierShots() {
        guard shots.isEmpty else { return }
        let folder = saveFolder
        Task.detached { [weak self] in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            let groups = FujiShotFiles.group(names).prefix(30)
            let earlier = groups.map { group -> TetherShot in
                let files = group.map { folder.appendingPathComponent($0) }
                return TetherShot(id: UUID(), preview: files.lazy.compactMap(Self.thumbnail).first, files: files)
            }
            await self?.restore(Array(earlier))
        }
    }

    private func restore(_ earlier: [TetherShot]) {
        shots += earlier.prefix(max(0, 60 - shots.count))
    }

    private nonisolated static func thumbnail(_ url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 360,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: .zero)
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
        startSearch(reconnecting: true, quiet: false)
    }

    /// The camera's own value is kept on disk, and only the first time: after
    /// a crash the camera already reads Off, and that must not become "original".
    private nonisolated static func holdCameraAwake(_ cam: XSDKCamera) {
        guard let original = cam.holdAwake() else { return }
        let d = UserDefaults.standard
        if d.object(forKey: "tether.autoPowerOriginal") == nil { d.set(original, forKey: "tether.autoPowerOriginal") }
    }

    private nonisolated static func releaseCamera(_ cam: XSDKCamera) {
        let d = UserDefaults.standard
        guard let original = d.object(forKey: "tether.autoPowerOriginal") as? Int else { return }
        cam.restoreAutoPowerOff(original)
        d.removeObject(forKey: "tether.autoPowerOriginal")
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
        var cardSpace: String??
        var focusRange: (infinity: Int, near: Int, step: Int)?
        var buffered: Int?
        var shutterCount: Int?
        var mediaStatus: Int?
        var liveViewOff = false
        var focusArea: (h: Int, v: Int)?
        var focusPosition: Int?
        var focusScale: XSDKCamera.FocusScale?
        var faces: [XSDKCamera.Face]?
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
        s.focusPosition = try? cam.focusPosition()
        s.focusScale = cam.focusScale()
        if (try? cam.getProp(0x2202)) == 1 { s.focusRange = cam.focusRange() }
        s.faces = cam.faces()
        if look { s.focusArea = cam.focusArea() }
        if status {
            s.battery = .some(cam.batteryPercent())
            s.cardSpace = .some(cam.cardSpace())
            s.shutterCount = cam.shutterCount()
            s.mediaStatus = cam.mediaStatus()
            // The SDK can drop liveview by itself; bring it back rather than
            // leave a frozen picture.
            if cam.isLiveViewOn() == false {
                s.liveViewOff = true
                try? cam.startLiveView()
            }
        }
        return s
    }

    private func merge(_ s: Snapshot) {
        for item in s.items {
            controls[item.id] = ControlState(value: item.value, options: item.options ?? controls[item.id]?.options ?? [])
        }
        if let b = s.battery { battery = b }
        if let c = s.cardSpace { cardSpace = c }
        if let r = s.focusRange { focusRange = r }
        if let b = s.buffered { buffered = b }
        if let c = s.shutterCount { shutterCount = c }
        if let m = s.mediaStatus {
            cardProblem = XSDKValues.mediaProblem(m)
            // Pictures must land somewhere: without a usable card, on the Mac.
            if cardProblem != nil, m != 8, saveTarget != .mac {
                choose(.mac)
                show("\(cardProblem ?? "Card problem"): saving to the Mac", .warn)
            }
        }
        if let a = s.focusArea, !isFocusing { afBox = a }
        if let p = s.focusPosition { focusPosition = p }
        if let f = s.focusScale { focusScale = f }
        if let f = s.faces { faces = f }
        adaptLiveView()
        if s.liveViewOff { show("Liveview restarted", .info) }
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
                    try cam.whenReady { try control.write(cam, wanted) }
                    return (try? control.read(cam), nil)
                } catch { return (nil, error.localizedDescription) }
            }.value
            if pending[control.id] != wanted { continue }    // a newer target arrived
            pending[control.id] = nil
            if let error = result.1 {
                show("\(control.title): \(error)", .warn)
            } else {
                if let now = result.0 { controls[control.id]?.value = now }
                if result.0 != wanted, !lockCamera {
                    // The body kept its value: take priority and send it again.
                    lockCamera = true
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    pending[control.id] = wanted
                    continue
                }
                if result.0 != wanted {
                    show("\(control.title): the camera kept \(result.0.map(control.label) ?? "its value"). Check its dial.", .warn)
                }
            }
        }
    }

    /// A slow link is answered with a smaller stream: quality first, then size.
    private func adaptLiveView() {
        guard transfer == nil, fps > 0, !liveViewAdapted else { return }
        slowSeconds = fps < 8 ? slowSeconds + 1 : 0
        guard slowSeconds >= 6 else { return }
        liveViewAdapted = true    // once a session: each change interrupts the picture
        slowSeconds = 0
        for id in ["livequality", "livesize"] {
            guard let control = XSDKControl.all.first(where: { $0.id == id }),
                  let state = controls[id], let value = state.value,
                  let i = state.options.firstIndex(of: value), i + 1 < state.options.count else { continue }
            set(control, to: state.options[i + 1])
            show("Slow connection: liveview \(control.displayName.lowercased()) lowered", .info)
            return
        }
    }

    // MARK: Focus and picture aids

    var isManualFocus: Bool { controls["focus"]?.value == 1 }

    /// Moves the lens from where it is. The position and range only exist in
    /// manual focus, so the camera goes there first.
    func nudgeFocus(steps: Int) {
        guard let cam = camera, !isBlocked else { return }
        let manual = isManualFocus
        if !manual { controls["focus"]?.value = 1 }
        Task.detached { [weak self] in
            if !manual {
                try? cam.setProp(0x2201, 1)
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            let range = cam.focusRange()
            await self?.setFocusRange(range)
            let failure = Self.attempt {
                let at = try cam.focusPosition()
                let step = range?.step ?? 4
                let direction = (range?.near ?? 1) > (range?.infinity ?? 0) ? 1 : -1
                var target = at + steps * step * direction
                if let range { target = min(max(range.infinity, range.near), max(min(range.infinity, range.near), target)) }
                try cam.setFocusPosition(target)
            }
            if let failure { await self?.show("Focus: \(failure)", .warn) }
            if let scale = cam.focusScale() { await self?.setFocusScale(scale) }
        }
    }

    private func setFocusScale(_ scale: XSDKCamera.FocusScale) { focusScale = scale }

    func stepZoom(_ delta: Int) {
        if let zoom = XSDKControl.all.first(where: { $0.id == "livezoom" }) { step(zoom, by: delta) }
    }

    func setClock() { apply("Camera clock set") { try $0.setClock(to: Date()) } }
    func applyArtist() { let text = artist; apply("Artist saved") { try $0.setArtist(text) } }
    func applyComment() { let text = comment; apply("Comment saved") { try $0.setComment(text) } }
    func applyCopyright() { let text = copyright; apply("Copyright saved") { try $0.setCopyright(text) } }

    /// Four capitals or digits, as the camera's own EDIT FILE NAME screen allows.
    func applyFilenamePrefix() {
        let clean = String(filenamePrefix.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(4))
        filenamePrefix = clean
        guard clean.count == 4 else {
            show("A file name prefix is four letters or digits", .warn)
            return
        }
        apply("File name prefix saved") { try $0.setFilenamePrefix(clean) }
    }

    private func apply(_ done: String, _ body: @escaping @Sendable (XSDKCamera) throws -> Void) {
        guard let cam = camera, !isBlocked else { return }
        Task.detached { [weak self] in
            let failure = Self.attempt { try body(cam) }
            await self?.show(failure ?? done, failure == nil ? .ok : .warn)
        }
    }

    /// Erasing and resetting cannot be undone, so these ask first.
    private func confirmed(_ title: String, _ detail: String, _ action: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .critical
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func formatCard() {
        guard confirmed("Format the card?", "Every picture on the card in the camera will be erased.", "Format") else { return }
        apply("Card formatted") { try $0.formatCard() }
    }

    func resetShootingSettings() {
        guard confirmed("Reset the shooting menu?", "The camera's shooting menu goes back to its defaults.", "Reset") else { return }
        apply("Shooting menu reset") { try $0.resetSettings(menu: 1) }
    }

    func turnOffCamera() {
        guard confirmed("Turn the camera off?", "The session ends here.", "Turn Off") else { return }
        apply("Camera off") { try $0.powerOff() }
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
            let failure = Self.attempt { try cam.whenReady { try cam.setFocusArea(h: Int(h), v: Int(v), size: 3) } }
            await self?.areaDone(failure)
        }
    }

    private func areaDone(_ failure: String?) {
        if let failure { show("AF frame: \(failure)", .warn) } else { autofocus() }
    }
}

// MARK: - Rendered scenes

/// States of the window that cannot be reached without a camera, so its look
/// can be judged from a PNG. Only `TetherRender` builds these.
enum TetherDemoScene: String, CaseIterable {
    case connect, cameraJoined, hotspotStarting, hotspotFailed, searching, shooting, review, transfer, reconnect
}

extension TetherSession {
    static func demo(_ scene: TetherDemoScene, photo: NSImage?) -> TetherSession {
        let status: TetherHotspot.Status = scene == .hotspotStarting ? .starting
            : scene == .hotspotFailed ? .failed("macOS refused host AP mode.") : .ready
        let up = status == .ready
        let s = TetherSession(hotspot: TetherHotspot(demo: (status, up ? "GFX Tether" : nil, up ? "192.168.77.1" : nil)))
        s.overlays = [.histogram]
        switch scene {
        case .connect, .hotspotStarting, .hotspotFailed: return s
        case .cameraJoined:
            s.hotspot.demoCameraJoined("192.168.77.23")
            return s
        case .searching:
            s.phase = .searching(attempt: 4)
            return s
        default: break
        }
        s.phase = .connected("GFX100RF")
        s.frame = photo
        s.fps = 24
        s.battery = 82
        s.cardSpace = "38.6 GB"
        s.afBox = (1, 1)
        s.shutterCount = 18342
        s.focusRange = (0, 4000, 4)
        s.focusPosition = 1500
        s.focusScale = XSDKCamera.FocusScale(current: 0.46, near: 0.40, far: 0.55)
        s.faces = [XSDKCamera.Face(x: 0.40, y: 0.42, width: 0.07, height: 0.11, isEye: false, isSelected: true)]
        s.afState = .locked
        let fixed: [String: (Int, [Int])] = [
            "ae": (1, [1, 3, 4, 6]),
            "shutter": (4000, [500, 1000, 2000, 4000, 8000, 16000, 33333]),
            "aperture": (280, [280, 320, 350, 400, 450, 500, 560, 800, 1100, 1600]),
            "iso": (400, [80, 100, 200, 400, 800, 1600, 3200, 6400, 12800]),
            "ev": (10, Array(stride(from: -30, through: 30, by: 10))),
        ]
        for control in XSDKControl.all {
            let tone = ["highlight", "shadow", "color", "sharpness", "clarity"].contains(control.id)
            let f = fixed[control.id] ?? (tone ? (control.id == "shadow" ? -10 : 0, [-20, -10, 0, 10, 20, 30, 40].filter { $0 < 30 }) : (1, [1, 2, 3]))
            s.controls[control.id] = ControlState(value: f.0, options: f.1)
        }
        s.shots = (0..<7).map { i in
            let stem = URL(fileURLWithPath: "/tmp/GFX_20261105_1204\(i)")
            return TetherShot(id: UUID(), preview: photo, files: [stem.appendingPathExtension("RAF"), stem.appendingPathExtension("JPG")])
        }
        if scene == .review { s.reviewShotID = s.shots[1].id }
        if scene == .transfer {
            s.shots[0].isStillArriving = true
            s.transfer = Transfer(label: "RAF · 104 MB", started: Date().addingTimeInterval(-4))
        }
        if scene == .reconnect { s.reconnectAttempt = 3 }
        return s
    }
}
