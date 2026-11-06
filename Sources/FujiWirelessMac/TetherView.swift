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
    /// 1 to 5 stars, 0 none, -1 rejected.
    var rating = 0
}

/// What is kept of a shot on disk beside its files.
enum TetherSidecar {
    static func url(for shot: TetherShot) -> URL? {
        shot.files.first?.deletingPathExtension().appendingPathExtension("xmp")
    }

    static func rating(of files: [URL]) -> Int {
        guard let url = files.first?.deletingPathExtension().appendingPathExtension("xmp"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        return FujiShotSidecar.rating(in: text) ?? 0
    }
}

/// A frame around the picture for a crop the camera does not make itself.
/// These are the GFX aspect ratios; 4:3 is the whole sensor.
enum TetherCropMask: String, CaseIterable, Identifiable {
    case off, r3x2, r16x9, r65x24, r17x6, r1x1, r5x4, r4x5, r7x6
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "Full frame"
        case .r3x2: return "3:2"
        case .r16x9: return "16:9"
        case .r65x24: return "65:24"
        case .r17x6: return "17:6"
        case .r1x1: return "1:1"
        case .r5x4: return "5:4"
        case .r4x5: return "4:5"
        case .r7x6: return "7:6"
        }
    }
    var ratio: CGFloat? {
        switch self {
        case .off: return nil
        case .r3x2: return 3.0 / 2
        case .r16x9: return 16.0 / 9
        case .r65x24: return 65.0 / 24
        case .r17x6: return 17.0 / 6
        case .r1x1: return 1
        case .r5x4: return 5.0 / 4
        case .r4x5: return 4.0 / 5
        case .r7x6: return 7.0 / 6
        }
    }
}

/// A sequence on its way.
struct TetherRun: Equatable {
    let plan: FujiSequencePlan
    var done = 0
    var total: Int { plan.shots.count }
    var started = Date()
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

/// The picture, every frame. On its own so that only the image view redraws:
/// published from the session it rebuilt the whole window thirty times a second.
final class TetherLive: ObservableObject {
    @Published var frame: NSImage?
}

/// What follows the picture at a few updates a second.
final class TetherPulse: ObservableObject {
    @Published var fps = 0.0
    @Published var slowFrame: NSImage?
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
    let live = TetherLive()
    let pulse = TetherPulse()
    private var slowFrameAt = Date.distantPast
    /// Changes when the picture appears, goes, or changes shape; not per frame.
    @Published private(set) var frameSize: CGSize?
    private(set) var frame: NSImage? {
        get { live.frame }
        set {
            live.frame = newValue
            if frameSize != newValue?.size { frameSize = newValue?.size }
            let now = Date()
            if newValue == nil || now.timeIntervalSince(slowFrameAt) > 0.25 {
                slowFrameAt = now
                pulse.slowFrame = newValue
            }
        }
    }
    private(set) var fps: Double {
        get { pulse.fps }
        set { pulse.fps = newValue }
    }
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
    /// Held beside whatever is being reviewed.
    @Published var compareShotID: UUID?
    /// Laid over the liveview to line up the next frame.
    @Published var ghostShotID: UUID?
    @Published var ghostOpacity = 0.4
    @Published var cropMask: TetherCropMask {
        didSet { UserDefaults.standard.set(cropMask.rawValue, forKey: "tether.crop") }
    }
    @Published var plan: FujiSequencePlan {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(plan), forKey: "tether.plan") }
    }
    @Published private(set) var run: TetherRun?
    @Published private(set) var presets: [FujiPreset] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(presets), forKey: "tether.presets") }
    }
    @Published private(set) var locks: XSDKCamera.Locks?
    private var areaLimits: (h: ClosedRange<Int>, v: ClosedRange<Int>, size: ClosedRange<Int>)?
    @Published private(set) var lensName: String?
    @Published private(set) var firmware: String?
    @Published private(set) var macSpace: String?
    /// The Bulb exposure running, and when it ends.
    @Published private(set) var bulbEnds: Date?
    @Published var bulbSeconds: Int {
        didSet { UserDefaults.standard.set(bulbSeconds, forKey: "tether.bulb") }
    }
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
    /// Mac stays awake for a session: asleep, its network and the shoot end.
    private var awake: NSObjectProtocol?
    private var runTask: Task<Void, Never>?
    private var completedShots = 0
    private var lastArrival = Date.distantPast
    private var focusSteps = 0
    private var focusMoving = false
    private var diskWarned = false
    private var arrivalsAtRelease = 0
    private var lastWrite = Date.distantPast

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
        private var _optionsStale = true
        private var _manualFocus = false

        var manualFocus: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _manualFocus }
            set { lock.lock(); _manualFocus = newValue; lock.unlock() }
        }

        /// Something was written: what the camera allows may have changed.
        var optionsStale: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _optionsStale }
            set { lock.lock(); _optionsStale = newValue; lock.unlock() }
        }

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
        // Off USB there is no network to raise: a stand-in that is never started.
        self.hotspot = hotspot ?? (TetherLink.current == .usb ? TetherHotspot(demo: (.off, nil, nil)) : TetherHotspot())
        let d = UserDefaults.standard
        // Every session starts with PC priority; a toggle lasts that session.
        lockCamera = true
        artist = d.string(forKey: "tether.artist") ?? ""
        comment = d.string(forKey: "tether.comment") ?? ""
        copyright = d.string(forKey: "tether.copyright") ?? ""
        filenamePrefix = d.string(forKey: "tether.prefix") ?? ""
        autoReview = d.object(forKey: "tether.autoReview") as? Bool ?? true
        cropMask = d.string(forKey: "tether.crop").flatMap(TetherCropMask.init(rawValue:)) ?? .off
        plan = d.data(forKey: "tether.plan").flatMap { try? JSONDecoder().decode(FujiSequencePlan.self, from: $0) } ?? FujiSequencePlan()
        presets = d.data(forKey: "tether.presets").flatMap { try? JSONDecoder().decode([FujiPreset].self, from: $0) } ?? []
        bulbSeconds = d.object(forKey: "tether.bulb") as? Int ?? 60
        overlays = Set((d.stringArray(forKey: "tether.overlays") ?? ["histogram"]).compactMap(TetherOverlay.init(rawValue:)))
        saveFolder = d.url(forKey: "tether.folder")
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/FujiTether", isDirectory: true)
        shared.folder = saveFolder
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.disconnect()
                // Quitting must not outrun the camera getting its setting back.
                // The main run loop stays free: USB answers arrive through it,
                // so a plain wait here would starve the very calls it waits for.
                let end = Date().addingTimeInterval(4)
                while self?.closing.wait(timeout: .now()) == .timedOut, Date() < end {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                }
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
        guard searchTask == nil, camera == nil, !userStopped, !hotspot.isDemo || isUSB else { return }
        startSearch(reconnecting: false, quiet: true)
    }

    /// Searches again after a Disconnect, without leaving the instructions.
    func searchAgain() {
        userStopped = false
        searchInBackground()
    }

    var isUSB: Bool { TetherLink.current == .usb }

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
                let interface: FujiXSDK.Interface = self.isUSB ? .usb : !known.isEmpty && attempt % 2 == 0 ? .wifiIP(known) : .wifiLocal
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
        var lines = ["priority \((try? cam.priority()).map(String.init) ?? "?")",
                     "lens \(cam.lensName() ?? "?")",
                     "firmware \(cam.firmwareVersion() ?? "?")",
                     "release modes \(cam.releaseModes().map { String($0, radix: 16) })",
                     "locks \(cam.locks().map(String.init(describing:)) ?? "?")",
                     "limiter range \(cam.limiterRange())"]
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
            stayAwake(true)
            firmware = info.firmware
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
                let lens = cam.lensName()
                await self?.setLensName(lens)
            }
            return true
        }
    }

    private func setLensName(_ name: String?) { lensName = name }

    /// Idle sleep would take the network and the camera with it, in the middle
    /// of a sequence as easily as anywhere.
    private func stayAwake(_ on: Bool) {
        if on, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .idleDisplaySleepDisabled, .userInitiated],
                                                          reason: "Tethered session")
        } else if !on, let token = awake {
            ProcessInfo.processInfo.endActivity(token)
            awake = nil
        }
    }

    func disconnect() {
        userStopped = true
        stopSequence()
        stayAwake(false)
        shared.running = false
        searchTask?.cancel()
        reconnectAttempt = nil
        let cam = camera
        camera = nil
        closing.enter()
        Task.detached { [closing] in
            try? cam?.stopLiveView()
            if let cam { Self.releaseCamera(cam) }
            // The body's own dials work again once the session is over.
            try? cam?.setPriority(1)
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
        bulbEnds = nil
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
                return TetherShot(id: UUID(), preview: files.lazy.compactMap(Self.thumbnail).first, files: files,
                                  rating: TetherSidecar.rating(of: files))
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
        // Only forgotten once the camera has it; otherwise the next session retries.
        if (try? cam.restoreAutoPowerOff(original)) != nil { d.removeObject(forKey: "tether.autoPowerOriginal") }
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
        useFolder(url)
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
        var locks: XSDKCamera.Locks?
        var macFree: Int64?
        var started = Date()
        var areaLimits: (h: ClosedRange<Int>, v: ClosedRange<Int>, size: ClosedRange<Int>)?
    }

    private func startPump(_ cam: XSDKCamera) {
        shared.running = true
        let shared = self.shared
        let thread = Thread { [weak self] in
            var frames = 0, fpsStart = Date()
            var shotID: UUID?, shotStem = "", assembler = FujiShotAssembler()
            while shared.running {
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
                    if assembler.add(kind: info.kind.fileExtension, release: shared.releases, at: Date()) {
                        shotID = UUID()
                        shotStem = Self.stem()
                    }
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
        // Reading settings takes dozens of calls; on the picture's thread they
        // cost a third of the frames.
        let poll = Thread { [weak self] in
            var lastLook = Date.distantPast, lastCaps = Date.distantPast
            var lastEvery = Date.distantPast, lastStatus = Date.distantPast
            var first = true    // the panels fill in at once; the picture can wait
            var tick = 0
            while shared.running {
                let now = Date()
                tick += 1
                let look = now.timeIntervalSince(lastLook) > 5
                if look { lastLook = now }
                let caps = now.timeIntervalSince(lastCaps) > 6
                if caps { lastCaps = now }
                let every = shared.optionsStale || now.timeIntervalSince(lastEvery) > 15
                if every { lastEvery = now; shared.optionsStale = false }
                let status = now.timeIntervalSince(lastStatus) > 10
                if status { lastStatus = now }
                let snapshot = Self.read(cam, look: look || every, caps: caps, everyOption: every, status: status, hurry: first,
                                          dials: first || tick % 2 == 0, manual: shared.manualFocus, folder: shared.folder)
                first = false
                Task { @MainActor in self?.merge(snapshot) }
                Thread.sleep(forTimeInterval: 1)
            }
        }
        poll.name = "fuji.tether.poll"
        poll.start()
    }

    /// Calls cost 6 to 40 ms each on USB and capAperture 130, all taken from the
    /// picture. With PC priority the body cannot change the dials by itself, so
    /// they are read every other second and options on a slow beat. A write
    /// reads back what it touched at once.
    private nonisolated static func read(_ cam: XSDKCamera, look: Bool, caps: Bool, everyOption: Bool, status: Bool, hurry: Bool,
                                                  dials: Bool, manual: Bool, folder: URL) -> Snapshot {
        var s = Snapshot()
        // Each call waits its turn with the picture, and a thread in a tight
        // loop takes that lock nearly every time. The pauses hand it back.
        s.items = XSDKControl.all.filter { look || ($0.group == .exposure && dials) }.map { control in
            if !hurry { usleep(25_000) }
            return (control.id, try? control.read(cam), everyOption || (caps && control.group == .exposure) ? ((try? control.cap(cam)) ?? []) : nil)
        }
        if dials { s.buffered = try? cam.bufferedFrames() }
        if manual {
            s.focusPosition = try? cam.focusPosition()
            s.focusRange = cam.focusRange()
        }
        s.focusScale = cam.focusScale()
        s.faces = cam.faces()
        if dials { s.locks = cam.locks() }
        if look { s.focusArea = cam.focusArea() }
        if everyOption { s.areaLimits = cam.focusAreaLimits() }
        if status {
            s.battery = .some(cam.batteryPercent())
            s.cardSpace = .some(cam.cardSpace())
            s.shutterCount = cam.shutterCount()
            s.mediaStatus = cam.mediaStatus()
            s.macFree = Self.freeSpace(at: folder)
            // The SDK can drop liveview by itself; bring it back rather than
            // leave a frozen picture.
            if cam.isLiveViewOn() == false {
                s.liveViewOff = true
                try? cam.startLiveView()
            }
        }
        return s
    }

    private nonisolated static func freeSpace(at folder: URL) -> Int64? {
        // The folder may not exist yet; its volume is what counts.
        var url = folder
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url.deleteLastPathComponent() }
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    /// A full disk loses pictures: before that happens they stay on the card.
    private func checkDisk(_ free: Int64) {
        macSpace = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
        guard free < 2_000_000_000 else { diskWarned = false; return }
        if saveTarget != .card, cardProblem == nil {
            choose(.card)
            show("Mac disk almost full: saving to the card", .warn)
        } else if !diskWarned {
            show("Mac disk almost full", .warn)
        }
        diskWarned = true
    }

    private func merge(_ s: Snapshot) {
        // A pass takes seconds, so one begun before a write still holds the old
        // value: its values are dropped, or the dial would jump back.
        let stale = s.started < lastWrite
        for item in s.items {
            let value = stale ? controls[item.id]?.value ?? item.value : item.value
            controls[item.id] = ControlState(value: value, options: item.options ?? controls[item.id]?.options ?? [])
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
        if let l = s.locks { locks = l }
        if let a = s.areaLimits { areaLimits = a }
        shared.manualFocus = isManualFocus
        if let free = s.macFree { checkDisk(free) }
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
        if autoReview, run == nil, preview != nil { review(id, autoClose: true) }
    }

    private func shotFinished(_ id: UUID, _ url: URL?, _ full: NSImage?, failed: Bool) {
        transfer = nil
        completedShots += 1
        lastArrival = Date()
        guard let i = shots.firstIndex(where: { $0.id == id }) else { return }
        shots[i].isStillArriving = false
        if let url { shots[i].files.append(url) }
        if shots[i].preview == nil, let full {
            shots[i].preview = full
            if autoReview, run == nil, reviewShotID == nil { review(id, autoClose: true) }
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

    /// An interval leaves the settings open between frames; a bracket does not,
    /// because a value changed by hand would land in the middle of it.
    var isBlocked: Bool {
        transfer != nil || reconnectAttempt != nil || bulbEnds != nil || (run != nil && run?.plan.kind != .interval)
    }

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
            let result = await Task.detached { () -> (Int?, String?, [(String, Int)], [Int]?) in
                do {
                    // The body refuses a shutter in A and an aperture in S: the
                    // setting that was asked for wins and the mode follows.
                    if let mode = Self.modeAllowing(control.id, in: (try? cam.aeMode()) ?? 0),
                       let ae = XSDKControl.all.first(where: { $0.id == "ae" }) {
                        // Each mode remembers its own values, so what was just
                        // on screen is carried across.
                        let other = XSDKControl.all.first { $0.id == (control.id == "aperture" ? "shutter" : "aperture") }
                        let keep = other.flatMap { try? $0.read(cam) }
                        try cam.whenReady { try ae.write(cam, mode) }
                        if mode == 1, let other, let keep { try? cam.whenReady { try other.write(cam, keep) } }
                        await self.modeFollowed(mode, ae)
                    }
                    // Going to M, the exposure on screen comes along: M holds
                    // its own shutter and aperture from whenever it was last used.
                    let carried = control.id == "ae" && wanted == 1
                        ? XSDKControl.all.filter { ["shutter", "aperture"].contains($0.id) }.compactMap { c in (try? c.read(cam)).map { (c, $0) } }
                        : []
                    try cam.whenReady { try control.write(cam, wanted) }
                    for (dial, value) in carried { try? cam.whenReady { try dial.write(cam, value) } }
                    // A mode change moves the other dials too.
                    let dials = control.group == .exposure
                        ? XSDKControl.all.filter { $0.group == .exposure }.compactMap { c in (try? c.read(cam)).map { (c.id, $0) } }
                        : []
                    // Bulb is only on offer in M, and the user is about to look for it.
                    let shutters = control.id == "ae" ? try? cam.capShutter() : nil
                    return (try? control.read(cam), nil, dials, shutters)
                } catch { return (nil, error.localizedDescription, [], nil) }
            }.value
            for (id, value) in result.2 { controls[id]?.value = value }
            if let shutters = result.3 { controls["shutter"]?.options = shutters }
            if control.id == "quality" {
                // Adding a JPEG or HEIF opens image size and format.
                let opened = await Task.detached { () -> [(String, Int?, [Int])] in
                    XSDKControl.all.filter { ["imagesize", "imageformat"].contains($0.id) }
                        .map { ($0.id, try? $0.read(cam), (try? $0.cap(cam)) ?? []) }
                }.value
                for (id, value, options) in opened { controls[id] = ControlState(value: value, options: options) }
            }
            shared.optionsStale = true
            lastWrite = Date()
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

    /// XSDK AE modes: 1 M, 3 A, 4 S, 6 P. Nil when this setting is already free.
    private nonisolated static func modeAllowing(_ id: String, in mode: Int) -> Int? {
        switch (id, mode) {
        case ("aperture", 4): return 1
        case ("aperture", 6): return 3
        case ("shutter", 3): return 1
        case ("shutter", 6): return 4
        default: return nil
        }
    }

    private func modeFollowed(_ mode: Int, _ ae: XSDKControl) {
        controls["ae"]?.value = mode
        show("Mode changed to \(ae.label(mode))", .info)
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
    /// manual focus, so the camera goes there first. Steps that arrive while
    /// the lens is moving add up, so a scroll wheel does not queue a hundred calls.
    func nudgeFocus(steps: Int) {
        guard camera != nil, !isBlocked else { return }
        focusSteps += steps
        guard !focusMoving else { return }
        focusMoving = true
        Task {
            while focusSteps != 0, let cam = camera {
                let move = focusSteps
                focusSteps = 0
                if let failure = await moveFocus(cam, by: move) { show("Focus: \(failure)", .warn) }
            }
            focusMoving = false
        }
    }

    /// Positive is nearer; nil when the lens went where it was told.
    private func moveFocus(_ cam: XSDKCamera, by steps: Int) async -> String? {
        let manual = isManualFocus
        if !manual { controls["focus"]?.value = 1 }
        let result = await Task.detached { () -> (String?, (infinity: Int, near: Int, step: Int)?, XSDKCamera.FocusScale?) in
            if !manual {
                try? cam.setProp(0x2201, 1)
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            let range = cam.focusRange()
            let failure = Self.attempt {
                let at = try cam.focusPosition()
                let step = range?.step ?? 4
                let direction = (range?.near ?? 1) > (range?.infinity ?? 0) ? 1 : -1
                // The camera stops the lens at its own ends, which lie past the
                // range it reports: 485 to 1452 against 545 to 1343 on this body.
                try cam.whenReady { try cam.setFocusPosition(at + steps * step * direction) }
            }
            return (failure, range, cam.focusScale())
        }.value
        focusRange = result.1 ?? focusRange
        if let scale = result.2 { focusScale = scale }
        return result.0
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
        apply("Camera off") {
            Self.releaseCamera($0)
            try $0.powerOff()
        }
    }

    /// Every setting in the camera, to a file. The camera's own format.
    func backupCamera() {
        guard let cam = camera, !isBlocked else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "GFX100RF Settings.fujisettings"
        panel.directoryURL = saveFolder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        apply("Camera settings saved") { _ in try cam.backupSettings().write(to: url) }
    }

    func restoreCamera() {
        let panel = NSOpenPanel()
        panel.directoryURL = saveFolder
        panel.prompt = "Restore"
        guard panel.runModal() == .OK, let url = panel.url,
              confirmed("Replace every setting in the camera?", url.lastPathComponent, "Restore"),
              let data = try? Data(contentsOf: url) else { return }
        apply("Camera settings restored") { try $0.restoreSettings(data) }
    }

    // MARK: Locks, long exposure, white balance

    func toggle(_ lock: XSDKCamera.Lock) {
        guard let cam = camera, !isBlocked else { return }
        let on: Bool
        switch lock {
        case .exposure: on = !(locks?.exposure ?? false)
        case .focus: on = !(locks?.focus ?? false)
        case .whiteBalance: on = !(locks?.whiteBalance ?? false)
        }
        Task.detached { [weak self] in
            let failure = Self.attempt { try cam.whenReady { try cam.setLock(lock, on: on) } }
            let now = cam.locks()
            await self?.lockDone(now, failure)
        }
    }

    private func lockDone(_ now: XSDKCamera.Locks?, _ failure: String?) {
        if let now { locks = now }
        if let failure { show("Lock: \(failure)", .warn) }
    }

    /// With the shutter on Bulb, holds it open for `bulbSeconds`.
    func startBulb() {
        guard let cam = camera, !isShooting, !isBlocked, run == nil else { return }
        guard controls["shutter"]?.value == -1 else {
            show("Set the shutter to BULB first", .warn)
            return
        }
        let seconds = bulbSeconds
        shared.addRelease()
        bulbEnds = Date().addingTimeInterval(Double(seconds))
        Task.detached { [weak self] in
            var failure = Self.attempt { try cam.beginBulb() }
            if failure == nil {
                let end = Date().addingTimeInterval(Double(seconds))
                while Date() < end, await self?.bulbEnds != nil { try? await Task.sleep(nanoseconds: 100_000_000) }
                failure = Self.attempt { try cam.endBulb() }
            }
            await self?.bulbDone(failure)
        }
    }

    func stopBulb() { bulbEnds = nil }

    private func bulbDone(_ failure: String?) {
        bulbEnds = nil
        if let failure { show("Bulb: \(failure)", .error) }
    }

    /// Reads a grey card in front of the lens into the custom white balance.
    func measureWhiteBalance() {
        guard let cam = camera, !isBlocked else { return }
        Task.detached { [weak self] in
            do {
                let status = try cam.measureWhiteBalance()
                let text = status == 2 ? "White balance: too bright" : status == 3 ? "White balance: too dark" : "White balance measured"
                await self?.show(text, status == 2 || status == 3 ? .warn : .ok)
            } catch { await self?.show("White balance: \(error.localizedDescription)", .warn) }
        }
    }

    // MARK: Sequences

    func startSequence() {
        guard let cam = camera, run == nil, !isBlocked, !isShooting else { return }
        let plan = plan
        reviewShotID = nil
        run = TetherRun(plan: plan)
        let base = plan.kind == .exposure ? exposureBase() : nil
        if plan.kind == .exposure, base == nil {
            run = nil
            show("Bracketing needs a timed shutter or exposure compensation", .warn)
            return
        }
        runTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.runner(cam, base: base).run(plan)
            self.sequenceEnded(outcome)
        }
    }

    func stopSequence() { runTask?.cancel() }

    /// Bracket on the shutter in manual, on compensation otherwise.
    private func exposureBase() -> (control: XSDKControl, value: Int, options: [Int])? {
        let id = controls["ae"]?.value == 1 ? "shutter" : "ev"
        guard let control = XSDKControl.all.first(where: { $0.id == id }),
              let state = controls[id], let value = state.value, !state.options.isEmpty else { return nil }
        return (control, value, state.options)
    }

    private func runner(_ cam: XSDKCamera, base: (control: XSDKControl, value: Int, options: [Int])?) -> FujiSequenceRunner {
        FujiSequenceRunner(
            prepare: { [weak self] frame in
                if frame.focusMove != 0 {
                    if let failure = await self?.moveFocus(cam, by: -frame.focusMove) { throw TetherRunError(text: failure) }
                    try? await Task.sleep(nanoseconds: 300_000_000)    // the lens settles
                }
                guard let base else { return }
                let value = base.control.id == "shutter"
                    ? FujiSequencePlan.shutterValue(base: base.value, thirds: frame.evOffset, options: base.options)
                    : FujiSequencePlan.evValue(base: base.value, thirds: frame.evOffset, options: base.options)
                guard let value else { throw TetherRunError(text: "The camera has no setting that far out") }
                try await Task.detached { try cam.whenReady { try base.control.write(cam, value) } }.value
            },
            shoot: { [weak self] in
                await self?.markRelease()
                try await Task.detached { try cam.whenReady { _ = try cam.release() } }.value
            },
            arrived: { [weak self] in await self?.waitForArrival() ?? false },
            veto: { [weak self] in await self?.reasonToStop() },
            progress: { [weak self] done in await self?.setRunProgress(done) },
            finish: {
                // The bracket leaves the camera where it found it.
                if let base { try? await Task.detached { try cam.whenReady { try base.control.write(cam, base.value) } }.value }
            },
            now: { Date().timeIntervalSinceReferenceDate },
            sleep: { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) })
    }

    private func markRelease() {
        shared.addRelease()
        arrivalsAtRelease = completedShots
    }

    private func setRunProgress(_ done: Int) { run?.done = done }

    private func reasonToStop() -> String? {
        if reconnectAttempt != nil { return "Camera connection lost" }
        if (battery ?? 100) <= 3 { return "Battery almost empty" }
        return nil
    }

    /// True once every file of the frame is here: something arrived, and the
    /// camera has been quiet for a moment since, because RAW and JPEG come
    /// one after the other. Long exposures count against the wait.
    private func waitForArrival() async -> Bool {
        let exposure = controls["shutter"]?.value.map { Double(max(0, $0)) / 1_000_000 } ?? 0
        let deadline = Date().addingTimeInterval(120 + exposure)
        while Date() < deadline, !Task.isCancelled {
            if completedShots > arrivalsAtRelease, transfer == nil, buffered == 0, Date().timeIntervalSince(lastArrival) > 1 { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return Task.isCancelled
    }

    private func sequenceEnded(_ outcome: FujiSequenceRunner.Outcome) {
        run = nil
        runTask = nil
        switch outcome {
        case .finished(let n):
            show("Sequence done: \(n) frames", .ok)
            NSSound(named: "Glass")?.play()
        case .stopped(let n): show("Sequence stopped after \(n) frames", .info)
        case .failed(let n, let why):
            show("Sequence stopped after \(n) frames: \(why)", .error)
            NSSound(named: "Basso")?.play()
        }
    }

    // MARK: Presets

    /// The settings that make a picture look the way it does; not the ones
    /// that describe the session, like liveview or the lock button.
    private static let presetGroups: [XSDKControl.Group] = [.exposure, .shooting, .look]

    func savePreset(named name: String) {
        let clean = name.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return }
        var values: [String: Int] = [:]
        // What the mode decides by itself would only be refused coming back.
        let mode = controls["ae"]?.value
        let automatic: Set<String> = mode == 4 ? ["aperture"] : mode == 3 ? ["shutter"] : mode == 6 ? ["aperture", "shutter"] : []
        for control in XSDKControl.all where Self.presetGroups.contains(control.group) && control.id != "focus" && !automatic.contains(control.id) {
            if let state = controls[control.id], let value = state.value, !state.options.isEmpty { values[control.id] = value }
        }
        presets.removeAll { $0.name == clean }
        presets.append(FujiPreset(name: clean, values: values))
        presets.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        show("Preset \(clean) saved", .ok)
    }

    func deletePreset(_ preset: FujiPreset) { presets.removeAll { $0 == preset } }

    func apply(preset: FujiPreset) {
        guard let cam = camera, !isBlocked else { return }
        let current = controls.compactMapValues(\.value)
        let writes = preset.changes(from: current, order: XSDKControl.all.map(\.id))
            .compactMap { change in XSDKControl.all.first { $0.id == change.id }.map { ($0, change.value) } }
        guard !writes.isEmpty else { show("Already set", .info); return }
        Task.detached { [weak self] in
            var refused = 0
            var now: [(String, Int)] = []
            for (control, value) in writes {
                if (try? cam.whenReady { try control.write(cam, value) }) == nil { refused += 1 }
                if let read = try? control.read(cam) { now.append((control.id, read)) }
            }
            await self?.presetDone(preset, now, refused: refused, of: writes.count)
        }
    }

    private func presetDone(_ preset: FujiPreset, _ now: [(String, Int)], refused: Int, of total: Int) {
        for (id, value) in now { controls[id]?.value = value }
        lastWrite = Date()
        shared.optionsStale = true
        show(refused == 0 ? "\(preset.name) applied" : "\(preset.name): camera refused \(refused) of \(total)", refused == 0 ? .ok : .warn)
    }

    // MARK: Library

    func rate(_ id: UUID, _ rating: Int) {
        guard let i = shots.firstIndex(where: { $0.id == id }) else { return }
        let value = shots[i].rating == rating ? 0 : rating
        shots[i].rating = value
        guard let url = TetherSidecar.url(for: shots[i]) else { return }
        let existing = try? String(contentsOf: url, encoding: .utf8)
        try? FujiShotSidecar.updated(existing, rating: value).write(to: url, atomically: true, encoding: .utf8)
    }

    /// One shot along the strip from the one on screen.
    func reviewStep(_ delta: Int) {
        keepReviewOpen()
        guard let id = reviewShotID, let i = shots.firstIndex(where: { $0.id == id }) else { return }
        let next = i + delta
        if shots.indices.contains(next) { review(shots[next].id) }
    }

    /// To the Trash, so it can come back.
    func trash(_ id: UUID) {
        guard let i = shots.firstIndex(where: { $0.id == id }) else { return }
        let shot = shots[i]
        var urls = shot.files
        if let sidecar = TetherSidecar.url(for: shot), FileManager.default.fileExists(atPath: sidecar.path) { urls.append(sidecar) }
        for url in urls { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) }
        shots.remove(at: i)
        if reviewShotID == id { reviewShotID = shots.indices.contains(i) ? shots[i].id : shots.last?.id }
        if compareShotID == id { compareShotID = nil }
        if ghostShotID == id { ghostShotID = nil }
    }

    /// Everything with a star, copied to Selects for whoever picks it up.
    func copySelects() {
        let picked = shots.filter { $0.rating > 0 }.flatMap(\.files)
        guard !picked.isEmpty else { show("No rated shots", .info); return }
        let folder = saveFolder.appendingPathComponent("Selects", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var copied = 0
        for file in picked {
            let target = folder.appendingPathComponent(file.lastPathComponent)
            if fm.fileExists(atPath: target.path) || (try? fm.copyItem(at: file, to: target)) != nil { copied += 1 }
        }
        show("\(copied) files in Selects", .ok)
    }

    /// A folder of its own for a job, inside the current one.
    func newSession() {
        let alert = NSAlert()
        alert.messageText = "New session"
        alert.informativeText = "Shots go into a new folder inside \(saveFolder.lastPathComponent)."
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 260, height: 24))
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        field.stringValue = f.string(from: Date())
        alert.accessoryView = field
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = FujiShotFiles.sessionFolderName(field.stringValue)
        guard !name.isEmpty else { return }
        useFolder(saveFolder.appendingPathComponent(name, isDirectory: true))
    }

    private func useFolder(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        saveFolder = url
        shared.folder = url
        UserDefaults.standard.set(url, forKey: "tether.folder")
        reviewShotID = nil
        compareShotID = nil
        shots = []
        loadEarlierShots()
    }

    // MARK: Shooting

    func shoot() {
        guard let cam = camera, !isShooting, !isBlocked, run == nil else { return }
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

    var frameAspect: Double {
        guard let size = frameSize, size.height > 0 else { return 4.0 / 3 }
        return size.width / size.height
    }

    /// Tap on the picture: move the AF frame there, then focus.
    func focus(atX x: Double, y: Double) {
        guard let cam = camera, !isBlocked else { return }
        let (h, v) = FujiAFGrid.cell(x: x, y: y, aspect: frameAspect, h: areaLimits?.h ?? -6...6, v: areaLimits?.v ?? -4...4)
        afBox = (h, v)
        Task.detached { [weak self] in
            let failure = Self.attempt { try cam.whenReady { try cam.setFocusArea(h: h, v: v, size: 3) } }
            await self?.areaDone(failure)
        }
    }

    private func areaDone(_ failure: String?) {
        if let failure { show("AF frame: \(failure)", .warn) } else { autofocus() }
    }
}

struct TetherRunError: LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

// MARK: - Rendered scenes

/// States of the window that cannot be reached without a camera, so its look
/// can be judged from a PNG. Only `TetherRender` builds these.
enum TetherDemoScene: String, CaseIterable {
    case connect, cameraJoined, hotspotStarting, hotspotFailed, searching, shooting, review, transfer, reconnect
    case sequence, compare, crop, inspector
}

extension TetherSession {
    static func demo(_ scene: TetherDemoScene, photo: NSImage?) -> TetherSession {
        let status: TetherHotspot.Status = scene == .hotspotStarting ? .starting
            : scene == .hotspotFailed ? .failed("macOS refused host AP mode.") : .ready
        let up = status == .ready
        let s = TetherSession(hotspot: TetherHotspot(demo: (status, up ? "GFX Tether" : nil, up ? "192.168.77.1" : nil)))
        s.overlays = [.histogram]
        s.cropMask = .off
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
            "focus": (0x8002, [1, 0x8001, 0x8002]),
        ]
        for control in XSDKControl.all {
            let tone = ["highlight", "shadow", "color", "sharpness", "clarity"].contains(control.id)
            let f = fixed[control.id] ?? (tone ? (control.id == "shadow" ? -10 : 0, [-20, -10, 0, 10, 20, 30, 40].filter { $0 < 30 }) : (1, [1, 2, 3]))
            s.controls[control.id] = ControlState(value: f.0, options: f.1)
        }
        s.shots = (0..<7).map { i in
            let stem = URL(fileURLWithPath: "/tmp/GFX_20261105_1204\(i)")
            return TetherShot(id: UUID(), preview: photo, files: [stem.appendingPathExtension("RAF"), stem.appendingPathExtension("JPG")],
                              rating: [0, 4, 0, -1, 5, 0, 2][i])
        }
        s.lensName = "FUJINON 35mm F4"
        s.firmware = "1.10"
        s.macSpace = "412 GB"
        s.locks = XSDKCamera.Locks(exposure: true, focus: false, whiteBalance: false, bulb: false)
        s.presets = [FujiPreset(name: "Studio daylight", values: [:]), FujiPreset(name: "Window light", values: [:])]
        if scene == .sequence { s.run = TetherRun(plan: FujiSequencePlan(kind: .focus, frames: 12), done: 4) }
        if scene == .compare {
            s.reviewShotID = s.shots[1].id
            s.compareShotID = s.shots[4].id
        }
        if scene == .crop {
            s.cropMask = .r65x24
            s.ghostShotID = s.shots[2].id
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
