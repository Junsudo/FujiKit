import AppKit
import CoreImage
import FujiPTP
import ImageIO
import FujiXSDK
import FujiMake
import SwiftUI
import UserNotifications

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
    case mac, macAndCard, jpegHere, card
    var id: String { rawValue }
    var label: String {
        switch self {
        case .mac: return "Mac"
        case .macAndCard: return "Mac + card"
        case .jpegHere: return "JPEG here, RAW on card"
        case .card: return "Card (preview here)"
        }
    }
    var help: String {
        switch self {
        case .mac: return "Files come to this Mac and are not written to the card."
        case .macAndCard: return "Files are written to the card and sent to this Mac. Liveview pauses while each one arrives."
        case .jpegHere: return "Everything is written to the card; only the JPEG or HEIF comes here. Over Wi-Fi a RAW takes most of a minute, a JPEG seconds."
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
    case off, r3x2, r16x9, r65x24, r17x6, r1x1, r5x4, r4x5, r7x6, custom
    /// Any shape, typed in: width and height, kept between sessions.
    static var customShape: (w: Double, h: Double) {
        get {
            let d = UserDefaults.standard
            return (d.object(forKey: "tether.customW") as? Double ?? 2, d.object(forKey: "tether.customH") as? Double ?? 1)
        }
        set {
            UserDefaults.standard.set(newValue.w, forKey: "tether.customW")
            UserDefaults.standard.set(newValue.h, forKey: "tether.customH")
        }
    }
    private static func trim(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.2g", v) }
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
        case .custom: return "\(Self.trim(Self.customShape.w)):\(Self.trim(Self.customShape.h))"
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
        case .custom: return CGFloat(Self.customShape.w / max(0.01, Self.customShape.h))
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

/// What the decoder works into each frame.
struct TetherEffects: Sendable {
    var peaking = false, zebra = false, shadow = false
    var peakColor: CIColor?
    var peakHigh = false
}

/// The picture, every frame. On its own so that only the image view redraws:
/// published from the session it rebuilt the whole window thirty times a second.
final class TetherLive {
    /// The picture goes straight into this layer: no view rebuilds per frame,
    /// no decoding on the main thread.
    let layer: CALayer = {
        let l = CALayer()
        l.contentsGravity = .resize
        l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        l.magnificationFilter = .linear
        return l
    }()
    var frame: NSImage?
    var image: CGImage?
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
            let cg = newValue?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            live.image = cg
            live.layer.contents = cg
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
    /// A layout or reference picture from a file, laid over the liveview.
    @Published private(set) var overlayFile: NSImage?
    @Published var keywords: String { didSet { UserDefaults.standard.set(keywords, forKey: "tether.keywords") } }
    @Published var caption: String { didSet { UserDefaults.standard.set(caption, forKey: "tether.caption") } }
    /// Barcodes and QR codes read through the lens name the next shots.
    @Published var scanCodes = false { didSet { startMeter() } }
    @Published private(set) var code: String?
    /// The loupe's sharpness for subjects without stars: higher is sharper.
    @Published private(set) var sharpness: Double?
    @Published private(set) var sharpHistory: [Double] = []
    @Published var cropMask: TetherCropMask {
        didSet { UserDefaults.standard.set(cropMask.rawValue, forKey: "tether.crop") }
    }
    @Published var plan: FujiSequencePlan {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(plan), forKey: "tether.plan") }
    }
    @Published private(set) var run: TetherRun?
    /// The files of the last sequence, one per frame, for a movie or a stack.
    @Published private(set) var lastRun: (kind: FujiSequencePlan.Kind, files: [URL])?
    /// A movie or stack being made, and how far along.
    @Published private(set) var making: (title: String, done: Double)?
    @Published private(set) var presets: [FujiPreset] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(presets), forKey: "tether.presets") }
    }
    @Published private(set) var locks: XSDKCamera.Locks?
    /// XSDK_MODE as the camera reports it; 0x100 and up is movie.
    @Published private(set) var cameraMode: Int?
    @Published private(set) var recording: XSDKCamera.Recording?
    @Published private(set) var recordSeconds: Int?
    @Published private(set) var remainingSeconds: Int?
    var isMovie: Bool { (cameraMode ?? 0) >= 0x100 }
    /// Movie mode: L and R peak and hold blocks, 0 to 20; -1 hidden.
    @Published private(set) var micLevels: [Int]?
    @Published private(set) var timecode: String?
    /// 1 none, 2 caution, 3 warning.
    @Published private(set) var heatWarning: Int?
    @Published var cameraName: String { didSet { UserDefaults.standard.set(cameraName, forKey: "tether.cameraName") } }
    private var areaLimits: (h: ClosedRange<Int>, v: ClosedRange<Int>, size: ClosedRange<Int>)?
    @Published private(set) var lensName: String?
    @Published private(set) var firmware: String?
    @Published private(set) var macSpace: String?
    /// The Bulb exposure running, and when it ends.
    @Published private(set) var bulbEnds: Date?
    /// Night sky: manual focus at the remembered star position, the AF lamp
    /// off, a red window, and the star meter on.
    @Published private(set) var astro = false
    /// Where stars were sharp last time, for this camera.
    @Published private(set) var starFocus: Int?
    /// A magnified patch of liveview, where stars are measured.
    @Published var loupe = false
    @Published private(set) var star: FujiStarFocus.Reading?
    @Published private(set) var starHistory: [Double] = []
    /// What a scan is doing, while it runs.
    @Published private(set) var scanning: String?
    private var beforeAstro: (focus: Int?, lamp: Int?)
    private var scalePairs: [(position: Int, scale: Double)] = []
    private var focusTarget: Int?
    private var meterTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    /// Settings kept at the top of the panel, by id.
    @Published private(set) var pinned: [String] {
        didSet { UserDefaults.standard.set(pinned, forKey: "tether.pinned") }
    }
    private var liveViewPaused = false
    enum Naming: String, CaseIterable { case time, session, code }
    /// Date and time, or the session's name and a running number.
    @Published var naming: Naming {
        didSet {
            UserDefaults.standard.set(naming.rawValue, forKey: "tether.naming")
            applyNaming()
        }
    }
    @Published private(set) var backupFolder: URL?
    @Published private(set) var backupProblem: String?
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
        didSet {
            UserDefaults.standard.set(overlays.map(\.rawValue), forKey: "tether.overlays")
            refreshEffects()
        shared.backup = backupFolder
        applyNaming()
        }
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
    private var lastRunID: Date?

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
        private var _skipRaw = false
        /// RAW stays on the card; only the JPEG or HEIF comes across.
        var skipRaw: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _skipRaw }
            set { lock.lock(); _skipRaw = newValue; lock.unlock() }
        }
        let metrics = TetherMetrics()
        private var _naming = (template: "GFX_{date}_{time}", name: "", number: 1, dark: false)
        /// How the next shot is named, and the running count for `{n}`.
        var naming: (template: String, name: String, number: Int, dark: Bool) {
            get { lock.lock(); defer { lock.unlock() }; return _naming }
            set { lock.lock(); _naming = newValue; lock.unlock() }
        }
        func nextStem() -> String {
            lock.lock(); defer { lock.unlock() }
            let stem = FujiShotFiles.stem(_naming.template, name: _naming.name, number: _naming.number, date: Date(), dark: _naming.dark)
            if _naming.template.contains("{n}") { _naming.number += 1 }
            return stem
        }
        private var _backup: URL?
        /// A second folder every file is copied to.
        var backup: URL? {
            get { lock.lock(); defer { lock.unlock() }; return _backup }
            set { lock.lock(); _backup = newValue; lock.unlock() }
        }
        private var _manualFocus = false

        var manualFocus: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _manualFocus }
            set { lock.lock(); _manualFocus = newValue; lock.unlock() }
        }

        private var _pollState = FujiPollSchedule.State()
        private var _shotArrived = false
        /// What the screen and the camera are doing, for the polling schedule.
        var pollState: FujiPollSchedule.State {
            get { lock.lock(); defer { lock.unlock() }; return _pollState }
            set { lock.lock(); _pollState = newValue; lock.unlock() }
        }
        func shotArrived() { lock.lock(); _shotArrived = true; lock.unlock() }
        func takeShotArrived() -> Bool { lock.lock(); defer { _shotArrived = false; lock.unlock() }; return _shotArrived }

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

        private var _effects = TetherEffects()
        /// Picture aids worked in while decoding, off the main thread.
        var effects: TetherEffects {
            get { lock.lock(); defer { lock.unlock() }; return _effects }
            set { lock.lock(); _effects = newValue; lock.unlock() }
        }

        /// Frames read so far. Polling waits for the next one before each call,
        /// so its calls fall in the gap after a frame rather than in front of one.
        private let gapSignal = NSCondition()
        private var frameCount = 0
        func frameRead() {
            gapSignal.lock(); frameCount += 1; gapSignal.broadcast(); gapSignal.unlock()
        }
        func waitForGap() {
            gapSignal.lock()
            let seen = frameCount
            let limit = Date().addingTimeInterval(0.06)    // no liveview: do not wait for it
            while frameCount == seen, gapSignal.wait(until: limit) {}
            gapSignal.unlock()
        }
    }

    private let decodeQueue = DispatchQueue(label: "fuji.tether.decode", qos: .userInteractive)
    private var metricsTask: Task<Void, Never>?

    init(hotspot: TetherHotspot? = nil) {
        // Off USB there is no network to raise: a stand-in that is never started.
        self.hotspot = hotspot ?? (TetherLink.current == .usb ? TetherHotspot(demo: (.off, nil, nil)) : TetherHotspot())
        let d = UserDefaults.standard
        // Every session starts with PC priority; a toggle lasts that session.
        lockCamera = true
        artist = d.string(forKey: "tether.artist") ?? ""
        keywords = d.string(forKey: "tether.keywords") ?? ""
        cameraName = d.string(forKey: "tether.cameraName") ?? ""
        caption = d.string(forKey: "tether.caption") ?? ""
        comment = d.string(forKey: "tether.comment") ?? ""
        copyright = d.string(forKey: "tether.copyright") ?? ""
        filenamePrefix = d.string(forKey: "tether.prefix") ?? ""
        autoReview = d.object(forKey: "tether.autoReview") as? Bool ?? true
        cropMask = d.string(forKey: "tether.crop").flatMap(TetherCropMask.init(rawValue:)) ?? .off
        plan = d.data(forKey: "tether.plan").flatMap { try? JSONDecoder().decode(FujiSequencePlan.self, from: $0) } ?? FujiSequencePlan()
        presets = d.data(forKey: "tether.presets").flatMap { try? JSONDecoder().decode([FujiPreset].self, from: $0) } ?? []
        bulbSeconds = d.object(forKey: "tether.bulb") as? Int ?? 60
        pinned = d.stringArray(forKey: "tether.pinned") ?? []
        grid = d.string(forKey: "tether.grid").flatMap(TetherGrid.init(rawValue:)) ?? .thirds
        gridColor = d.string(forKey: "tether.gridColor").flatMap(TetherGridColor.init(rawValue:)) ?? .white
        naming = d.string(forKey: "tether.naming").flatMap(Naming.init(rawValue:)) ?? .time
        backupFolder = d.url(forKey: "tether.backup")
        starFocus = d.object(forKey: "tether.starFocus") as? Int
        beforeAstro = (nil, nil)
        overlays = Set((d.stringArray(forKey: "tether.overlays") ?? ["histogram"]).compactMap(TetherOverlay.init(rawValue:)))
        saveFolder = d.url(forKey: "tether.folder")
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/FujiTether", isDirectory: true)
        shared.folder = saveFolder
        refreshEffects()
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
                     "limiter range \(cam.limiterRange())",
                     "crop frame \(cam.cropFrame().map { "\($0)" } ?? "?")"]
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
                shared.skipRaw = saveTarget == .jpegHere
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
                if let note = Self.syncClock(cam, always: false) { await self?.show(note, .info) }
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
        metricsTask?.cancel()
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
            // Newest written first: names no longer sort by time.
            func written(_ group: [String]) -> Date {
                group.compactMap { (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent($0).path))?[.modificationDate] as? Date }
                    .max() ?? .distantPast
            }
            let groups = FujiShotFiles.group(names).sorted { written($0) > written($1) }.prefix(30)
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
    /// Over USB the camera stays awake for good: once asleep it leaves the bus
    /// and nothing on the Mac can wake it, so AUTO POWER OFF is left Off. Over
    /// Wi-Fi the body's own setting comes back when the session ends.
    private nonisolated static func holdCameraAwake(_ cam: XSDKCamera) {
        guard let original = cam.holdAwake() else { return }
        if TetherLink.current == .usb {
            UserDefaults.standard.removeObject(forKey: "tether.autoPowerOriginal")
            return
        }
        let d = UserDefaults.standard
        if d.object(forKey: "tether.autoPowerOriginal") == nil { d.set(original, forKey: "tether.autoPowerOriginal") }
    }

    private nonisolated static func releaseCamera(_ cam: XSDKCamera) {
        guard TetherLink.current != .usb else { return }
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
        shared.skipRaw = target == .jpegHere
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
            shared.skipRaw = previous == .jpegHere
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
        var mode: Int?
        var recording: XSDKCamera.Recording?
        var recordSeconds: Int?
        var remainingSeconds: Int?
        var mic: [Int]?
        var timecode: String?
        var heat: Int?
    }

    private func startPump(_ cam: XSDKCamera) {
        shared.running = true
        let shared = self.shared
        startMetrics(cam)
        let decode = decodeQueue
        let thread = Thread { [weak self] in
            var frames = 0, fpsStart = Date()
            var shotID: UUID?, shotStem = "", assembler = FujiShotAssembler()
            while shared.running {
                do {
                    guard let info = try cam.peekImage() else {
                        usleep(2_000)
                        continue
                    }
                    if info.kind == .live {
                        let data = try cam.readImage(size: info.size)
                        let arrived = DispatchTime.now().uptimeNanoseconds
                        shared.frameRead()
                        shared.metrics.frame()
                        frames += 1
                        let elapsed = Date().timeIntervalSince(fpsStart)
                        if elapsed >= 1 {
                            let rate = Double(frames) / elapsed
                            frames = 0
                            fpsStart = Date()
                            Task { @MainActor in self?.fps = rate }
                        }
                        if shared.claimFrame() {
                            let effects = shared.effects
                            decode.async {
                                let picture = Self.decode(data, effects: effects)
                                DispatchQueue.main.async {
                                    MainActor.assumeIsolated { self?.frame = picture }
                                    shared.frameShown()
                                    // From the last byte read to the layer holding the picture.
                                    shared.metrics.shown(Double(DispatchTime.now().uptimeNanoseconds - arrived) / 1e6)
                                }
                            }
                        }
                        continue
                    }
                    // A shot. RAW and JPEG of one release share a shot and a stem.
                    if assembler.add(kind: info.kind.fileExtension, release: shared.releases, at: Date()) {
                        shotID = UUID()
                        shotStem = shared.nextStem()
                    }
                    let id = shotID!
                    var preview: NSImage?
                    if info.previewSize > 0, let d = try? cam.readPreview(size: info.previewSize) { preview = NSImage(data: d) }
                    let picture = preview
                    Task { @MainActor in self?.shotBegan(id, picture) }
                    if shared.previewOnly || (shared.skipRaw && info.kind == .raw) {
                        try cam.discardImage()
                        Task { @MainActor in self?.shotFinished(id, nil, nil, failed: false) }
                        continue
                    }
                    let label = "\(info.kind.fileExtension) · \(max(1, info.size / 1_048_576)) MB"
                    Task { @MainActor in self?.transfer = Transfer(label: label, started: Date()) }
                    let data = try cam.readImage(size: info.size)
                    let url = Self.write(data, stem: shotStem, ext: info.kind.fileExtension, folder: shared.folder)
                    if let url, let backup = shared.backup {
                        // A copy elsewhere, off the camera's thread; a failure is said out loud.
                        DispatchQueue.global(qos: .utility).async {
                            let target = backup.appendingPathComponent(url.lastPathComponent)
                            let ok = (try? FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)) != nil
                                && (FileManager.default.fileExists(atPath: target.path) || (try? FileManager.default.copyItem(at: url, to: target)) != nil)
                            if !ok { Task { @MainActor in self?.backupFailed(url.lastPathComponent) } }
                        }
                    }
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
            var schedule = FujiPollSchedule()
            var first = true    // the panels fill in at once; the picture can wait
            let start = Date()
            while shared.running {
                var state = shared.pollState
                state.written = shared.optionsStale
                shared.optionsStale = false
                state.shot = shared.takeShotArrived()
                let due = schedule.due(at: Date().timeIntervalSince(start), state)
                let snapshot = Self.read(cam, due: due, hurry: first, movie: state.movie, facesWanted: state.facesWanted,
                                         keepLiveView: !state.liveViewPaused, folder: shared.folder, gap: shared.waitForGap)
                first = false
                Task { @MainActor in self?.merge(snapshot) }
                Thread.sleep(forTimeInterval: 1)
            }
        }
        poll.name = "fuji.tether.poll"
        poll.start()
    }

    /// Calls cost 6 to 40 ms each on USB and capAperture 130, all taken from the
    /// picture, so `FujiPollSchedule` decides what is worth asking this second.
    private nonisolated static func read(_ cam: XSDKCamera, due: FujiPollSchedule.Due, hurry: Bool, movie known: Bool,
                                         facesWanted: Bool, keepLiveView: Bool, folder: URL, gap: () -> Void) -> Snapshot {
        var s = Snapshot()
        if due.contains(.mode) { s.mode = cam.mode() }
        // Movie mode refuses most still settings and has its own.
        let movie = s.mode.map { $0 >= 0x100 } ?? known
        if movie {
            if due.contains(.recording) {
                s.recording = cam.recording()
                if s.recording == .recording { s.recordSeconds = cam.movieTime(0x3639) }
            }
            if due.contains(.remaining) { s.remainingSeconds = cam.movieTime(0x363A) }
            // Sound and time code matter while rolling; heat whenever in movie.
            if due.contains(.recording) {
                s.mic = cam.micLevels()
                s.timecode = cam.timecode()
            }
            if due.contains(.remaining) || due.contains(.status) { s.heat = cam.temperatureWarning() }
        }
        let table = movie ? XSDKControl.movieAll : XSDKControl.all
        let everything = due.contains(.values) || due.contains(.options)
        // Each call waits its turn with the picture, and a thread in a tight
        // loop takes that lock nearly every time. The pauses hand it back.
        s.items = table.filter { everything || ($0.group == .exposure && due.contains(.dials)) }.map { control in
            if !hurry { gap() }
            let options = due.contains(.options) || (due.contains(.dialOptions) && control.group == .exposure)
            return (control.id, try? control.read(cam), options ? ((try? control.cap(cam)) ?? []) : nil)
        }
        if !hurry { gap() }
        if due.contains(.buffer) { s.buffered = try? cam.bufferedFrames() }
        if due.contains(.focus) {
            s.focusPosition = try? cam.focusPosition()
            s.focusRange = cam.focusRange()
        }
        if due.contains(.scale) { gap(); s.focusScale = cam.focusScale() }
        if due.contains(.faces) { gap(); s.faces = cam.faces() } else if !facesWanted { s.faces = [] }
        if due.contains(.locks) { s.locks = cam.locks() }
        if due.contains(.area) {
            s.focusArea = cam.focusArea()
            s.areaLimits = cam.focusAreaLimits()
        }
        if due.contains(.status) {
            s.battery = .some(cam.batteryPercent())
            s.cardSpace = .some(cam.cardSpace())
            s.shutterCount = cam.shutterCount()
            s.mediaStatus = cam.mediaStatus()
            s.macFree = Self.freeSpace(at: folder)
            // The SDK can drop liveview by itself; bring it back rather than
            // leave a frozen picture.
            if keepLiveView, cam.isLiveViewOn() == false {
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
        if isManualFocus, let p = s.focusPosition, let scale = s.focusScale { learn(p, scale.current) }
        if let f = s.focusScale { focusScale = f }
        if let f = s.faces { faces = f }
        if let l = s.locks { locks = l }
        if let a = s.areaLimits { areaLimits = a }
        // Only what was read this tick counts; the rest keeps its last value.
        if let mode = s.mode, mode != cameraMode {
            let wasMovie = isMovie
            cameraMode = mode
            if isMovie != wasMovie { shared.optionsStale = true; show(isMovie ? "Camera in movie mode" : "Camera in still mode", .info) }
        }
        if let r = s.recording {
            recording = r
            if r != .recording { recordSeconds = nil }
        }
        if let r = s.recordSeconds { recordSeconds = r }
        if let r = s.remainingSeconds { remainingSeconds = r }
        if let m = s.mic { micLevels = m }
        if let t = s.timecode { timecode = t }
        if let h = s.heat {
            if h >= 2, (heatWarning ?? 1) < h { show(h == 3 ? "Camera too hot: recording may stop" : "Camera getting warm", .warn) }
            heatWarning = h
        }
        shared.manualFocus = isManualFocus
        if let free = s.macFree { checkDisk(free) }
        adaptLiveView()
        refreshEffects()
        if s.liveViewOff { show("Liveview restarted", .info) }
        updatePollState()
    }

    /// Tells the polling thread what is on screen and what the camera is doing.
    func updatePollState() {
        var p = FujiPollSchedule.State()
        p.bodyLocked = lockCamera
        p.manualFocus = isManualFocus || focusMoving
        let face = controls["face"]?.value == 1
        let subject = (controls["subject"]?.value ?? 1) != 1
        let eye = (controls["eyeaf"]?.value ?? 1) != 1
        p.facesWanted = face || subject || eye
        p.pictureShown = reviewShotID == nil && !loupe && !liveViewPaused
        p.liveViewPaused = liveViewPaused
        p.movie = isMovie
        p.recording = recording == .recording
        p.busy = isShooting || run != nil || transfer != nil || bulbEnds != nil || buffered > 0
        shared.pollState = p
    }

    /// Every ten seconds, a line in the session log: what the liveview managed
    /// and what the polling cost, so a session can be judged afterwards.
    private func startMetrics(_ cam: XSDKCamera) {
        metricsTask?.cancel()
        let metrics = shared.metrics
        let link = isUSB ? "usb" : "wifi"
        metricsTask = Task.detached {
            let log = TetherMetrics.logURL
            let stamp = ISO8601DateFormatter()
            try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: log.path) { try? Data().write(to: log) }
            var last = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                let now = Date()
                let window = metrics.take()
                let calls = cam.takeCallStats()
                let span = now.timeIntervalSince(last)
                last = now
                let line = String(format: "%@ %@ fps %.1f shown p50 %.0f ms p95 %.0f ms calls/s %.1f busy %.0f%%\n",
                                  stamp.string(from: now), link, Double(window.frames) / span, window.p50, window.p95,
                                  Double(calls.calls) / span, 100 * calls.seconds / span)
                if let h = try? FileHandle(forWritingTo: log) {
                    h.seekToEndOfFile()
                    h.write(Data(line.utf8))
                    try? h.close()
                }
            }
        }
    }

    /// JPEG to a ready bitmap, with any picture aids, before the main thread sees it.
    private nonisolated static func decode(_ data: Data, effects: TetherEffects) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              var image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        if effects.peaking || effects.zebra || effects.shadow,
           let worked = ProcessedLiveview.applyEffects(image, zebra: effects.zebra, shadowZebra: effects.shadow, peaking: effects.peaking,
                                                       peakColor: effects.peakColor, peakHigh: effects.peakHigh) {
            image = worked
        }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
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
        shared.shotArrived()
        completedShots += 1
        lastArrival = Date()
        guard let i = shots.firstIndex(where: { $0.id == id }) else { return }
        shots[i].isStillArriving = false
        if let url {
            writeSessionMetadata(for: url)
            shots[i].files.append(url)
            // One file per frame for what is made afterwards: the picture that
            // opens fastest, which replaces the RAW when its pair arrives.
            if let r = run, !shared.naming.dark {
                var files = lastRun?.kind == r.plan.kind && lastRunID == r.started ? lastRun!.files : []
                let others = shots[i].files.dropLast()
                if let pairIndex = files.lastIndex(where: { others.contains($0) }) {
                    if url.pathExtension.uppercased() != "RAF" { files[pairIndex] = url }
                } else {
                    files.append(url)
                }
                lastRun = (r.plan.kind, files)
                lastRunID = r.started
            }
        }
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
        // Bulb needs M and BULB: the app sets them, as a bulb sequence does.
        guard controls["shutter"]?.value == -1 else {
            Task {
                let ready = await Task.detached { () -> Bool in
                    (try? cam.whenReady { try cam.setAEMode(1) }) != nil && (try? cam.whenReady { try cam.setShutter(-1) }) != nil
                }.value
                if ready {
                    self.controls["ae"]?.value = 1
                    self.controls["shutter"]?.value = -1
                    self.lastWrite = Date()
                    self.startBulb()
                } else {
                    self.show("Bulb needs M and BULB, and the camera refused them", .error)
                }
            }
            return
        }
        let seconds = bulbSeconds
        shared.addRelease()
        bulbEnds = Date().addingTimeInterval(Double(seconds))
        let focusBefore = isManualFocus ? nil : controls["focus"]?.value
        if focusBefore != nil { controls["focus"]?.value = 1 }
        Task.detached { [weak self] in
            // MF for the exposure, as a bulb sequence does; the mode comes back after.
            if focusBefore != nil { try? cam.whenReady { try cam.setProp(0x2201, 1) }; usleep(300_000) }
            var failure = Self.attempt { try cam.beginBulb() }
            if failure == nil {
                let end = Date().addingTimeInterval(Double(seconds))
                while Date() < end, await self?.bulbEnds != nil { try? await Task.sleep(nanoseconds: 100_000_000) }
                failure = Self.attempt { try cam.endBulb() }
            }
            if let focusBefore { try? cam.whenReady { try cam.setProp(0x2201, focusBefore) } }
            await self?.bulbDone(failure, focus: focusBefore)
        }
    }

    func stopBulb() { bulbEnds = nil }

    private func bulbDone(_ failure: String?, focus: Int? = nil) {
        if let focus { controls["focus"]?.value = focus }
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
        // Bulb frames need M and BULB: the app sets them rather than refuse.
        if plan.kind == .interval, plan.bulbSeconds > 0, controls["shutter"]?.value != -1 {
            run = TetherRun(plan: plan)
            Task {
                let ready = await Task.detached { () -> Bool in
                    (try? cam.whenReady { try cam.setAEMode(1) }) != nil && (try? cam.whenReady { try cam.setShutter(-1) }) != nil
                }.value
                self.run = nil
                if ready {
                    self.controls["ae"]?.value = 1
                    self.controls["shutter"]?.value = -1
                    self.lastWrite = Date()
                    self.startSequence()
                } else {
                    self.show("Bulb needs M and BULB, and the camera refused them", .error)
                }
            }
            return
        }
        run = TetherRun(plan: plan)
        let base = plan.kind == .exposure ? exposureBase() : nil
        if plan.kind == .exposure, base == nil {
            run = nil
            show("Bracketing needs a timed shutter or exposure compensation", .warn)
            return
        }
        // With AF and focus priority a failed AF keeps a bulb shutter shut
        // (seen on the GFX100RF): bulb frames are taken in MF, the lens where
        // it is, and the focus mode comes back at the end.
        let focusBefore = plan.bulbSeconds > 0 && !isManualFocus ? controls["focus"]?.value : nil
        runTask = Task { [weak self] in
            guard let self else { return }
            if focusBefore != nil {
                self.controls["focus"]?.value = 1
                await Task.detached { try? cam.whenReady { try cam.setProp(0x2201, 1) }; usleep(300_000) }.value
            }
            defer {
                if let focusBefore {
                    self.controls["focus"]?.value = focusBefore
                    Task.detached { try? cam.whenReady { try cam.setProp(0x2201, focusBefore) } }
                }
            }
            var outcome = await self.runner(cam, base: base, bulb: plan.bulbSeconds).run(plan)
            // Darks: same exposure, lens covered, named so they cannot be mistaken.
            if case .finished = outcome, let darks = plan.darks, !Task.isCancelled {
                NSSound(named: "Glass")?.play()
                if self.askToCoverLens(darks.frames) {
                    self.run = TetherRun(plan: darks)
                    self.shared.naming.dark = true
                    outcome = await self.runner(cam, base: nil, bulb: darks.bulbSeconds).run(darks)
                    self.shared.naming.dark = false
                }
            }
            self.sequenceEnded(outcome)
        }
    }

    private func askToCoverLens(_ frames: Int) -> Bool {
        // A scripted run answers for itself; the lens is whatever it is.
        if ProcessInfo.processInfo.environment["FUJI_TETHER_DRIVE"] != nil { return true }
        let alert = NSAlert()
        alert.messageText = "Cover the lens"
        alert.informativeText = "\(frames) dark frames follow at the same exposure."
        alert.addButton(withTitle: "Take Darks")
        alert.addButton(withTitle: "Skip")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func stopSequence() { runTask?.cancel() }

    /// Bracket on the shutter in manual, on compensation otherwise.
    private func exposureBase() -> (control: XSDKControl, value: Int, options: [Int])? {
        let id = controls["ae"]?.value == 1 ? "shutter" : "ev"
        guard let control = XSDKControl.all.first(where: { $0.id == id }),
              let state = controls[id], let value = state.value, !state.options.isEmpty else { return nil }
        return (control, value, state.options)
    }

    /// The camera as it is now: after a reconnection it is a new session, and a
    /// run that kept the old one would talk to nothing.
    private func liveCamera() throws -> XSDKCamera {
        guard let cam = camera else { throw TetherRunError(text: "Camera connection lost") }
        return cam
    }

    private func runner(_ start: XSDKCamera, base: (control: XSDKControl, value: Int, options: [Int])?, bulb: Int = 0) -> FujiSequenceRunner {
        FujiSequenceRunner(
            prepare: { [weak self] frame in
                guard let self else { return }
                let cam = try await self.liveCamera()
                if frame.focusMove != 0 {
                    if let failure = await self.moveFocus(cam, by: -frame.focusMove) { throw TetherRunError(text: failure) }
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
                guard let self else { return }
                let cam = try await self.liveCamera()
                await self.markRelease()
                do {
                    if bulb > 0 {
                        // The shutter stays open on the Mac's clock, then closes.
                        try await Task.detached { try cam.whenReady { try cam.beginBulb() } }.value
                        await self.setBulbEnd(Date().addingTimeInterval(Double(bulb)))
                        try? await Task.sleep(nanoseconds: UInt64(bulb) * 1_000_000_000)
                        await self.setBulbEnd(nil)
                        try await Task.detached { try cam.endBulb() }.value
                    } else {
                        try await Task.detached { try cam.whenReady { _ = try cam.release() } }.value
                    }
                } catch {
                    // The link dropped during the frame: the next check waits for
                    // it to come back; this frame is the only one at risk.
                    await self.setBulbEnd(nil)
                    if let f = error as? FujiXSDK.Failure, f.isCommunication { return }
                    throw error
                }
            },
            arrived: { [weak self] in await self?.waitForArrival() ?? false },
            veto: { [weak self] in await self?.reasonToStop() },
            progress: { [weak self] done in await self?.setRunProgress(done) },
            finish: { [weak self] in
                // The bracket leaves the camera where it found it.
                guard let base, let cam = await self?.camera ?? Optional(start) else { return }
                try? await Task.detached { try cam.whenReady { try base.control.write(cam, base.value) } }.value
            },
            now: { Date().timeIntervalSinceReferenceDate },
            sleep: { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) })
    }

    /// Shown as the exposure countdown; not `bulbEnds`, which blocks the controls.
    @Published private(set) var sequenceBulbEnds: Date?
    private func setBulbEnd(_ date: Date?) { sequenceBulbEnds = date }

    private func markRelease() {
        shared.addRelease()
        arrivalsAtRelease = completedShots
    }

    private func setRunProgress(_ done: Int) { run?.done = done }

    /// A loose cable in the middle of the night should not end the night: the
    /// run waits up to a minute for the camera to come back, then carries on.
    private func reasonToStop() async -> String? {
        let deadline = Date().addingTimeInterval(60)
        while reconnectAttempt != nil || camera == nil {
            if Date() > deadline || Task.isCancelled { return "Camera connection lost" }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        if (battery ?? 100) <= 3 { return "Battery almost empty" }
        return nil
    }

    /// True once every file of the frame is here: something arrived, and the
    /// camera has been quiet for a moment since, because RAW and JPEG come
    /// one after the other. Long exposures count against the wait.
    private func waitForArrival() async -> Bool {
        let exposure = controls["shutter"]?.value.map { Double(max(0, $0)) / 1_000_000 } ?? 0
            + Double(run?.plan.bulbSeconds ?? 0)
        let deadline = Date().addingTimeInterval(120 + exposure)
        while Date() < deadline, !Task.isCancelled {
            if completedShots > arrivalsAtRelease, transfer == nil, buffered == 0, Date().timeIntervalSince(lastArrival) > 1 { return true }
            // Lost while the frame was on its way: it was taken and is on the
            // card; the run goes on rather than throw the night away.
            if reconnectAttempt != nil {
                show("A frame may be on the card only", .warn)
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return Task.isCancelled
    }

    /// A run can last the night: the end is told where it will be seen.
    private func notify(_ title: String, _ body: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    private func sequenceEnded(_ outcome: FujiSequenceRunner.Outcome) {
        run = nil
        runTask = nil
        switch outcome {
        case .finished(let n): notify("Sequence done", "\(n) frames")
        case .stopped: break
        case .failed(let n, let why): notify("Sequence stopped", "After \(n) frames: \(why)")
        }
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

    /// A recipe from the clipboard, as shared online: applied to the camera
    /// and kept as a preset under its name.
    func pasteRecipe() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            show("Copy a recipe first", .info)
            return
        }
        let recipe = FujiRecipe.parse(text)
        guard !recipe.values.isEmpty else { show("No recipe settings in the clipboard", .warn); return }
        let name = recipe.name.map { String($0.prefix(40)) } ?? "Recipe \(presets.count + 1)"
        let preset = FujiPreset(name: name, values: recipe.values)
        presets.removeAll { $0.name == name }
        presets.append(preset)
        apply(preset: preset)
        if !recipe.unread.isEmpty {
            show("\(name): skipped \(recipe.unread.map { $0.split(separator: ":").first.map(String.init) ?? $0 }.joined(separator: ", "))", .info)
        }
    }

    /// The camera's look as recipe text, to keep or to share.
    func copyRecipe() {
        let values = controls.compactMapValues(\.value)
        let text = FujiRecipe.text(name: "\(phaseName) recipe", values: values)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        show("Recipe copied", .ok)
    }

    private var phaseName: String {
        if case .connected(let name) = phase { return name }
        return "Camera"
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
        applyNaming()
        UserDefaults.standard.set(url, forKey: "tether.folder")
        reviewShotID = nil
        compareShotID = nil
        shots = []
        loadEarlierShots()
    }

    // MARK: Stars

    /// Remembers which lens position gave which place on the scale, since the
    /// scale is far from linear and the slider is drawn on it.
    private func learn(_ position: Int, _ scale: Double) {
        scalePairs.removeAll { abs($0.position - position) < 4 }
        scalePairs.append((position, scale))
        if scalePairs.count > 200 { scalePairs.removeFirst() }
    }

    /// The slider: 0 is the nearest focus, 1 infinity. Drags coalesce.
    func setFocus(scale: Double) {
        let infinity = (focusRange?.infinity ?? 545) - 60, nearest = max(focusRange?.near ?? 1343, 1452)
        focus(to: FujiStarFocus.position(forScale: scale, seen: scalePairs, infinity: infinity, nearest: nearest))
    }

    func focus(to position: Int) {
        guard camera != nil, !isBlocked else { return }
        focusTarget = position
        guard !focusMoving else { return }
        focusMoving = true
        Task {
            while let target = focusTarget, let cam = camera {
                focusTarget = nil
                if let failure = await moveFocus(cam, to: target) { show("Focus: \(failure)", .warn) }
            }
            focusMoving = false
        }
    }

    private func moveFocus(_ cam: XSDKCamera, to target: Int) async -> String? {
        let manual = isManualFocus
        if !manual { controls["focus"]?.value = 1 }
        let result = await Task.detached { () -> (String?, Int?, XSDKCamera.FocusScale?) in
            if !manual {
                try? cam.setProp(0x2201, 1)
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            let failure = Self.attempt { try cam.whenReady { try cam.setFocusPosition(target) } }
            return (failure, try? cam.focusPosition(), cam.focusScale())
        }.value
        if let p = result.1 { focusPosition = p }
        if let scale = result.2 {
            focusScale = scale
            if let p = result.1 { learn(p, scale.current) }
        }
        return result.0
    }

    /// The saved star focus on the slider, once its place on the scale is known.
    var starScale: Double? {
        guard let p = starFocus, let near = scalePairs.min(by: { abs($0.position - p) < abs($1.position - p) }),
              abs(near.position - p) < 30 else { return nil }
        return near.scale
    }

    /// Where the lens is now, read from the camera whatever the focus mode.
    func saveStarFocus() {
        guard let cam = camera else { return }
        let mode = controls["focus"]?.value
        Task {
            // In AF the GFX100RF reads the position as 0: a moment in MF, which
            // leaves the lens where it is, gives the real one.
            let read = await Task.detached { () -> Int? in
                if let p = try? cam.focusPosition(), p > 0 { return p }
                guard let mode, mode != 1 else { return nil }
                try? cam.whenReady { try cam.setProp(0x2201, 1) }
                usleep(300_000)
                let p = try? cam.focusPosition()
                try? cam.whenReady { try cam.setProp(0x2201, mode) }
                return p.flatMap { $0 > 0 ? $0 : nil }
            }.value
            guard let p = read else { self.show("The camera did not give its focus position", .warn); return }
            self.starFocus = p
            UserDefaults.standard.set(p, forKey: "tether.starFocus")
            self.show("Star focus saved", .ok)
        }
    }

    func goToStarFocus() {
        guard let p = starFocus else { show("No star focus saved yet", .info); return }
        focus(to: p)
    }

    func toggleAstro() { setAstro(!astro) }

    func setAstro(_ on: Bool) {
        guard on != astro else { return }
        astro = on
        setLoupe(on)
        let focusControl = XSDKControl.all.first { $0.id == "focus" }
        let lamp = XSDKControl.all.first { $0.id == "afilluminator" }
        if on {
            beforeAstro = (controls["focus"]?.value, controls["afilluminator"]?.value)
            if let lamp, let off = controls["afilluminator"]?.options.first(where: { lamp.label($0) == "Off" }) { set(lamp, to: off) }
            if let p = starFocus { focus(to: p) } else if let focusControl { set(focusControl, to: 1) }
            show(starFocus == nil ? "Astro: focus on a star, then Find Star Focus" : "Astro: at the saved star focus", .info)
        } else {
            if let focusControl, let was = beforeAstro.focus, was != 1 { set(focusControl, to: was) }
            if let lamp, let was = beforeAstro.lamp { set(lamp, to: was) }
        }
        startMeter()
    }

    /// Measures the stars in the magnified patch a few times a second.
    private func startMeter() {
        meterTask?.cancel()
        guard loupe || astro || scanCodes else { star = nil; sharpness = nil; return }
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.loupe || self.astro else { return }
                if let frame = self.frame {
                    if self.loupe || self.astro {
                        let part = self.cameraZoomed ? 0.5 : 0.25
                        let reading = await Task.detached { Self.measureStars(frame, part: part) }.value
                        self.star = reading
                        if let hfd = reading?.hfd {
                            self.starHistory.append(hfd)
                            if self.starHistory.count > 90 { self.starHistory.removeFirst() }
                        } else {
                            // No stars: an ordinary subject, measured by its detail.
                            let value = await Task.detached { Self.measureContrast(frame, part: part) }.value
                            self.sharpness = value
                            if let value {
                                self.sharpHistory.append(value)
                                if self.sharpHistory.count > 90 { self.sharpHistory.removeFirst() }
                            }
                        }
                    }
                    if self.scanCodes, let payload = await Task.detached(operation: { TetherCodes.read(frame) }).value {
                        self.codeRead(payload)
                    }
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    func toggleLoupe() { setLoupe(!loupe) }

    /// The camera's own liveview zoom, real pixels from the sensor. The SDK
    /// offers it "at single AF position" only, so the AF mode goes there first
    /// and comes back after. Zoom the camera refuses falls back to the app
    /// enlarging the middle of the picture.
    func setLoupe(_ on: Bool) {
        guard on != loupe else { return }
        loupe = on
        startMeter()
        guard let cam = camera else { return }
        let single = 0x8001
        let before = beforeLoupe
        Task.detached { [weak self] in
            var zoom: Int?, mode: Int?
            if on {
                let wasMode = try? cam.getProp2(0x2204, 0)
                if wasMode != single { try? cam.whenReady { try cam.setProp2(0x2203, 0, single) } }
                let wasZoom = try? cam.getProp(0x3328)
                let offered = ((try? cam.capProp(0x332B)) ?? []).filter { $0 != 1 }
                // The most magnification is the most pixels across each star.
                if let most = offered.max(by: { XSDKValues.zoomFactor($0) < XSDKValues.zoomFactor($1) }) {
                    try? cam.whenReady { try cam.setProp(0x3327, most) }
                }
                zoom = try? cam.getProp(0x3328)
                await self?.loupeOpened(zoom: zoom, before: (wasMode, wasZoom))
            } else {
                if let z = before.zoom { try? cam.whenReady { try cam.setProp(0x3327, z) } } else { try? cam.setProp(0x3327, 1) }
                if let m = before.mode, m != single { try? cam.whenReady { try cam.setProp2(0x2203, 0, m) } }
                zoom = try? cam.getProp(0x3328)
                mode = try? cam.getProp2(0x2204, 0)
                await self?.loupeClosed(zoom: zoom, mode: mode)
            }
        }
    }

    private var beforeLoupe: (mode: Int?, zoom: Int?) = (nil, nil)

    /// True when the camera itself is zoomed in.
    var cameraZoomed: Bool { (controls["livezoom"]?.value ?? 1) != 1 }

    private func loupeOpened(zoom: Int?, before: (Int?, Int?)) {
        beforeLoupe = before
        if let zoom { controls["livezoom"]?.value = zoom }
        controls["afmode"]?.value = 0x8001
        lastWrite = Date()
        shared.optionsStale = true
        show(cameraZoomed ? "Camera zoom \(XSDKValues.liveZoomLabel(zoom ?? 1))" : "The camera would not zoom: enlarging here", cameraZoomed ? .ok : .info)
    }

    private func loupeClosed(zoom: Int?, mode: Int?) {
        if let zoom { controls["livezoom"]?.value = zoom }
        if let mode { controls["afmode"]?.value = mode }
        lastWrite = Date()
        shared.optionsStale = true
        beforeLoupe = (nil, nil)
    }

    /// The middle quarter of the frame, which is what the loupe shows.
    private nonisolated static func measureContrast(_ image: NSImage, part: Double) -> Double? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let side = Int(Double(min(cg.width, cg.height)) * part)
        let crop = CGRect(x: (cg.width - side) / 2, y: (cg.height - side) / 2, width: side, height: side)
        guard side > 16, let patch = cg.cropping(to: crop),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.draw(patch, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = ctx.data else { return nil }
        let bytes = data.bindMemory(to: UInt8.self, capacity: side * side)
        return FujiStarFocus.contrast(gray: (0..<(side * side)).map { Float(bytes[$0]) / 255 }, width: side, height: side)
    }

    private nonisolated static func measureStars(_ image: NSImage, part: Double = 0.25) -> FujiStarFocus.Reading? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let side = Int(Double(min(cg.width, cg.height)) * part)
        let crop = CGRect(x: (cg.width - side) / 2, y: (cg.height - side) / 2, width: side, height: side)
        guard side > 16, let patch = cg.cropping(to: crop),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.draw(patch, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = ctx.data else { return nil }
        let bytes = data.bindMemory(to: UInt8.self, capacity: side * side)
        let gray = (0..<(side * side)).map { Float(bytes[$0]) / 255 }
        return FujiStarFocus.measure(gray: gray, width: side, height: side)
    }

    /// Walks the lens through focus around where it is, measures the stars at
    /// each stop, and settles on the smallest. In astro mode the result is kept.
    func findStarFocus() {
        guard let cam = camera, scanTask == nil, !isBlocked else { return }
        guard star != nil else { show("No stars in the magnified middle of the picture", .warn); return }
        if !loupe { loupe = true; startMeter() }
        scanTask = Task { [weak self] in
            guard let self else { return }
            defer { self.scanning = nil; self.scanTask = nil }
            guard let start = try? await Task.detached(operation: { try cam.focusPosition() }).value else { return }
            let step = self.focusRange?.step ?? 6
            var samples: [(position: Int, hfd: Double)] = []
            @MainActor func stop(at position: Int) async -> Double? {
                if await self.moveFocus(cam, to: position) != nil { return nil }
                try? await Task.sleep(nanoseconds: 400_000_000)
                var values: [Double] = []
                for _ in 0..<3 {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    let part = self.cameraZoomed ? 0.5 : 0.25
                    if let frame = self.frame, let r = await Task.detached(operation: { Self.measureStars(frame, part: part) }).value { values.append(r.hfd) }
                }
                return values.isEmpty ? nil : values.sorted()[values.count / 2]
            }
            for (pass, offsets) in [(1, Array(stride(from: -16, through: 16, by: 4))), (2, Array(-3...3))] {
                let centre = pass == 1 ? start : (FujiStarFocus.best(samples) ?? start)
                for (i, k) in offsets.enumerated() {
                    if Task.isCancelled { break }
                    self.scanning = "Pass \(pass), \(i + 1) of \(offsets.count)"
                    let p = centre + k * step
                    if let hfd = await stop(at: p) { samples.append((p, hfd)) }
                }
            }
            guard !Task.isCancelled, let best = FujiStarFocus.best(samples) else {
                _ = await self.moveFocus(cam, to: start)
                self.show(samples.isEmpty ? "Lost the stars while focusing" : "Star focus stopped", .warn)
                return
            }
            _ = await self.moveFocus(cam, to: best)
            let size = samples.min { $0.hfd < $1.hfd }?.hfd ?? 0
            if self.astro {
                self.starFocus = best
                UserDefaults.standard.set(best, forKey: "tether.starFocus")
            }
            self.show(String(format: "Star focus at %d, stars %.1f px%@", best, size, self.astro ? ", saved" : ""), .ok)
        }
    }

    func stopStarFocus() { scanTask?.cancel() }

    // MARK: Shooting

    var namingTemplate: String { naming == .time ? "GFX_{date}_{time}" : "{name}_{n}" }

    private var namingName: String {
        if naming == .code, let code { return code }
        return FujiShotFiles.sessionFolderName(saveFolder.lastPathComponent).replacingOccurrences(of: " ", with: "_")
    }

    /// The session's name is its folder's; the count resumes from the files there.
    func applyNaming() {
        let name = namingName
        let files = (try? FileManager.default.contentsOfDirectory(atPath: saveFolder.path)) ?? []
        let number = FujiShotFiles.nextNumber(after: files, template: namingTemplate, name: name)
        shared.naming = (namingTemplate, name, number, false)
    }

    /// What the next file will be called, for the panel.
    var nextName: String {
        let n = shared.naming
        return FujiShotFiles.stem(n.template, name: n.name, number: n.number, date: Date())
    }

    func chooseBackupFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Back up here"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard url.standardizedFileURL != saveFolder.standardizedFileURL else {
            show("The backup must be a different folder", .warn)
            return
        }
        setBackup(url)
    }

    func setBackup(_ url: URL?) {
        backupFolder = url
        backupProblem = nil
        shared.backup = url
        UserDefaults.standard.set(url, forKey: "tether.backup")
    }

    private func backupFailed(_ file: String) {
        backupProblem = file
        show("Backup copy failed: \(file)", .error)
    }

    /// The camera's MF assist peaking does not reach the stream, so the app
    /// draws it: in the camera's colour and level, and on whenever the camera
    /// would show it, in manual focus.
    func refreshEffects() {
        let camera = controls["mfassist"]?.value.flatMap(XSDKValues.peaking)
        var e = TetherEffects()
        e.peaking = overlays.contains(.peaking) || (camera != nil && isManualFocus)
        e.zebra = overlays.contains(.zebra)
        e.shadow = overlays.contains(.shadowZebra)
        if let camera {
            e.peakColor = [CIColor(red: 1, green: 1, blue: 1), CIColor(red: 1, green: 0.15, blue: 0.1),
                           CIColor(red: 0.2, green: 0.45, blue: 1), CIColor(red: 1, green: 0.9, blue: 0.1)][camera.color]
            e.peakHigh = camera.high
        }
        shared.effects = e
    }

    @Published var grid: TetherGrid {
        didSet { UserDefaults.standard.set(grid.rawValue, forKey: "tether.grid") }
    }
    @Published var gridColor: TetherGridColor {
        didSet { UserDefaults.standard.set(gridColor.rawValue, forKey: "tether.gridColor") }
    }

    /// A shape of one's own, such as the body's custom ratio, typed as W:H.
    func chooseCustomCrop() {
        let alert = NSAlert()
        alert.messageText = "Custom crop"
        alert.informativeText = "Width and height, for example 2.39 and 1, or 6 and 7."
        let w = NSTextField(frame: CGRect(x: 0, y: 0, width: 70, height: 24))
        let h = NSTextField(frame: CGRect(x: 90, y: 0, width: 70, height: 24))
        let colon = NSTextField(labelWithString: ":")
        colon.frame = CGRect(x: 76, y: 2, width: 10, height: 20)
        let shape = TetherCropMask.customShape
        w.stringValue = String(shape.w)
        h.stringValue = String(shape.h)
        let box = NSView(frame: CGRect(x: 0, y: 0, width: 160, height: 24))
        [w, colon, h].forEach(box.addSubview)
        alert.accessoryView = box
        alert.addButton(withTitle: "Use")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn,
              let width = Double(w.stringValue.replacingOccurrences(of: ",", with: ".")),
              let height = Double(h.stringValue.replacingOccurrences(of: ",", with: ".")),
              width > 0, height > 0, width / height < 10, height / width < 10 else { return }
        TetherCropMask.customShape = (width, height)
        cropMask = .off
        cropMask = .custom
    }

    // MARK: Made from many

    /// The last interval run as a movie, beside the pictures.
    func makeTimelapse(fps: Int = 24) {
        guard making == nil else { return }
        let files: [URL]
        if let last = lastRun, last.kind == .interval, last.files.count > 1 {
            files = last.files
        } else {
            guard let chosen = choosePictures("Pictures for the movie, in name order") else { return }
            files = chosen
        }
        let out = saveFolder.appendingPathComponent("Timelapse \(Self.madeStamp()).mov")
        make("Movie", files) { files, progress in
            try FujiMake.timelapse(files, to: out, fps: fps, progress: progress)
            return out
        } done: { [weak self] url in
            NSWorkspace.shared.activateFileViewerSelecting([url])
            self?.show("Movie of \(files.count) frames saved", .ok)
        }
    }

    /// The last focus stack merged into one picture, added to the filmstrip.
    func mergeFocusStack() {
        guard making == nil else { return }
        let files: [URL]
        if let last = lastRun, last.kind == .focus, last.files.count > 1 {
            files = last.files
        } else {
            guard let chosen = choosePictures("Frames of one focus stack") else { return }
            files = chosen
        }
        let out = saveFolder.appendingPathComponent("Stack \(Self.madeStamp()).jpg")
        make("Focus stack", files) { files, progress in
            try FujiMake.write(try FujiMake.focusStack(files, progress: progress), to: out)
            return out
        } done: { [weak self] url in
            guard let self else { return }
            self.shots.insert(TetherShot(id: UUID(), preview: TetherImages.thumbnail(url, side: 1600), files: [url]), at: 0)
            self.review(self.shots[0].id)
            self.show("Stack of \(files.count) frames saved", .ok)
        }
    }

    /// The last exposure bracket as one picture, added to the filmstrip.
    func mergeExposures() {
        guard making == nil else { return }
        let files: [URL]
        if let last = lastRun, last.kind == .exposure, last.files.count > 1 {
            files = last.files
        } else {
            guard let chosen = choosePictures("Frames of one exposure bracket") else { return }
            files = chosen
        }
        let out = saveFolder.appendingPathComponent("Merged \(Self.madeStamp()).jpg")
        make("Exposure merge", files) { files, progress in
            try FujiMake.write(try FujiMake.fuseExposures(files, progress: progress), to: out)
            return out
        } done: { [weak self] url in
            guard let self else { return }
            self.shots.insert(TetherShot(id: UUID(), preview: TetherImages.thumbnail(url, side: 1600), files: [url]), at: 0)
            self.review(self.shots[0].id)
            self.show("\(files.count) exposures merged", .ok)
        }
    }

    private func make(_ title: String, _ files: [URL], work: @escaping @Sendable ([URL], (Double) -> Void) throws -> URL,
                      done: @escaping (URL) -> Void) {
        making = (title, 0)
        Task.detached { [weak self] in
            let result = Result { try work(files) { p in Task { @MainActor in self?.making = (title, p) } } }
            await MainActor.run {
                self?.making = nil
                switch result {
                case .success(let url): done(url)
                case .failure(let error): self?.show("\(title): \(error.localizedDescription)", .error)
                }
            }
        }
    }

    private func choosePictures(_ prompt: String) -> [URL]? {
        let panel = NSOpenPanel()
        panel.message = prompt
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = saveFolder
        guard panel.runModal() == .OK, panel.urls.count > 1 else { return nil }
        return panel.urls.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func madeStamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f.string(from: Date())
    }

    // MARK: Session metadata, overlays, codes, client view

    /// Keywords, caption and copyright beside every new picture, where
    /// Lightroom and Capture One pick them up on import.
    private func writeSessionMetadata(for url: URL) {
        let words = keywords.split(separator: ",").map(String.init)
        guard !words.isEmpty || !caption.isEmpty || !copyright.isEmpty else { return }
        let sidecar = url.deletingPathExtension().appendingPathExtension("xmp")
        guard !FileManager.default.fileExists(atPath: sidecar.path) else { return }
        try? FujiShotSidecar.fresh(rating: 0, keywords: words, caption: caption, copyright: copyright)
            .write(to: sidecar, atomically: true, encoding: .utf8)
    }

    func chooseOverlayFile() {
        let panel = NSOpenPanel()
        panel.message = "A layout or reference picture; PNG keeps its transparency"
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url, let image = NSImage(contentsOf: url) else { return }
        overlayFile = image
        ghostShotID = nil
        if ghostOpacity < 0.3 { ghostOpacity = 0.6 }
    }

    func clearOverlay() {
        overlayFile = nil
        ghostShotID = nil
    }

    /// The picture laid over the liveview, from a file or from a shot.
    var overlayImage: NSImage? {
        overlayFile ?? ghostShotID.flatMap { id in shots.first { $0.id == id }?.preview }
    }

    private func codeRead(_ payload: String) {
        let clean = FujiShotFiles.sessionFolderName(payload).replacingOccurrences(of: " ", with: "_")
        guard !clean.isEmpty, clean != code else { return }
        code = clean
        if naming != .code { naming = .code } else { applyNaming() }
        NSSound(named: "Tink")?.play()
        show("Code \(clean): next shots are named for it", .ok)
    }

    // MARK: Lens drive, limiter, camera screen

    /// Held arrows: the lens keeps moving until let go.
    /// SetFocusOperation answers UNSUPPORTED on the GFX100RF over USB; then a
    /// held arrow repeats the single steps instead, until it is let go.
    private var focusDriveByOperation = true
    private var focusHold: Task<Void, Never>?
    private var focusHeld = false

    func startFocusDrive(nearer: Bool, fast: Bool) {
        guard let cam = camera, !isBlocked else { return }
        focusHold?.cancel()
        focusHeld = true
        let steps = (fast ? 6 : 1) * (nearer ? 1 : -1)
        let repeatSteps = { [weak self] in
            guard let self, self.focusHeld else { return }
            self.focusHold = Task { [weak self] in
                while !Task.isCancelled, self?.focusHeld == true {
                    self?.nudgeFocus(steps: steps)
                    try? await Task.sleep(nanoseconds: 120_000_000)
                }
            }
        }
        guard focusDriveByOperation else { repeatSteps(); return }
        let manual = isManualFocus
        if !manual { controls["focus"]?.value = 1 }
        Task { [weak self] in
            let unsupported = await Task.detached { () -> Bool? in
                if !manual {
                    try? cam.setProp(0x2201, 1)
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
                do { try cam.startFocusDrive(nearer: nearer, speed: fast ? 6 : 2); return nil }
                catch let f as FujiXSDK.Failure where f.errCode == 0x1005 || f.errCode == 0x1013 { return true }
                catch { return false }
            }.value
            guard let self else { return }
            if unsupported == true {
                self.focusDriveByOperation = false
                repeatSteps()
            } else if unsupported == false {
                self.show("Focus: the camera refused to drive the lens", .warn)
            }
        }
    }

    func stopFocusDrive() {
        guard let cam = camera else { return }
        focusHeld = false
        if let hold = focusHold {
            hold.cancel()
            focusHold = nil
            return
        }
        Task.detached { [weak self] in
            try? cam.stopFocusDrive()
            if let scale = cam.focusScale() { await self?.setFocusScale(scale) }
        }
    }

    /// Where the lens is now becomes one end of the custom AF range, and that
    /// range is switched on: stars stay found, close things stay out.
    func setLimiterEnd(nearEnd: Bool) {
        guard let cam = camera, !isBlocked else { return }
        let limiter = XSDKControl.all.first { $0.id == "focuslimiter" }
        Task.detached { [weak self] in
            let failure = Self.attempt {
                try cam.setLimiterEnd(nearEnd)
                if let limiter { try cam.whenReady { try limiter.write(cam, 2) } }
            }
            await self?.limiterSet(failure, nearEnd: nearEnd)
        }
    }

    private func limiterSet(_ failure: String?, nearEnd: Bool) {
        if let failure { show("AF range: \(failure)", .warn); return }
        controls["focuslimiter"]?.value = 2
        show("AF range \(nearEnd ? "near" : "far") end set here", .ok)
    }

    /// Set on connect when the camera keeps HOME time and is a minute or more
    /// out; from the menu, always. In LOCAL the camera adds its
    /// TIME DIFFERENCE, and which clock SetDateTime moves then is not documented.
    func syncCameraClock() {
        guard let cam = camera, !isBlocked else { return }
        Task.detached { [weak self] in
            let note = Self.syncClock(cam, always: true) ?? "Camera clock not set"
            await self?.show(note, .ok)
        }
    }

    nonisolated static func syncClock(_ cam: XSDKCamera, always: Bool) -> String? {
        let world = (try? cam.getProp(0x4006)) ?? 1
        let calendar = Calendar.current
        // The GFX100RF reads its seconds back as 0, so only whole minutes count.
        let drift = (try? cam.clock()).flatMap { calendar.date(from: $0) }
            .map { $0.timeIntervalSince(calendar.dateInterval(of: .minute, for: Date())?.start ?? Date()) }
        if !always {
            guard world == 1, let drift, abs(drift) >= 60 else { return nil }
        }
        do {
            try cam.whenReady {
                try cam.setClock(to: Date().addingTimeInterval(0.5))
            }
        } catch { return "Camera clock: \(error.localizedDescription)" }
        guard let drift, abs(drift) >= 60 else { return "Camera clock set to this Mac" }
        return String(format: "Camera clock was %+.0f min off: set to this Mac", (drift / 60).rounded()) + (world == 2 ? " (camera on LOCAL time)" : "")
    }

    func applyCameraName() {
        let name = cameraName
        apply("Camera named \(name)") { try $0.writeDeviceName(name) }
    }

    /// The app's grid drawn by the camera too, on its own screen.
    func sendGridToCamera() {
        let lines: [Int]
        switch grid {
        case .thirds, .diagonal: lines = [341, 683]
        case .quarters: lines = [256, 512, 768]
        case .golden: lines = [391, 633]
        }
        let color = [TetherGridColor.white: 7, .yellow: 6, .green: 2, .red: 4][gridColor] ?? 7
        apply(grid == .diagonal ? "Thirds sent to the camera: it draws straight lines only" : "Grid sent to the camera") {
            try $0.setFrameGrid(horizontal: lines, vertical: lines, width: 3, color: color, alpha: 2)
        }
    }

    func togglePin(_ id: String) {
        if let i = pinned.firstIndex(of: id) { pinned.remove(at: i) } else { pinned.append(id) }
    }

    /// Liveview costs the camera's battery and the link's time; a window that
    /// cannot be seen does not need it. A star scan or a recording keeps it.
    func windowShown(_ visible: Bool) {
        guard let cam = camera else { return }
        if !visible, !liveViewPaused, scanTask == nil, recording != .recording {
            liveViewPaused = true
            Task.detached { try? cam.stopLiveView() }
        } else if visible, liveViewPaused {
            liveViewPaused = false
            Task.detached { try? cam.startLiveView() }
        }
        updatePollState()
    }

    // MARK: Movie

    /// Still or movie, through XSDK_SetMode. A body with a mechanical switch
    /// refuses it, and then the switch is the way.
    func setMovie(_ movie: Bool) {
        guard let cam = camera, movie != isMovie, !isBlocked else { return }
        Task.detached { [weak self] in
            let failure = Self.attempt { try cam.setMode(movie ? 0x101 : 0x1) }
            let now = cam.mode()
            await self?.modeSet(now, failure, movie: movie)
        }
    }

    private func modeSet(_ mode: Int?, _ failure: String?, movie: Bool) {
        if let mode { cameraMode = mode }
        shared.optionsStale = true
        if failure != nil || isMovie != movie {
            show("The camera did not switch to \(movie ? "movie" : "stills")\(failure.map { ": \($0)" } ?? "")", .warn)
        }
    }

    func toggleRecording() {
        guard let cam = camera, isMovie, !isBlocked else { return }
        let start = recording != .recording
        Task.detached { [weak self] in
            let failure = Self.attempt { try cam.whenReady { if start { try cam.startRecording() } else { try cam.stopRecording() } } }
            let now = cam.recording()
            await self?.recordingChanged(now, failure, start: start)
        }
    }

    private func recordingChanged(_ now: XSDKCamera.Recording?, _ failure: String?, start: Bool) {
        if let now { recording = now }
        if start, now == .recording { recordSeconds = 0 }
        if let failure { show("\(start ? "Record" : "Stop"): \(failure)", .error) }
    }

    func shoot() {
        if isMovie { toggleRecording(); return }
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
        // In manual focus a click only moves the frame and the zoom with it:
        // the body's instant AF would otherwise refocus a carefully set lens.
        if let failure { show("AF frame: \(failure)", .warn) } else if !isManualFocus { autofocus() }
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
    case sequence, compare, crop, inspector, astro, movie
}

extension TetherSession {
    static func demo(_ scene: TetherDemoScene, photo: NSImage?) -> TetherSession {
        let status: TetherHotspot.Status = scene == .hotspotStarting ? .starting
            : scene == .hotspotFailed ? .failed("macOS refused host AP mode.") : .ready
        let up = status == .ready
        let s = TetherSession(hotspot: TetherHotspot(demo: (status, up ? "GFX Tether" : nil, up ? "192.168.77.1" : nil)))
        s.overlays = [.histogram, .grid]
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
        if scene == .movie {
            s.cameraMode = 0x101
            s.recording = .recording
            s.recordSeconds = 754
            s.remainingSeconds = 3 * 3600 + 12 * 60
            s.micLevels = [13, 16, 11, 15, -1, -1, -1, -1, 16, 19, 0]
            s.timecode = "01:02:03:12"
            s.heatWarning = 2
            let movieFixed: [String: (Int, [Int])] = [
                "mshutter": (20833, [10416, 20833, 41666]), "maperture": (400, [400, 560, 800]),
                "miso": (800, [400, 800, 1600]), "mev": (0, [-10, 0, 10]),
            ]
            for control in XSDKControl.movieAll {
                let f = movieFixed[control.id] ?? (1, [1, 2, 3])
                s.controls[control.id] = ControlState(value: f.0, options: f.1)
            }
            s.controls["m.MovieResolution"] = ControlState(value: 2, options: [1, 2, 3, 5])
            s.controls["m.MovieFrameRate"] = ControlState(value: 6, options: [1, 3, 5, 6])
            s.controls["m.MovieFileFormat"] = ControlState(value: 8, options: [1, 5, 8, 9])
            s.controls["m.FlogRecording"] = ControlState(value: 1, options: [1, 2])
        }
        if scene == .astro {
            s.astro = true
            s.loupe = true
            s.controls["focus"]?.value = 1
            s.star = FujiStarFocus.Reading(hfd: 3.4, peak: 0.6, stars: 4)
            s.starHistory = (0..<60).map { 3.4 + 2.5 * abs(sin(Double($0) / 12)) }
            s.starFocus = 512
            s.scanning = "Pass 2, 3 of 7"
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
