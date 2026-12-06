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
    case histogram, grid, center, peaking, zebra, shadowZebra, falseColor, mono, meter
    var id: String { rawValue }
    var label: String {
        switch self {
        case .histogram: return "Histogram"
        case .grid: return "Grid"
        case .center: return "Center mark"
        case .peaking: return "Focus peaking"
        case .zebra: return "Highlight zebra"
        case .shadowZebra: return "Shadow zebra"
        case .falseColor: return "False color"
        case .mono: return "Monochrome liveview"
        case .meter: return "Exposure meter"
        }
    }
}

/// What the decoder works into each frame.
/// A kind of shoot: one choice sets the picture aids, review and the camera
/// mode that kind of work wants. Settings changed afterwards stay changed.
enum TetherWorkMode: String, CaseIterable, Identifiable {
    case studio, product, astro, timelapse, movie
    var id: String { rawValue }
    var label: String {
        switch self {
        case .studio: return "Studio"
        case .product: return "Product"
        case .astro: return "Astro"
        case .timelapse: return "Timelapse"
        case .movie: return "Movie"
        }
    }
    var overlays: Set<TetherOverlay> {
        switch self {
        case .studio: return [.histogram, .grid]
        case .product: return [.histogram, .grid, .center, .zebra]
        case .astro: return [.histogram]
        case .timelapse: return [.histogram, .zebra]
        case .movie: return [.histogram, .falseColor]
        }
    }
    /// Each shot opens large after it lands: for looking at every frame, not for runs.
    var reviewsShots: Bool { self == .studio || self == .product }
}

enum TetherTab: String, CaseIterable { case shoot, astro }

struct TetherEffects: Sendable {
    var peaking = false, zebra = false, shadow = false, falseColor = false, mono = false
    var turns = 0
    var gain: (r: Double, b: Double)?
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
    /// The frame before any picture aid was drawn into it: what the histogram
    /// and the spot meter read, so false color or zebra do not skew them.
    var source: CGImage?
}

/// What follows the picture at a few updates a second.
final class TetherPulse: ObservableObject {
    /// The liveview's exposure in stops from middle grey, and its recent high.
    @Published var meter: Double?
    var meterPeak = 0.0, meterPeakAt = Date.distantPast
    @Published var fps = 0.0
    @Published var slowFrame: NSImage?
}

@MainActor
final class TetherSession: ObservableObject {
    /// FujiDemo: the picture the demo liveview is made from, the exposure it was
    /// shot at (the controls' starting values) and the frame timer.
    var demoSource: CGImage?
    var demoBase: [String: Int] = [:]
    var demoTimer: Timer?
    @Published var grid: TetherGrid {
        didSet { UserDefaults.standard.set(grid.rawValue, forKey: "tether.grid") }
    }
    @Published var gridColor: TetherGridColor {
        didSet { UserDefaults.standard.set(gridColor.rawValue, forKey: "tether.gridColor") }
    }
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

    @Published var phase: Phase = .idle
    /// Set while a lost connection is being re-established; the shooting
    /// screen stays up underneath.
    @Published var reconnectAttempt: Int?
    let live = TetherLive()
    let pulse = TetherPulse()
    var slowFrameAt = Date.distantPast
    /// Changes when the picture appears, goes, or changes shape; not per frame.
    @Published var frameSize: CGSize?
    var frame: NSImage? {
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
                pulse.slowFrame = live.source.map { NSImage(cgImage: $0, size: newValue?.size ?? .zero) } ?? newValue
                if overlays.contains(.meter), let src = live.source ?? live.image,
                   let stops = TetherMeter.stops(in: src, mode: controls["metering"]?.value ?? 3) {
                    // The peak mark holds for two seconds, as on a level meter.
                    if stops >= pulse.meterPeak || now.timeIntervalSince(pulse.meterPeakAt) > 2 { pulse.meterPeak = stops; pulse.meterPeakAt = now }
                    pulse.meter = stops
                } else if pulse.meter != nil { pulse.meter = nil }
                // A spot reading follows the light, not the moment it was taken.
                if let s = spotReading, let src = live.source ?? live.image,
                   let stops = TetherFalseColor.stops(in: src, x: s.x, y: s.y) { spotReading = (s.x, s.y, stops) }
            }
        }
    }
    var fps: Double {
        get { pulse.fps }
        set { pulse.fps = newValue }
    }
    @Published var controls: [String: ControlState] = [:]
    /// Values on their way to the camera, shown dimmed until read back.
    @Published var pending: [String: Int] = [:]
    @Published var banner: Banner?
    @Published var transfer: Transfer?
    @Published var isShooting = false
    @Published var isFocusing = false
    @Published var afBox: (h: Int, v: Int)?
    @Published var afState: AFState?
    @Published var shots: [TetherShot] = []
    @Published var reviewShotID: UUID?
    /// Held beside whatever is being reviewed.
    @Published var compareShotID: UUID?
    /// Laid over the liveview to line up the next frame.
    @Published var ghostShotID: UUID?
    /// The overlay is always the newest shot: onion skin for product and stop motion.
    @Published var ghostFollowsLatest = false
    /// The liveview turned for a camera on its side, in quarter turns clockwise.
    @Published var liveTurns: Int = UserDefaults.standard.integer(forKey: "tether.turns") {
        didSet { UserDefaults.standard.set(liveTurns, forKey: "tether.turns"); refreshEffects() }
    }
    /// A neutral picked on the liveview with a control-click: for the screen
    /// only, the camera's white balance stays as it is.
    @Published var liveWB: (r: Double, b: Double)? { didSet { refreshEffects() } }
    /// Option-click on the liveview: where, and how bright against middle grey.
    @Published var spotReading: (x: Double, y: Double, stops: Double)?
    @Published var ghostOpacity = 0.4
    /// A layout or reference picture from a file, laid over the liveview.
    @Published var overlayFile: NSImage?
    @Published var keywords: String { didSet { UserDefaults.standard.set(keywords, forKey: "tether.keywords") } }
    @Published var caption: String { didSet { UserDefaults.standard.set(caption, forKey: "tether.caption") } }
    /// Barcodes and QR codes read through the lens name the next shots.
    @Published var scanCodes = false { didSet { startMeter() } }
    @Published var code: String?
    /// The loupe's sharpness for subjects without stars: higher is sharper.
    @Published var sharpness: Double?
    @Published var sharpHistory: [Double] = []
    @Published var cropMask: TetherCropMask {
        didSet { UserDefaults.standard.set(cropMask.rawValue, forKey: "tether.crop") }
    }
    @Published var plan: FujiSequencePlan {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(plan), forKey: "tether.plan") }
    }
    @Published var run: TetherRun?
    /// The files of the last sequence, one per frame, for a movie or a stack.
    @Published var lastRun: (kind: FujiSequencePlan.Kind, files: [URL])?
    /// A movie or stack being made, and how far along.
    @Published var making: (title: String, done: Double)?
    @Published var presets: [FujiPreset] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(presets), forKey: "tether.presets") }
    }
    @Published var locks: XSDKCamera.Locks?
    /// XSDK_MODE as the camera reports it; 0x100 and up is movie.
    @Published var cameraMode: Int?
    @Published var recording: XSDKCamera.Recording?
    @Published var recordSeconds: Int?
    @Published var remainingSeconds: Int?
    var isMovie: Bool { (cameraMode ?? 0) >= 0x100 }
    /// Movie mode: L and R peak and hold blocks, 0 to 20; -1 hidden.
    @Published var micLevels: [Int]?
    @Published var timecode: String?
    /// 1 none, 2 caution, 3 warning.
    @Published var heatWarning: Int?
    @Published var cameraName: String { didSet { UserDefaults.standard.set(cameraName, forKey: "tether.cameraName") } }
    var areaLimits: (h: ClosedRange<Int>, v: ClosedRange<Int>, size: ClosedRange<Int>)?
    @Published var lensName: String?
    @Published var firmware: String?
    @Published var macSpace: String?
    /// The Bulb exposure running, and when it ends.
    @Published var bulbEnds: Date?
    /// Night sky: manual focus at the remembered star position, the AF lamp
    /// off, a red window, and the star meter on.
    @Published var astro = false
    /// The window's two sides: shooting, and planning and making a night's sky.
    @Published var tab: TetherTab = .shoot
    @Published var astroPlan: FujiAstroPlan = {
        (UserDefaults.standard.data(forKey: "tether.astroPlan")).flatMap { try? JSONDecoder().decode(FujiAstroPlan.self, from: $0) }
            ?? FujiAstroPlan()
    }() {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(astroPlan), forKey: "tether.astroPlan") }
    }
    /// The shots of the astro run, kept apart: lights and darks, RAW where there is one.
    @Published var astroLights: [UUID] = []
    @Published var astroDarks: [UUID] = []
    var astroCollecting = false
    /// Where the stack's scratch files go; nil picks an external drive with room.
    @Published var scratchFolder: URL? = UserDefaults.standard.url(forKey: "tether.scratch") {
        didSet { UserDefaults.standard.set(scratchFolder, forKey: "tether.scratch") }
    }
    /// Full resolution, or half each way (a quarter of the pixels and the scratch).
    @Published var stackHalf = UserDefaults.standard.bool(forKey: "tether.stackHalf") {
        didSet { UserDefaults.standard.set(stackHalf, forKey: "tether.stackHalf") }
    }
    @Published var workMode: TetherWorkMode? {
        didSet { UserDefaults.standard.set(workMode?.rawValue, forKey: "tether.workMode") }
    }
    /// Where stars were sharp last time, for this camera.
    @Published var starFocus: Int?
    /// A magnified patch of liveview, where stars are measured.
    @Published var loupe = false
    @Published var star: FujiStarFocus.Reading?
    @Published var starHistory: [Double] = []
    /// What a scan is doing, while it runs.
    @Published var scanning: String?
    var beforeAstro: (focus: Int?, lamp: Int?)
    var scalePairs: [(position: Int, scale: Double)] = []
    var focusTarget: Int?
    var meterTask: Task<Void, Never>?
    var scanTask: Task<Void, Never>?
    /// Settings kept at the top of the panel, by id.
    @Published var pinned: [String] {
        didSet { UserDefaults.standard.set(pinned, forKey: "tether.pinned") }
    }
    var liveViewPaused = false
    enum Naming: String, CaseIterable { case time, session, code }
    /// Date and time, or the session's name and a running number.
    @Published var naming: Naming {
        didSet {
            UserDefaults.standard.set(naming.rawValue, forKey: "tether.naming")
            applyNaming()
        }
    }
    @Published var backupFolder: URL?
    @Published var backupProblem: String?
    @Published var bulbSeconds: Int {
        didSet { UserDefaults.standard.set(bulbSeconds, forKey: "tether.bulb") }
    }
    /// LOCK > FUNCTION SELECTION: what the body offers, and what is locked now.
    @Published var lockOptions: [[Int]] = [[], [], []]
    @Published var lockedItems: [Int] = [0, 0, 0]
    /// Custom banks C1 to C7 by name, and ISO AUTO 1 to 3; empty when the body does not answer.
    @Published var customNames: [String] = []
    @Published var isoAutos: [[Int]] = []
    @Published var battery: Int?
    /// "charging", "on USB power" and the like, beside the percentage.
    @Published var batteryPower: String?
    @Published var cardSpace: String?
    @Published var buffered = 0
    @Published var saveTarget: TetherSaveTarget = .macAndCard
    @Published var faces: [XSDKCamera.Face] = []
    @Published var shutterCount: Int?
    @Published var cardProblem: String?
    @Published var focusPosition: Int?
    @Published var focusScale: XSDKCamera.FocusScale?
    @Published var focusRange: (infinity: Int, near: Int, step: Int)?
    @Published var comment: String { didSet { UserDefaults.standard.set(comment, forKey: "tether.comment") } }
    @Published var artist: String { didSet { UserDefaults.standard.set(artist, forKey: "tether.artist") } }
    @Published var copyright: String { didSet { UserDefaults.standard.set(copyright, forKey: "tether.copyright") } }
    @Published var filenamePrefix: String { didSet { UserDefaults.standard.set(filenamePrefix, forKey: "tether.prefix") } }
    @Published var overlays: Set<TetherOverlay> {
        didSet {
            UserDefaults.standard.set(overlays.map(\.rawValue), forKey: "tether.overlays")
            refreshEffects()
            if overlays.contains(.falseColor), !oldValue.contains(.falseColor) { exposurePreviewForFalseColor() }
        }
    }
    @Published var autoReview: Bool {
        didSet { UserDefaults.standard.set(autoReview, forKey: "tether.autoReview") }
    }
    @Published var saveFolder: URL
    /// PC priority: what is set here wins over the body's dials, but DRIVE is
    /// Single only and movie is out of reach. Off is camera priority, which the
    /// SDK manual (1.7) says recent bodies need only: the dials win, every
    /// drive mode and movie open. The user's choice, kept between sessions.
    @Published var lockCamera: Bool {
        didSet {
            UserDefaults.standard.set(lockCamera, forKey: "tether.pcPriority")
            if lockCamera != oldValue { applyPriority() }
        }
    }
    /// The user pressed Disconnect or Cancel: stop reconnecting until they ask
    /// or the camera rejoins.
    @Published var userStopped = false
    var slowSeconds = 0
    var liveViewAdapted = false
    /// Mac stays awake for a session: asleep, its network and the shoot end.
    var awake: NSObjectProtocol?
    var runTask: Task<Void, Never>?
    var completedShots = 0
    var lastArrival = Date.distantPast
    var focusSteps = 0
    var focusMoving = false
    var diskWarned = false
    var arrivalsAtRelease = 0
    var lastWrite = Date.distantPast
    var lastRunID: Date?

    let hotspot: TetherHotspot
    var camera: XSDKCamera?
    var searchTask: Task<Void, Never>?
    var writers: Set<String> = []
    var reviewCloseTask: Task<Void, Never>?
    let shared = PumpShared()
    let closing = DispatchGroup()

    /// State the main actor and the pump thread both touch.
    final class PumpShared: @unchecked Sendable {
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

    let decodeQueue = DispatchQueue(label: "fuji.tether.decode", qos: .userInteractive)
    var metricsTask: Task<Void, Never>?

    init(hotspot: TetherHotspot? = nil) {
        // Off USB there is no network to raise: a stand-in that is never started.
        self.hotspot = hotspot ?? (TetherLink.current == .usb ? TetherHotspot(demo: (.off, nil, nil)) : TetherHotspot())
        let d = UserDefaults.standard
        lockCamera = d.object(forKey: "tether.pcPriority") as? Bool ?? true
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
        shared.backup = backupFolder
        applyNaming()
        workMode = d.string(forKey: "tether.workMode").flatMap(TetherWorkMode.init(rawValue:))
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

    func show(_ text: String, _ tone: NoticeTone) {
        let b = Banner(text: text, tone: tone)
        banner = b
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if self.banner == b { self.banner = nil }
        }
    }


    var isUSB: Bool { TetherLink.current == .usb }

    var isManualFocus: Bool { controls["focus"]?.value == 1 }

    /// Shown as the exposure countdown; not `bulbEnds`, which blocks the controls.
    @Published var sequenceBulbEnds: Date?
    func setBulbEnd(_ date: Date?) { sequenceBulbEnds = date }

    /// The settings that make a picture look the way it does; not the ones
    /// that describe the session, like liveview or the lock button.
    static let presetGroups: [XSDKControl.Group] = [.exposure, .shooting, .look]

    var beforeLoupe: (mode: Int?, zoom: Int?) = (nil, nil)

    /// True when the camera itself is zoomed in.
    var cameraZoomed: Bool { (controls["livezoom"]?.value ?? 1) != 1 }

    var namingTemplate: String { naming == .time ? "GFX_{date}_{time}" : "{name}_{n}" }

    /// Held arrows: the lens keeps moving until let go.
    /// SetFocusOperation answers UNSUPPORTED on the GFX100RF over USB; then a
    /// held arrow repeats the single steps instead, until it is let go.
    var focusDriveByOperation = true
    var focusHold: Task<Void, Never>?
    var focusHeld = false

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
        if scene == .shooting { s.overlays.insert(.meter); s.pulse.meter = 0.7; s.pulse.meterPeak = 1.3 }
        if scene == .astro { s.tab = .astro; s.astroPlan = .suggested(.deepSky, aperture: 2.8) }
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
        s.focusScale = XSDKCamera.FocusScale(current: 0.46, near: 0.45, far: 0.47)  // measured width: about 2% of the scale
        s.faces = [XSDKCamera.Face(x: 0.40, y: 0.42, width: 0.07, height: 0.11, isEye: false, isSelected: true)]
        s.afState = .locked
        let fixed: [String: (Int, [Int])] = [
            "ae": (1, [1, 3, 4, 6]),
            "shutter": (4000, [500, 1000, 2000, 4000, 8000, 16000, 33333]),
            "aperture": (280, [280, 320, 350, 400, 450, 500, 560, 800, 1100, 1600]),
            "iso": (400, [80, 100, 200, 400, 800, 1600, 3200, 6400, 12800]),
            "ev": (10, Array(stride(from: -30, through: 30, by: 10))),
            "focus": (0x8002, [1, 0x8001, 0x8002]),
            "dr": (100, [0xFFFF, 100, 200, 400]),
            "kelvin": (5500, Array(stride(from: 2500, through: 10000, by: 100))),
            "wb": (0x0002, [0x0002, 0x8020, 0x8021, 0x0004, 0x8006, 0x0006, 0x8001, 0x8002, 0x8003, 0x8007]),
            "drive": (4, [4, 2, 3]),
        ]
        for control in XSDKControl.all {
            let tone = ["highlight", "shadow", "color", "sharpness", "clarity"].contains(control.id)
            // Otherwise the values the control's own label names: real codes, so the
            // demo reads like a camera rather than "1, 2, 3".
            let named = (Array(0...300) + Array(0x1000...0x1010) + Array(0x2000...0x2010) + Array(0x8000...0x8030)
                         + [0x3000, 0x4000, 0x5000, 0x6000, 0x7000, 0xFFFF]).filter { control.label($0) != "\($0)" && !control.label($0).hasPrefix("0x") }
            let f = fixed[control.id] ?? (tone ? (control.id == "shadow" ? -10 : 0, [-20, -10, 0, 10, 20, 30, 40].filter { $0 < 30 })
                                                : named.isEmpty ? (1, [1, 2, 3]) : (named[0], named))
            s.controls[control.id] = ControlState(value: f.0, options: f.1)
        }
        // After the loop, which would otherwise give them its 1...3 placeholder.
        s.controls["wbred"] = ControlState(value: -1, options: Array(-9...9))
        s.controls["wbblue"] = ControlState(value: -4, options: Array(-9...9))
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
