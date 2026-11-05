import SwiftUI
import AppKit
import CoreBluetooth
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreWLAN
import CoreLocation
import Network
import UniformTypeIdentifiers
import AVFoundation
import FujiKit
import FujiPTP

/// Asks macOS for the two permissions this app needs, at launch, so the user
/// is not interrupted by a system prompt mid-connection. Both prompts are
/// triggered by *using* the framework, not by declaring anything, so this
/// creates a throwaway CoreBluetooth central and a throwaway local network
/// connection and lets them settle.
@MainActor
final class PermissionsWarmup: NSObject, ObservableObject, CBCentralManagerDelegate {
    private var central: CBCentralManager?
    private var browser: NWBrowser?
    private var locationManager: CLLocationManager?

    func run() {
        // Bluetooth: instantiating CBCentralManager triggers the system prompt.
        central = CBCentralManager(delegate: self, queue: nil,
                                   options: [CBCentralManagerOptionShowPowerAlertKey: true])
        // Local Network: on macOS 15+ the prompt fires for mDNS/Bonjour, not
        // for plain TCP unicast, so start a Bonjour browser for a bogus type
        // long enough for TCC to notice. Cancels itself after 3 seconds.
        let browser = NWBrowser(for: .bonjour(type: "_ptp._tcp.", domain: nil),
                                using: .init())
        self.browser = browser
        browser.browseResultsChangedHandler = { _, _ in }
        browser.start(queue: .global())
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            browser.cancel()
        }
        // Location Services: CoreWLAN needs it to return SSIDs and to hit
        // hidden networks in scans. Ask up front.
        let manager = CLLocationManager()
        locationManager = manager
        manager.requestAlwaysAuthorization()
    }

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {}
}

/// Closing the last window quits the app. Without this a closed window
/// left the process in the Dock with the camera session, keepalive and
/// liveview still running — "the app keeps running in the background".
/// Quitting goes through the willTerminate hook, which closes the session.
final class FujiAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct FujiWirelessMacApp: App {
    @NSApplicationDelegateAdaptor(FujiAppDelegate.self) private var appDelegate
    @StateObject private var permissions = PermissionsWarmup()

    init() {
        if let folder = ProcessInfo.processInfo.environment["FUJI_TETHER_RENDER"] {
            MainActor.assumeIsolated { TetherRender.run(into: folder) }
            exit(0)
        }
    }

    var body: some Scene {
        WindowGroup("Fuji Wireless") {
            RootView()
                .frame(minWidth: 620, minHeight: 480)
                .task { permissions.run() }
        }
        Window("Wireless Tether", id: "tether") {
            TetherView()
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1360, height: 860)
    }
}

// MARK: - Model

/// Owns the whole sequence: BLE handover, WiFi join, PTP session, and slot
/// writing. State lives here so the view stays declarative.
@MainActor
final class Session: ObservableObject {

    enum Phase: Equatable {
        case idle
        case searchingBluetooth
        case connectingBluetooth
        case wakingWiFi
        case joiningNetwork(String)
        case openingSession
        case ready(String)
        case failed(String)
    }

    /// What we tell the camera to do once the PTP session is up. Maps to Fuji's
    /// `ClientState` (0xDF01): 5 = REMOTE_MODE (recipe writes + liveview),
    /// 11 = REMOTE_IMG_VIEW (quiet gallery), 20 = REMOTE_IMG_VIEW_XAPP (XApp
    /// gallery — the mode that populates D620/D621).
    enum CameraMode: String, CaseIterable, Identifiable {
        case gallery, liveview
        public var id: String { rawValue }
        /// ClientState (0xDF01) value. 20 = XApp gallery (bootstrap default).
        /// 22 = XApp remote-liveview. Recipe (DF01=5) was removed — XApp has
        /// no such mode and forcing that transition kills the session.
        public var clientState: UInt16 {
            switch self {
            case .gallery:  return 20
            case .liveview: return 22
            }
        }
        public var label: String {
            switch self {
            case .gallery:  return "Gallery"
            case .liveview: return "Liveview"
            }
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var log: [String] = []
    @Published private(set) var ssid: String?
    @Published private(set) var mode: CameraMode = .gallery
    @Published private(set) var handles: [UInt32] = []
    @Published private(set) var objectCount: UInt32?
    /// Thumbnail JPEG bytes keyed by object handle. Populated on demand by
    /// `fetchGalleryThumbs`; UI renders whatever is currently in here.
    @Published private(set) var thumbs: [UInt32: Data] = [:]
    private var thumbFetchTask: Task<Void, Never>?
    /// Handles the user has ticked in the gallery grid — used for the
    /// "Download selected" batch action.
    @Published var selected: Set<UInt32> = []
    /// Handle whose full-size preview is currently open in the sheet, or nil.
    @Published var previewHandle: UInt32?
    /// Full-size JPEG bytes for the current preview, once downloaded.
    @Published private(set) var previewJPEG: Data?
    /// Progress state for a download in flight: current handle + bytes read.
    @Published private(set) var downloadStatus: String?
    private var downloadTask: Task<Void, Never>?
    /// Full-size preview pull for the open sheet; cancelled when the sheet
    /// closes, another photo is tapped, the mode switches, or the session
    /// closes. The library polls Task.isCancelled between chunks.
    private var previewTask: Task<Void, Never>?
    /// The sync flow (outer loop) and its in-flight per-object pull.
    private var syncTask: Task<Void, Never>?
    private var syncDownloadTask: Task<String?, Never>?
    @Published private(set) var liveviewFrames: Int = 0
    @Published private(set) var liveviewBytes: Int = 0
    /// Latest liveview frame already decoded to NSImage on a background task
    /// (with false-color applied if the toggle is on). SwiftUI just displays
    /// the cached image — no main-actor decode work per frame.
    @Published private(set) var liveviewImage: NSImage?
    /// User-toggle for the false-color exposure overlay in liveview.
    @Published var falseColor: Bool = false
    // Client-side liveview overlays — pure SwiftUI/CoreImage, no camera talk.
    @Published var overlayGrid: Bool = false
    @Published var overlayCenter: Bool = false
    @Published var overlayLevel: Bool = false
    @Published var overlayHist: Bool = false
    @Published var overlayZebra: Bool = false
    @Published var overlayPeaking: Bool = false
    @Published var zoom100: Bool = false
    /// Aspect ratio guide overlay. .off shows nothing.
    @Published var aspectGuide: AspectGuide = .off
    /// Latest tilt reading from the camera's accelerometer (0xD216) in
    /// degrees. Roll = clockwise tilt from horizontal; pitch = nose-up.
    /// nil = never polled or camera doesn't expose the property.
    @Published var tiltDegrees: (roll: Double, pitch: Double)?
    /// Latest value of every property code the camera has ever reported via
    /// the D212 event stream. Live-updated by keepalive. Live-controls read
    /// current values from here; writes push through `writeSetting`.
    @Published private(set) var settings: [UInt16: Int64] = [:]
    /// Best-effort battery percent (0..100) resolved from whichever code
    /// the camera actually reports. Order preferred:
    ///   1. Standard 0x5001 (BatteryLevel) — Fuji X-T3+ answers here with
    ///      Range.MaxValue that we normalise: v * 100 / max.
    ///   2. 0xD36B (FUJI_BatteryInfo2) — ASCII CSV "percent,..,..". Take field 0.
    ///   3. 0xD242 (FUJI_BatteryLevel icon-index) — v * 100 / max via desc.
    /// Resolved once per liveview entry; nil if none of the three worked.
    @Published var batteryPercent: Int? = nil
    /// Max value on the 0x5001 / 0xD242 icon scale, read from
    /// GetDevicePropDesc.Range.MaxValue. Used to normalize the icon value
    /// to percent. Default 10 matches X-T3 dumps.
    @Published var batteryMax: Int = 10
    /// Descriptor probe (38 GetPropDesc round-trips) done once per session;
    /// re-entries into liveview skip it — the camera intermittently wedges
    /// on re-entry probes and the answers never change anyway.
    private var hasSeededDescriptors = false
    /// Allowed values per property code, from GetDevicePropDesc. Populated on
    /// liveview entry so numeric tiles (ISO/Shutter/EV/F/Focus/tone sliders)
    /// can render a picker with the exact steps the camera accepts, rather
    /// than being stuck read-only. Empty list = read-only (no descriptor
    /// available or property is a range too large to enumerate sanely).
    @Published private(set) var allowedValues: [UInt16: [Int64]] = [:]
    /// Data-type per property code (from descriptor). Needed by writeSetting
    /// so we send the right payload width — the write MISMATCH bug the whole
    /// team spent hours on was caused by sending UINT8 (dataType=2) payload
    /// for UINT16 (dataType=4) properties.
    @Published private(set) var dataTypes: [UInt16: UInt16] = [:]
    /// Set of PTP property codes we've already logged as arriving via the
    /// D212 event stream — first occurrence is logged in full so we can
    /// diff against the known-code list and find undocumented properties
    /// (e.g. the "actual current ISO" code the XApp UI displays but no
    /// OSS reverse-engineering project has identified).
    private var seenEventCodes: Set<UInt16> = []
    /// True while a mode switch (or any post-connect long-running PTP
    /// sequence) is in flight. The UI hides the mode-specific panels
    /// while this is true so the user doesn't see stale controls or click
    /// through a half-committed state.
    @Published private(set) var isBusy: Bool = false
    private var keepaliveTask: Task<Void, Never>?

    // These do their own socket I/O and are always driven serially by one
    // Task at a time. Marking them nonisolated lets us call them from a
    // Task.detached without triggering the main-actor isolation guard.
    nonisolated(unsafe) private let ble = FujiBLEClient()
    nonisolated(unsafe) private let ptp = FujiXAppSession()
    private var work: Task<Void, Never>?
    private var liveviewTask: Task<Void, Never>?
    // Split reader / publisher — see startLiveview() for why. LiveviewSlot is
    // a single-frame drop-oldest mailbox; the reader task overwrites it at
    // wire speed while the publisher pulls at 15 fps.
    private var liveviewReaderTask: Task<Void, Never>?
    private var liveviewPublisherTask: Task<Void, Never>?
    private var liveviewSlot: LiveviewSlot?

    // Persistent session log so we can see the last thing the app did
    // before macOS killed it (crashes here almost never generate a
    // DiagnosticReport — no signal, just an unresponsive Force Quit).
    // Every append() flushes to this file; on launch we scan for the
    // most recent session-end marker to spot a prior crash.
    /// Exposed so the log column's "File" button can open the full wire
    /// trace (fileOnly entries never appear in the on-screen log).
    static var sessionLogFileURL: URL { sessionLogURL }
    private static let sessionLogURL: URL = {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/FujiWireless", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("session.log")
    }()
    // nonisolated because the heartbeat timer and deinit both need to write
    // from off the main actor. Access is serialized through logFileLock.
    nonisolated(unsafe) private var logFileHandle: FileHandle?
    private let logFileLock = NSLock()
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]
        return f
    }()

    // A wall-clock heartbeat on a background timer so the log records
    // that the process was alive at time T even if the main actor
    // eventually gets wedged. If the last line before a kill is a plain
    // "alive at T", we know the wedge happened after T with nothing
    // else running.
    private var heartbeatTimer: DispatchSourceTimer?

    init() {
        // Belt and braces next to SO_NOSIGPIPE on every socket: a write to a
        // socket the camera closed must surface as EPIPE, never kill the app.
        signal(SIGPIPE, SIG_IGN)
        ble.onLog = { [weak self] line in Task { @MainActor in self?.append(line) } }
        ptp.onLog = { [weak self] line in Task { @MainActor in self?.append(line) } }
        // Full wire trace — every transaction with sent/received hex goes to
        // the session file (~/Library/Logs/FujiWireless/session.log). Not
        // shown in the UI log to keep it readable; open the file for the
        // byte-level record of exactly what the camera sent back.
        ptp.onWireLog = { [weak self] line in
            Task { @MainActor in self?.append(line, fileOnly: true) }
        }
        ptp.onShutterPreview = { [weak self] bytes in
            Task { @MainActor in self?.lastShotPreview = bytes }
        }
        openLogFile()
        checkPreviousSession()
        startHeartbeat()
        registerTerminateHook()
    }

    /// SwiftUI doesn't run Session.deinit synchronously on ⌘Q, so the Fuji
    /// goodbye ritual gets skipped and the camera stays in remote mode. Hook
    /// NSApplication.willTerminateNotification to run ptp.close() inline
    /// before the process exits.
    private func registerTerminateHook() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.append("app terminating — running clean shutdown")
            // Synchronous and BOUNDED: macOS gives willTerminate only a few
            // seconds before SIGKILL. If a close is already in flight this
            // waits for it (up to the same budget) instead of returning while
            // CloseSession is still on the wire.
            self.ptp.close(deadline: Date().addingTimeInterval(3), releaseOwnership: self.claimOwnership)
            self.writeCleanShutdownMarker()
        }
    }

    /// Marker for whoever reads the file after a crash: if this line is
    /// missing at the end of a session, the process was killed rather than
    /// shut down cleanly. SwiftUI never runs Session.deinit on ⌘Q, so the
    /// terminate hook writes it too; written at most once.
    private var wroteCleanMarker = false
    private func writeCleanShutdownMarker() {
        guard !wroteCleanMarker, let h = logFileHandle else { return }
        wroteCleanMarker = true
        let stamp = Self.iso.string(from: Date())
        let line = "\(stamp) --- session ended cleanly ---\n"
        if let data = line.data(using: .utf8) {
            try? h.write(contentsOf: data)
            try? h.synchronize()
        }
    }

    deinit {
        heartbeatTimer?.cancel()
        // deinit is nonisolated: write the marker inline (stored properties
        // are reachable here) under the same once-only flag the terminate
        // hook uses.
        guard !wroteCleanMarker, let h = logFileHandle else { return }
        wroteCleanMarker = true
        let stamp = Self.iso.string(from: Date())
        if let data = "\(stamp) --- session ended cleanly ---\n".data(using: .utf8) {
            try? h.write(contentsOf: data)
            try? h.synchronize()
        }
    }

    /// Opens the append-mode file handle. All log lines go there in
    /// addition to the in-memory buffer.
    private func openLogFile() {
        let url = Self.sessionLogURL
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        logFileHandle = try? FileHandle(forWritingTo: url)
        try? logFileHandle?.seekToEnd()
        writeToLogFile("--- session started at \(Self.iso.string(from: Date())) pid=\(getpid()) ---")
    }

    /// Loads the previous session's tail into the on-screen log so the UI
    /// isn't empty on relaunch, and prepends a marker saying whether that
    /// session ended cleanly or was killed.
    private func checkPreviousSession() {
        guard let data = try? Data(contentsOf: Self.sessionLogURL) else { return }
        guard let text = String(data: data, encoding: .utf8) else { return }
        // Look at last ~64 KB only.
        let tail = text.suffix(64_000)
        // Find the previous "session started" marker before ours (last one is
        // ours; look for the one before that).
        let starts = tail.split(separator: "\n").filter { $0.contains("--- session started") }
        guard starts.count >= 2 else { return }
        let previousStart = String(starts[starts.count - 2])
        // Scan lines between the previous start and the current start.
        var prevLines: [String] = []
        var pastPrevStart = false
        for line in tail.split(separator: "\n") {
            if String(line) == previousStart { pastPrevStart = true; continue }
            if line.contains("--- session started") && pastPrevStart { break }
            if pastPrevStart { prevLines.append(String(line)) }
        }
        guard !prevLines.isEmpty else { return }
        let last = prevLines.last!
        // Trim the timestamp prefix (26 chars: 2026-08-21T00:12:59Z + space)
        // so replayed lines match the on-screen format of new lines.
        func trimStamp(_ s: String) -> String {
            guard s.count > 21, s.contains("Z ") else { return s }
            if let sp = s.firstIndex(of: " ") { return String(s[s.index(after: sp)...]) }
            return s
        }
        let clean = last.contains("--- session ended cleanly ---")
        // Replay up to 100 lines of history from the previous session.
        let replay = prevLines.suffix(100).map(trimStamp)
        for line in replay { log.append(line) }
        // Marker so it's visible where the replay ends.
        if clean {
            append("─── previous session ended cleanly ───")
        } else {
            append("─── PREVIOUS SESSION APPEARS TO HAVE CRASHED ───")
        }
    }

    /// When the last line hit the file — the idle marker uses this so it
    /// only speaks into silence.
    nonisolated(unsafe) private var lastLogWrite = Date()

    nonisolated private func writeToLogFile(_ line: String) {
        logFileLock.lock()
        defer { logFileLock.unlock() }
        lastLogWrite = Date()
        guard let h = logFileHandle else { return }
        let stamp = Self.iso.string(from: Date())
        let out = "\(stamp) \(line)\n"
        if let data = out.data(using: .utf8) {
            try? h.write(contentsOf: data)
            try? h.synchronize()  // fsync so a kill loses nothing.
        }
    }

    /// Idle marker on its own DispatchQueue so it survives a wedged main
    /// actor. It exists to prove the process was alive during a silent
    /// stretch — so it only writes when the log has actually gone quiet.
    /// Previously it wrote every 5 s unconditionally, which buried the
    /// wire trace in thousands of "heartbeat" lines and made the log
    /// hard to read; that was pure noise, because a heartbeat next to
    /// ordinary log lines proves nothing they don't already prove.
    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let quietFor = Date().timeIntervalSince(self.lastLogWrite)
            guard quietFor >= 30 else { return }
            self.writeToLogFile(String(format: "— still alive, no activity for %.0f s —", quietFor))
        }
        timer.resume()
        heartbeatTimer = timer
    }

    // MARK: - Actions

    func connect(clientName: String = "FujiWirelessMac",
                 opcode: [UInt8] = [0x04, 0x00]) {
        cancel()
        self.mode = .gallery
        work = Task { await self.runConnect(clientName: clientName, opcode: opcode, mode: .gallery) }
    }

    /// Switches the camera mode on an already-open session by rewriting
    /// `ClientState` (0xDF01). Also refreshes gallery handles and, for
    /// liveview, opens the 55742 socket; for other modes it makes sure the
    /// stream is stopped.
    func switchMode(_ newMode: CameraMode) {
        guard case .ready = phase, !isBusy else { return }
        // A preview/download pull holds the command channel for seconds;
        // queueing the mode switch behind it is the hang users saw. Cancel
        // the pull (it unwinds between chunks) and wait, bounded, for the
        // channel — enterRemoteMode refuses outright if it is still held.
        if ptp.transferActive { cancelTransfers("mode switch to \(newMode)") }
        // NOTE: don't stopLiveview() here (which closes aux sockets). If we
        // close before sending TerminateOpenCapture, the Terminate hangs
        // ("camera stopped answering mid-read") because the camera relies
        // on the socket-open state to answer that transaction. We now
        // Terminate inside the batch FIRST, then stop the reader / close
        // sockets AFTER the batch completes (see leavingLiveview handling
        // below and the post-batch cleanup at the end of this Task).
        isBusy = true
        Task {
            defer { self.isBusy = false }
            var waitedTicks = 0
            while self.ptp.transferActive, waitedTicks < 40 {
                try? await Task.sleep(nanoseconds: 100_000_000); waitedTicks += 1
            }
            if self.ptp.transferActive {
                self.append("switchMode: a transfer still holds the channel after 4 s — refused, try again")
                return
            }
            let cs = newMode.clientState
            // Snapshot the previous mode on the main actor before entering the
            // detached PTP batch — the batch runs on a background thread and
            // can't reach @Published state without hopping back.
            let prevMode = self.mode
            typealias ModeSwitchResult = (Bool, String?, UInt32?, [UInt32], [UInt16: Int64], [UInt16: [Int64]], [UInt16: UInt16], Data?)
            let result: (ok: Bool, err: String?, count: UInt32?, hs: [UInt32], seeds: [UInt16: Int64], allowed: [UInt16: [Int64]], types: [UInt16: UInt16], blob: Data?) =
                await Task.detached { [weak self] () -> ModeSwitchResult in
                    guard let self else { return (false, "session gone", nil, [], [:], [:], [:], nil) }
                    return self.ptp.batch { () -> ModeSwitchResult in
                    let seeds: [UInt16: Int64] = [:]
                    let allowedSeeds: [UInt16: [Int64]] = [:]
                    let dataTypeSeeds: [UInt16: UInt16] = [:]
                    var liveBlob: Data?
                    do {
                        // Leaving liveview: Terminate the open-capture from
                        // the previous entry BEFORE we stop the reader /
                        // close aux sockets. Skipping this once produced
                        // "nested InitiateOpenCapture" state that hung the
                        // next liveview re-entry and reset the session.
                        // Doing it here with sockets STILL open is the fix
                        // — the earlier "Terminate timed out mid-read" was
                        // because stopLiveview() closed the aux sockets
                        // first and the camera can't answer Terminate in
                        // that state. libfuji fuji_end_liveview terminates
                        // while everything is still open.
                        let leavingLiveview = prevMode == .liveview && newMode != .liveview
                        if leavingLiveview {
                            if self.ptp.lastCaptureTxid != 0 {
                                let tx = self.ptp.lastCaptureTxid
                                do {
                                    let r = try self.ptp.transact(0x1018, params: [tx], readTimeout: 3)
                                    self.ptp.onLog?("liveview: TerminateOpenCapture(txid=\(tx)) → 0x\(String(format: "%04X", r.code))")
                                } catch {
                                    self.ptp.onLog?("liveview: TerminateOpenCapture(txid=\(tx)) failed — \(error.localizedDescription)")
                                }
                                self.ptp.lastCaptureTxid = 0
                            }
                            self.ptp.drainEvents("post-liveview")
                            // Do NOT close the aux sockets. Measured on this
                            // GFX100RF: after Terminate+close, the next
                            // 0x101C does NOT re-arm the camera's 55741/55742
                            // listeners — all reconnects time out while the
                            // cmd channel stays healthy. The hkr/malc0mn
                            // per-stream-redial pattern belongs to older
                            // bodies; this one follows libfuji's rule:
                            // sockets open ONCE per session, kept until
                            // ptp.close(). Re-entry re-issues 0x101C and the
                            // existing sockets resume.
                        }

                        // libfuji fuji_config_image_gallery order (fuji.c:275+):
                        //   1) DF00 CameraState = 6 (REMOTE_ACCESS)
                        //   2) fuji_get_events() TWICE — camera confirms
                        //      CameraState AND pushes property refresh
                        //   3) DF01 ClientState = target (20 gallery / 22 live)
                        //
                        // Doing DF01 first (my old order) left DF00 stale and
                        // the camera treated the session as half-open —
                        // exactly why 0x9054 SessionNotOpen was reproducing.
                        if newMode == .liveview {
                            // The liveview entry order is owned by the
                            // library (the 2026-08-24 recipe), so the mock
                            // test can pin it: DF00=6 → DF01=22 → DF2A →
                            // fresh 0x101C → 0x902B → sockets.
                            liveBlob = try self.ptp.enterRemoteMode(interface: "en0")
                        } else {
                            try self.ptp.setProp16(0xDF00, 6, readTimeout: 5)
                            self.ptp.drainEvents("post-DF00")
                            self.ptp.drainEvents("post-DF00")
                            try self.ptp.setProp16(0xDF01, cs, readTimeout: 5)
                            self.ptp.drainEvents("post-DF01")
                        }
                        if newMode == .gallery {
                            // fuji_xapp_config_gallery re-arm ritual. Same
                            // sequence as xappSetup so the extension-object
                            // stream re-arms after leaving liveview. Without
                            // this, 0x9054 on real handles returns 0x2002.
                            do {
                                let df28 = try self.ptp.getProp(0xDF28)
                                try self.ptp.setProp(0xDF28, payload: df28)
                                self.ptp.onLog?("gallery: DF28 re-armed (\(df28.count) B)")
                            } catch {
                                self.ptp.onLog?("gallery: DF28 re-arm failed — \(error.localizedDescription)")
                            }
                            do {
                                try self.ptp.setProp16(0xD226, 0, readTimeout: 3)
                                try self.ptp.setProp16(0xD227, 0, readTimeout: 3)
                                self.ptp.onLog?("gallery: D226/D227 re-armed")
                            } catch {
                                self.ptp.onLog?("gallery: D226/D227 re-arm failed — \(error.localizedDescription)")
                            }
                        }
                        if newMode != .liveview {
                            for _ in 0..<3 { self.ptp.drainEvents("mode-switch") }
                        }
                    } catch {
                        return (false, error.localizedDescription, nil, [], seeds, allowedSeeds, dataTypeSeeds, liveBlob)
                    }
                    guard newMode == .gallery else { return (true, nil, nil, [], seeds, allowedSeeds, dataTypeSeeds, liveBlob) }
                    do {
                        let snap = try self.ptp.refreshGallery()
                        self.ptp.onLog?("gallery: refresh → \(snap.objectCount.map(String.init) ?? "?") objects, \(snap.handles.count) handles")
                        return (true, nil, snap.objectCount, snap.handles, seeds, allowedSeeds, dataTypeSeeds, liveBlob)
                    } catch {
                        self.ptp.onLog?("gallery: refresh failed (\(error.localizedDescription))")
                        return (true, nil, nil, [], seeds, allowedSeeds, dataTypeSeeds, liveBlob)
                    }
                    } // batch
                }.value
            if !result.ok {
                append("mode switch failed: \(result.err ?? "unknown")")
                return
            }
            mode = newMode
            append("mode → \(newMode.label) (ClientState=\(cs))")
            // Value/enum/dataType now come entirely from applyCapabilities
            // (the 0x902B blob) and the event stream. result.seeds/allowed/
            // types are always empty since the GetPropDesc sweep was
            // removed; the merge loops that consumed them are gone.
            _ = result.seeds; _ = result.allowed; _ = result.types
            if newMode == .gallery {
                objectCount = result.count
                handles = result.hs
                append("gallery: \(result.count.map(String.init) ?? "?") objects, \(result.hs.count) handles read")
            }
            // Post-batch cleanup: only NOW close the aux sockets if we've
            // just left liveview. The Terminate above ran while sockets
            // were still open (fixing the mid-read hang); this teardown
            // completes what stopLiveview used to do too early.
            if prevMode == .liveview && newMode != .liveview {
                stopLiveview()
            }
            if let blob = result.blob { applyCapabilities(blob) }
            if newMode == .liveview {
                hasSeededDescriptors = true
                // App ownership (0xD38C=1 PC Mode + 0xD207=2 PriorityMode)
                // is now OPT-IN. Fujifilm's SDK calls 0xD207=2 "PC priority
                // mode", and section 1.7 of its programming reference is
                // devoted to Camera-priority vs PC-priority. Measured here:
                // with ownership claimed, a BLE release reaches the camera
                // (the GATT write succeeds, "shutter fired") and still no
                // frame is taken. Claiming PC priority while the PC has no
                // working release path is a plausible way to lock the body
                // out of its own shutter, so the default is now to leave
                // the camera in charge. Toggle it in Settings to A/B it.
                if claimOwnership {
                    Task.detached { [weak self] in self?.ptp.claimAppOwnership() }
                } else {
                    append("app-owns: SKIPPED (camera keeps priority) — toggle in the palette to claim")
                }
                // The controllable set changes with camera state, so it is
                // re-read on every liveview entry rather than cached from
                // connect.
                refreshCapabilities()
                // Auto-open the sockets and start reading — no reason to
                // make the user hit Start after switching.
                startLiveview()
                // Kick off battery source detection whenever we (re-)enter
                // liveview. Cheap probe; result feeds StatusHUD's BAT pill.
                detectBattery()
            }
        }
    }

    /// Scans the camera's BLE surface and dumps every service + characteristic
    /// grouped by service, so we can spot the "wake" service that tiredboffin
    /// describes as advertised only in standby. Prints the properties so
    /// writable candidates for a wake payload are obvious.
    func enumerateBLE(clientName: String = "FujiWirelessMac") {
        cancel()
        work = Task {
            do {
                self.phase = .searchingBluetooth
                let candidates = try await self.ble.scan(timeout: 6)
                guard let camera = self.ble.bestCandidate(from: candidates) else {
                    self.phase = .failed("no camera in range"); return
                }
                try await self.ble.connect(camera)
                try await self.ble.performHandshake(clientName: clientName)

                let known: [String: String] = [
                    "A9D2B304-E8D6-4902-8336-352B772D7597": "advSecure",
                    "123D8F06-62A1-4935-9322-833C531EE225": "pairService",
                    "4E941240-D01D-46B9-A5EA-67636806830B": "notxService",
                    "6514EB81-4E8F-458D-AA2A-E691336CDFAC": "shutterService",
                    "F557D96B-8284-4667-8793-B971C1DECA2A": "status",
                    "85B9163E-62D1-49FF-A6F5-054B4630D4A1": "identify",
                    "ABA356EB-9633-4E60-B73F-F52516DBD671": "pairToken",
                    "7FCF49C6-4FF0-4777-A03D-1A79166AF7A8": "shutter",
                    "C95D91AE-B247-4D6D-8661-7DD5D6A0F85B": "geotagInterval",
                    "AD06C7B7-F41A-46F4-A29A-712055319122": "geotagUpdate",
                ]
                func label(_ uuid: String) -> String {
                    known[uuid.uppercased()] ?? "unknown"
                }

                let rows = self.ble.discoveredCharacteristics()
                let bySvc = Dictionary(grouping: rows) { $0.service }
                self.append("=== \(bySvc.count) services / \(rows.count) characteristics ===")
                for (svc, chars) in bySvc.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                    let svcLabel = label(svc.uuidString)
                    self.append("SVC \(svc.uuidString) — \(svcLabel)")
                    for c in chars.sorted(by: { $0.characteristic.uuidString < $1.characteristic.uuidString }) {
                        var props: [String] = []
                        if c.readable   { props.append("R") }
                        if c.writable   { props.append("W") }
                        if c.notifiable { props.append("N") }
                        self.append("  \(c.characteristic.uuidString) [\(props.joined())] \(label(c.characteristic.uuidString))")
                    }
                }
                self.phase = .idle
            } catch {
                self.append("enumerate failed: \(error.localizedDescription)")
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    /// Tries the standalone "wake" characteristic tiredboffin describes as
    /// advertised only in standby, cycling through a few short payloads. After
    /// each write, retries startCameraWiFi — a reply that isn\'t 0x0080 (busy)
    /// means the camera woke up.
    func tryWake(clientName: String = "FujiWirelessMac") {
        cancel()
        let wakeService = CBUUID(string: "3B46EC2B-48BA-41FD-B1B8-ED860B60D22B")
        _ = wakeService  // documentation
        let wakeChar = CBUUID(string: "0F36EC14-29E5-411A-A1B6-64EE8383F090")
        let payloads: [Data] = [
            Data([0x01]),
            Data([0x00]),
            Data([0xFF]),
            Data([0x01, 0x00]),
            Data([0x00, 0x01]),
            Data([0x01, 0x00, 0x00, 0x00]),
        ]
        work = Task {
            do {
                self.phase = .searchingBluetooth
                let candidates = try await self.ble.scan(timeout: 6)
                guard let camera = self.ble.bestCandidate(from: candidates) else {
                    self.phase = .failed("no camera in range"); return
                }
                try await self.ble.connect(camera)
                try await self.ble.performHandshake(clientName: clientName)
                for payload in payloads {
                    let hex = payload.map { String(format: "%02X", $0) }.joined()
                    self.append("wake attempt: write \(hex) to 0F36EC14")
                    do {
                        try await self.ble.write(wakeChar, payload)
                    } catch {
                        self.append("  write failed: \(error.localizedDescription)")
                        continue
                    }
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    do {
                        let info = try await self.ble.startCameraWiFi(opcode: [0x04, 0x00])
                        self.append("  WOKEN: SSID \(info.ssid)")
                        self.phase = .idle
                        return
                    } catch {
                        self.append("  still refusing: \(error.localizedDescription)")
                    }
                }
                self.append("no payload woke the camera")
                self.phase = .idle
            } catch {
                self.append("wake sweep failed: \(error.localizedDescription)")
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    /// Nudges the camera out of standby by firing the shutter over BLE.
    /// Camera in "Bluetooth during power off" reachable-but-refusing state
    /// returns 0x0080 to a WiFi request; this shutter tap is what furble uses
    /// as a wake, and often the second WiFi request lands after.
    func wake(clientName: String = "FujiWirelessMac") {
        cancel()
        work = Task {
            do {
                self.phase = .searchingBluetooth
                let candidates = try await self.ble.scan(timeout: 6)
                guard let camera = self.ble.bestCandidate(from: candidates) else {
                    self.phase = .failed("no camera in range"); return
                }
                self.append("waking \(camera.describeLine)")
                try await self.ble.connect(camera)
                try await self.ble.performHandshake(clientName: clientName)
                try await self.ble.fireShutter()
                self.append("shutter fired — camera should wake")
                self.phase = .idle
            } catch {
                self.append("wake failed: \(error.localizedDescription)")
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() {
        work?.cancel(); work = nil
        cancelTransfers("session cancelled")
        stopLiveview()
        stopFetchThumbs()
        stopKeepalive()
        ptp.close(deadline: Date().addingTimeInterval(3), releaseOwnership: claimOwnership)
        Task { await self.ble.disconnect() }
        resetCameraCaches()
        if phase != .idle { phase = .idle }
    }

    /// User-triggered graceful close on an open session. Same steps as
    /// `cancel()` but done in an order that lets ptp.close() actually
    /// deliver the CloseSession opcode + Fuji goodbye packet before the
    /// socket is torn down — the camera then leaves remote mode on its
    /// own instead of needing a battery pull.
    /// True from the first close click until the session is down; a second
    /// click is a no-op (the library-side close also waits for an in-flight
    /// one, so ⌘Q during a close still finishes the sequence).
    @Published private(set) var isClosingSession = false

    func close() {
        guard !isClosingSession else { append("close: already closing"); return }
        isClosingSession = true
        append("close: user requested")
        // Stop keepalive first so it doesn't race the goodbye transact on
        // the command socket lock.
        stopKeepalive()
        cancelTransfers("session closing")
        stopLiveview()
        stopFetchThumbs()
        let releaseOwnership = claimOwnership
        Task {
            // One bounded call, off the main actor: D207 release (only if we
            // claimed priority), drain, TerminateOpenCapture, CloseSession,
            // goodbye — or the abort path when a transfer holds the channel.
            await Task.detached { [weak self] in
                self?.ptp.close(deadline: Date().addingTimeInterval(6), releaseOwnership: releaseOwnership)
            }.value
            await self.ble.disconnect()
            self.append("disconnected — camera should be back in normal mode")
            self.resetCameraCaches()
            if self.phase != .idle { self.phase = .idle }
            self.isClosingSession = false
        }
    }

    /// 1 Hz D212 (EventsList) poll. libfuji comment: "IIRC camera stops
    /// responding if this isn't done during setup". Without this poll the
    /// camera drops the PTP session after ~30 s of mode churn.
    private func startKeepalive() {
        stopKeepalive()
        append("keepalive: starting 1 Hz D212 poll")
        keepaliveTask = Task.detached { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                guard let self else { return }
                if self.ptp.streamDesynced {
                    await MainActor.run { self.append("keepalive: stream desynced — stopping") }
                    return
                }
                do {
                    let events = try await Task.detached { [weak self] () -> [(UInt16, UInt32)] in
                        try self?.ptp.pollEvents() ?? []
                    }.value
                    tick += 1
                    if !events.isEmpty {
                        // Cache every property the camera reports so the live
                        // controls can show real current values.
                        await MainActor.run {
                            for (code, value) in events {
                                // The event blob carries every value as a
                                // u32. For a property the camera declares
                                // INT16 that means a negative value arrives
                                // as its unsigned image: -2000 EV comes
                                // through as 63536, which is why the EV tile
                                // read "+64 EV". Sign-extend using the width
                                // the camera itself reported (0x902B), then
                                // our SDK table, then the wire fallback.
                                // One decoder shared with 0x902B parsing:
                                // unknown width is UINT32, so ISO AUTO is the
                                // same number in both caches.
                                let width = self.dataTypes[code]
                                    ?? fujiSDKPropertyTypes[code]
                                    ?? FujiHelpers.wireDataTypeFallback[code]
                                let newVal = FujiPTPClient.decodeEventValue(value, dataType: width)
                                let oldVal = self.settings[code]
                                self.settings[code] = newVal
                                if code == 0x500E, let old = oldVal, old != newVal {
                                    // The exposure program decides whether the
                                    // camera offers aperture or EV: re-read
                                    // 0x902B so the tiles follow the dial.
                                    self.append("exposure program changed \(old) → \(newVal) — refreshing capabilities")
                                    self.refreshCapabilities()
                                }
                                if let p = self.pendingWrites[code] {
                                    let nowT = Date().timeIntervalSinceReferenceDate
                                    switch WritePolicy.classify(event: code, value: newVal, pending: p, now: nowT) {
                                    case .reverted(let v):
                                        self.pendingWrites.removeValue(forKey: code)
                                        self.unverifiedWrites.removeValue(forKey: code)
                                        self.append(String(format: "setting → 0x%04X REVERTED by camera: wrote %lld, body restored %lld", code, p.value, v))
                                        self.recordWriteOutcome(code, .reverted(v))
                                    case .confirmed:
                                        self.pendingWrites.removeValue(forKey: code)
                                        self.unverifiedWrites.removeValue(forKey: code)
                                    case .unrelated:
                                        if nowT - p.at > 1.5 { self.pendingWrites.removeValue(forKey: code) }
                                    }
                                }
                                if self.seenEventCodes.insert(code).inserted {
                                    // First sighting of this code — full raw dump.
                                    self.append(String(format: "event NEW 0x%04X = %d (0x%08X)", code, Int32(bitPattern: value), value))
                                } else if let old = oldVal, old != newVal {
                                    // VALUE CHANGE — previously silent, which
                                    // hid AF-status transitions, shots-left
                                    // countdown, live metered shutter, etc.
                                    let label = FujiPropertyValues.label(code: code, value: newVal)
                                    self.append(String(format: "event 0x%04X: %d → %d%@",
                                                       code, old, newVal,
                                                       label.map { " (\($0))" } ?? ""))
                                }
                            }
                        }
                    }
                    if tick % 15 == 0 {
                        let n = events.count
                        await MainActor.run {
                            self.append("keepalive[\(tick)]: alive (\(n == 0 ? "no events" : "\(n) events / tick"))")
                        }
                    }
                    // 1 Hz AFStatus poll — used by StatusHUD to show
                    // AF idle/searching/locked/failed. Cheap round-trip.
                    if await MainActor.run(body: { self.mode == .liveview }) {
                        let d = try? await Task.detached { [weak self] () -> Data? in
                            try self?.ptp.getProp(0xD209, readTimeout: 1)
                        }.value
                        if let d = d, d.count >= 2 {
                            let raw = d.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }.littleEndian
                            await MainActor.run { self.afStatus = Int(raw) }
                        }
                    }
                    // Try to pick up the camera's accelerometer (0xD216)
                    // whenever the LVL overlay is on and we're in liveview.
                    // Cheap 1 Hz poll — no impact on video framerate.
                    let want = await MainActor.run { self.overlayLevel && self.mode == .liveview }
                    if want {
                        do {
                            let d = try await Task.detached { [weak self] () -> Data? in
                                try self?.ptp.getProp(0xD216, readTimeout: 1)
                            }.value
                            if let d, d.count >= 6 {
                                // Three little-endian int16s: X, Y, Z gravity
                                // components. Roll ≈ atan2(x, z), pitch ≈
                                // atan2(-y, z). If bytes don't parse this
                                // way we'll see the raw log and swap.
                                func i16(_ o: Int) -> Int16 {
                                    d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: Int16.self) }.littleEndian
                                }
                                let x = Double(i16(0)), y = Double(i16(2)), z = Double(i16(4))
                                let roll = atan2(x, z) * 180 / .pi
                                let pitch = atan2(-y, z) * 180 / .pi
                                await MainActor.run {
                                    self.tiltDegrees = (roll, pitch)
                                    if self.seenEventCodes.insert(0xD216).inserted {
                                        let hex = d.map { String(format: "%02x", $0) }.joined()
                                        self.append("tilt: 0xD216 first read \(d.count) B [\(hex)] → x=\(Int(x)) y=\(Int(y)) z=\(Int(z))")
                                    }
                                }
                            } else if let d {
                                await MainActor.run {
                                    self.append("tilt: 0xD216 too short (\(d.count) B)")
                                    self.overlayLevel = false   // stop retrying
                                }
                            }
                        } catch {
                            let msg = error.localizedDescription
                            await MainActor.run {
                                self.append("tilt: 0xD216 read failed — \(msg)")
                                self.overlayLevel = false
                            }
                        }
                    }
                } catch {
                    let msg = error.localizedDescription
                    // The keepalive is usually the first thing to notice a
                    // dead command channel. Surface it: mark the session
                    // failed so the UI stops looking connected and the user
                    // knows to reconnect — nothing reconnects automatically
                    // (BLE→SoftAP would have to run again), so silently
                    // stopping just left a frozen-looking app.
                    await MainActor.run {
                        self.append("keepalive: poll failed — \(msg). Command channel is gone; reconnect to recover.")
                        if case .ready = self.phase {
                            self.phase = .failed("command channel lost — reconnect")
                        }
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            await MainActor.run { self?.append("keepalive: cancelled") }
        }
    }
    private func stopKeepalive() {
        keepaliveTask?.cancel(); keepaliveTask = nil
    }

    // MARK: - Liveview

    /// Consumes the video stream from the session's 55742 socket, parses
    /// each `<u32 length><14 B blob><JPEG>` frame, and publishes the JPEG
    /// bytes for the UI to render. Rate + byte counter update every second.
    func startLiveview() {
        stopLiveview()
        liveviewFrames = 0
        liveviewBytes = 0
        liveviewImage = nil
        guard ptp.remoteModeReady else {
            append("liveview: session not in REMOTE_MODE yet")
            return
        }
        do {
            try ptp.openLiveviewSockets(interface: "en0")
        } catch {
            append("liveview: socket open failed — \(error.localizedDescription)")
            return
        }

        // Two-stage pipeline to break the wire-rate ↔ publish-rate coupling
        // that was causing multi-second lag. The reader was previously in the
        // same Task as the `await MainActor.run { publish }` hop, so socket
        // draining ran at ~15 Hz (the publish cadence). At 30 fps ×~26 KB the
        // macOS default TCP RCVBUF (~128 KB) fills within ~5 frames, TCP's
        // receive window closes, and the camera firmware starts queueing
        // frames of its own — a queue that then only drains at 15 fps and
        // never catches up. Result: 25–35 queued frames = the ~1 s of lag.
        //
        // Fix: dedicated reader task that ONLY calls readLiveviewFrame() and
        // stashes the newest JPEG in a lock-guarded slot (dropping any older
        // unread frame). A separate publisher task sleeps 66 ms, takes
        // whatever is in the slot, decodes, and publishes. The socket stays
        // drained at wire speed regardless of what SwiftUI is doing.
        let slot = LiveviewSlot()
        liveviewSlot = slot

        // Reader — dedicated pthread, blocks on recv per packet, uses Fuji's
        // real length-prefixed framing (see readLiveviewPacket). No awaits in
        // the hot loop, so nothing can hold recv() back from draining at
        // wire speed. If the SwiftUI publisher falls behind, back-pressure
        // stops at the mailbox (drop-oldest), never at the socket.
        let ptp = self.ptp
        let logger: @Sendable (String) -> Void = { [weak self] msg in
            guard let self else { return }
            Task { @MainActor [weak self] in self?.append(msg) }
        }
        logger("liveview: reader started (length-prefix framing)")
        Thread.detachNewThread {
            Thread.current.name = "fuji.liveview.reader"
            Thread.current.qualityOfService = .userInitiated
            var consecTimeouts = 0
            while !slot.closed {
                do {
                    let jpeg = try ptp.readLiveviewPacket()
                    consecTimeouts = 0
                    if !jpeg.isEmpty { slot.put(jpeg) }
                } catch {
                    let msg = error.localizedDescription
                    // Shutter and mode transitions temporarily pause the
                    // camera's video pipe. Timing out on recv doesn't mean
                    // the stream is dead — the camera resumes on its own.
                    // Only give up on a hard socket close (message is
                    // usually "No open camera session" / "notConnected").
                    if msg.lowercased().contains("timed out") {
                        consecTimeouts += 1
                        // The reader is also what keeps the video socket
                        // drained, so giving up is not free — an unread
                        // socket is what wedges the command channel. And
                        // after a capture the camera can be quiet for tens
                        // of seconds while it writes the file, then resume
                        // (measured: restarted 2 minutes later, first frame
                        // arrived immediately). So it waits far longer
                        // before abandoning the socket.
                        if consecTimeouts <= 12 {
                            logger("liveview: reader timeout \(consecTimeouts)/12 — still holding the socket (\(msg))")
                            continue
                        }
                        logger("liveview: reader gave up after 12 consecutive timeouts (~60 s of silence)")
                        break
                    }
                    logger("liveview: reader error — \(msg)")
                    break
                }
            }
            logger("liveview: reader stopped")
        }
        // Retain a token task purely so stopLiveview's cancel path still works
        // symmetrically — the Thread itself will exit when slot.close() flips
        // `closed` and the next recv either returns 0 or errors.
        liveviewReaderTask = Task.detached { [weak self] in
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 500_000_000) }
            _ = self
        }

        // Publisher — blocks on the slot's semaphore, decodes and hops to
        // MainActor as soon as a frame arrives. NO sleep — an earlier draft
        // slept 66 ms between takes, which added 66 ms of hard staleness
        // even though the reader was already sitting with a frame ready.
        // If the main actor ever falls behind, back-pressure lands in the
        // slot itself: the reader's next put() overwrites the pending frame
        // (drop-oldest), so a slow SwiftUI never turns into camera-side lag.
        liveviewPublisherTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            var accumBytes = 0
            var accumFrames = 0
            var loggedSize = false
            var lastLog = Foundation.Date()
            while !Task.isCancelled {
                // take() blocks on DispatchSemaphore until a frame lands or
                // close() is called. No polling, no fixed cadence.
                guard let jpeg = slot.take() else { break }
                accumBytes += jpeg.count
                accumFrames += 1
                let fcOn = await MainActor.run { self.falseColor }
                let img: NSImage? = fcOn
                    ? LiveviewImage.decode(jpeg, falseColor: true)
                    : NSImage(data: jpeg)
                if !loggedSize, let img {
                    let sz = img.size
                    loggedSize = true
                    let bytes = jpeg.count
                    await MainActor.run {
                        self.append("liveview: first frame \(Int(sz.width))×\(Int(sz.height)), \(bytes) B")
                    }
                }
                await MainActor.run { self.liveviewImage = img }
                let now = Foundation.Date()
                if now.timeIntervalSince(lastLog) > 1 {
                    let b = accumBytes, f = accumFrames
                    accumBytes = 0; accumFrames = 0
                    lastLog = now
                    await MainActor.run {
                        self.liveviewBytes += b
                        self.liveviewFrames += f
                        // Per-second stream stats into the file trace — the
                        // record of what the video socket actually delivered.
                        self.append("video: \(f) frames published, \(b / 1024) KB in last 1s", fileOnly: true)
                    }
                }
            }
        }
    }

    // AF box currently displayed on liveview: h/v in Fuji grid coords
    // (-3..3), size 1..5. Updated when the user taps a spot on the
    // preview; the overlay draws the box at that position.
    /// Last AF frame the app asked for, 1-based on the camera's point grid.
    @Published var afPoint: (col: Int, row: Int, cols: Int, rows: Int)? = nil
    /// Which byte of 0xD17C carries the column — settled by the calibration
    /// probe on the camera (AP-02) and remembered.
    var afPointOrder: FujiHelpers.AFPointOrder {
        get { FujiHelpers.AFPointOrder(rawValue: UserDefaults.standard.string(forKey: "af.d17cOrder") ?? "") ?? .colHigh }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "af.d17cOrder"); append("focus: 0xD17C byte order = \(newValue.rawValue)") }
    }
    /// Grid the camera is using: 0xD025 when it has been seen, else the
    /// grid byte of the last 0xD17C value, else 13×9.
    var afGridDims: (cols: Int, rows: Int) {
        if let g = settings[0xD025] { return FujiHelpers.afGridDims(g) }
        if let v = settings[0xD17C] {
            return FujiHelpers.afGridDims(Int64(FujiHelpers.unpackAFPoint(UInt32(truncatingIfNeeded: v), order: afPointOrder).gridType))
        }
        return FujiHelpers.afGridDims(3)
    }
    // Movie recording state — true while camera is recording.
    @Published var recordingMovie: Bool = false
    /// Monotonic shutter completion counter — not user-facing, used only by
    /// burst/interval loops to detect "shot done". Naming this "pending"
    /// was misleading: after shutter the JPEG is already on the SD card,
    /// nothing is actually queued anywhere.
    @Published var shutterTicks: Int = 0
    // Legacy alias kept for the auto-download toggle wiring; will be
    // removed once every callsite migrates.
    var pendingShots: Int { shutterTicks }
    /// AF status readout from 0xD209 (AFStatus): 0=idle, 1=focusing,
    /// 2=locked, 3=failed. Populated by keepalive poll every second.
    @Published var afStatus: Int = -1
    /// AF box size in Fuji grid units (1..5) written into the third field
    /// of the 0xD395 payload on the next tap-focus.
    @Published var afBoxSize: Int32 = 3
    /// When true, claim PC priority (0xD38C=1 + 0xD207=2) on liveview
    /// entry. Default OFF — see the note at the call site.
    @Published var claimOwnership = false
    /// Serialises BLE work. The GATT layer refuses a second write to the
    /// same characteristic while one is in flight ("already in flight"),
    /// which is what rapid tap-to-focus produced; chaining the tasks makes
    /// overlapping presses queue instead of fail.
    private var bleChain: Task<Void, Never>?
    /// Debounce token for tap-driven AF — only the newest tap drives AF.
    private var afTapSeq = 0
    /// True while a BLE half-press is being held.
    @Published var afHolding = false
    /// AE / AF lock UI state — set only after the cameraaction fired OK.
    @Published var aeLocked = false
    @Published var afLocked = false
    /// When true, auto-sync the SD card to Downloads after each shutter.
    /// Off by default because the sync cycles gallery mode (~2 s).
    @Published var autoDownload: Bool = false
    /// Overlay showing the 7×7 tap zones on top of the preview. Off by
    /// default because it clutters the frame; useful to see where to tap.
    @Published var overlayAFGrid: Bool = false
    /// Waveform monitor overlay — luminance histogram per column, drawn
    /// bottom of frame.
    @Published var overlayWaveform: Bool = false
    /// Serial of the last camera we connected to — used to skip the BLE
    /// scan on reconnect. Persisted in UserDefaults.
    @Published var lastCameraSerial: String? = UserDefaults.standard.string(forKey: "fuji.lastCameraSerial")
    /// The preview JPEG returned by the last successful shutter — shown in a
    /// floating panel over liveview until the user dismisses it.
    @Published var lastShotPreview: Data? = nil
    /// Self-timer countdown — seconds remaining. Zero = idle.
    @Published var selfTimerSeconds: Int = 0
    /// Interval timer state.
    @Published var intervalActive: Bool = false
    @Published var intervalShotsFired: Int = 0
    private var intervalTask: Task<Void, Never>? = nil
    /// 2.5× centre-crop pan offset — normalized -1..+1 in each axis. Only
    /// used when zoom100 is on; drag on the preview shifts this.
    @Published var zoomPanX: Double = 0
    @Published var zoomPanY: Double = 0
    /// A/B compare — frozen frame to blend against the live one. When set,
    /// the liveview shows a split (left = frozen, right = live) so the
    /// user can eyeball changes between two moments.
    @Published var frozenFrame: NSImage? = nil
    /// Zebra style — combined highlight + shadow warnings.
    @Published var overlayShadowZebra: Bool = false
    /// User-saved snapshot of every tile value at the moment they hit "Save
    /// snapshot". Restorable with "Apply snapshot".
    @Published var savedSnapshot: [UInt16: Int64]? = nil
    /// Isolate a single RGB channel in the preview: 0 = off, 1=R, 2=G, 3=B.
    /// Purely client-side — lets the user check per-channel noise or check
    /// what's driving hue in a scene.
    @Published var isolateChannel: Int = 0
    /// Vectorscope overlay — U-V (chroma) scatter at frame bottom.
    @Published var overlayVectorscope: Bool = false
    /// Onion-skin — blend `frozenFrame` at N% opacity over the live preview
    /// so the user can align a new composition with a previous frame.
    @Published var overlayOnionSkin: Bool = false
    /// Command palette open state (⌘K).
    @Published var commandPaletteOpen: Bool = false
    /// Named recipe slots — up to 10. Persisted in UserDefaults so they
    /// survive relaunch.
    @Published var namedRecipes: [String: [UInt16: Int64]] = Session.loadNamedRecipes()
    /// Zebra clip threshold — pixel counts as "over" when luminance/255 >
    /// this. Slider in the toolbar exposes it.
    @Published var zebraThreshold: Double = 0.92
    /// Auto-zoom to the tap point when tap-to-focus fires.
    @Published var zoomFollowsAF: Bool = false
    /// Filename template used by syncNewShots. Tokens: {handle}, {date},
    /// {iso}, {shutter}, {f}, {film}. Default keeps handle so unique
    /// filenames are guaranteed.
    @Published var syncFilenameTemplate: String = "GFX100RF_{date}_{handle}"

    private static func loadNamedRecipes() -> [String: [UInt16: Int64]] {
        guard let data = UserDefaults.standard.data(forKey: "fuji.namedRecipes"),
              let dict = try? JSONDecoder().decode([String: [String: Int64]].self, from: data) else {
            return [:]
        }
        var out: [String: [UInt16: Int64]] = [:]
        for (name, kv) in dict {
            var m: [UInt16: Int64] = [:]
            for (k, v) in kv {
                if let c = UInt16(k, radix: 16) { m[c] = v }
            }
            out[name] = m
        }
        return out
    }
    func persistNamedRecipes() {
        let stringified = namedRecipes.mapValues { m -> [String: Int64] in
            var out: [String: Int64] = [:]
            for (k, v) in m { out[String(format: "%04x", k)] = v }
            return out
        }
        if let data = try? JSONEncoder().encode(stringified) {
            UserDefaults.standard.set(data, forKey: "fuji.namedRecipes")
        }
    }
    /// Undo stack — last N writes, so a bad tap can be reverted.
    struct WriteRecord { let code: UInt16; let previous: Int64?; let dataType: UInt16 }
    private var writeUndoStack: [WriteRecord] = []
    /// How the last property write ended (FujiPTP.WriteOutcome) — the
    /// liveview banner reads this.
    @Published private(set) var lastWriteOutcome: (code: UInt16, outcome: WriteOutcome, at: Date)?
    /// Writes the camera answered with an empty read-back: the value we sent,
    /// shown as a "?" badge on the tile (the tile keeps its last known value)
    /// until an event or 0x902B settles it.
    @Published private(set) var unverifiedWrites: [UInt16: Int64] = [:]
    /// Writes still inside the 1.5 s window in which the body may restore
    /// its own value; the event handler classifies incoming values against it.
    private var pendingWrites: [UInt16: PendingWrite] = [:]
    private func recordWriteOutcome(_ code: UInt16, _ outcome: WriteOutcome) {
        lastWriteOutcome = (code, outcome, Date())
    }
    /// Everything learned from one camera session — the 0x902B model, value
    /// and type caches, undo, pending and unverified writes, event
    /// bookkeeping. Cleared on close/cancel and before a connect, so a
    /// reconnect never inherits the previous session's tiles.
    func resetCameraCaches() {
        settings.removeAll()
        allowedValues.removeAll()
        dataTypes.removeAll()
        advertised.removeAll()
        seenEventCodes.removeAll()
        writeUndoStack.removeAll()
        unverifiedWrites.removeAll()
        pendingWrites.removeAll()
        lastWriteOutcome = nil
    }
    private static let undoDepth = 32

    /// Runs `body` after any queued BLE work finishes.
    private func serialBLE(_ label: String, _ body: @escaping () async throws -> Void) {
        let previous = bleChain
        bleChain = Task { [weak self] in
            _ = await previous?.value
            do { try await body() }
            catch { await MainActor.run { self?.append("\(label): BLE — \(error.localizedDescription)") } }
        }
    }

    /// User tapped the liveview at (x, y) in view coords. Compute the
    /// Fuji 7×7-ish grid cell and write 0xD395. Grid cell coord is
    /// (h, v) ∈ -3..3, mapped from view-normalized (0..1) × 7 - 3.
    func tapFocus(atViewFraction xf: Double, _ yf: Double) {
        guard mode == .liveview, !isBusy else {
            append("focus: tap refused — not in liveview or busy")
            return
        }
        let dims = afGridDims
        let (col, row) = FujiHelpers.tapToAFPoint(xf: xf, yf: yf, dims: dims)
        let order = afPointOrder
        append(String(format: "focus: tap (%.2f, %.2f) → col %d row %d on %d×%d (%@)", xf, yf, col, row, dims.cols, dims.rows, order.rawValue))
        afPoint = (col, row, dims.cols, dims.rows)
        Task {
            // 0xD17C is the AF-frame property this body advertises as
            // writable; 0xD395 (the libgphoto2 USB string) is ACKed and
            // dropped over XApp Wi-Fi, so it is only a fallback now.
            let result = await Task.detached { [weak self] () -> Result<UInt32, Error> in
                guard let self else { return .failure(FujiPTPError.notConnected) }
                do { return .success(try self.ptp.setAFPointD17C(col: col, row: row, order: order)) }
                catch { return .failure(error) }
            }.value
            switch result {
            case .success(let v):
                self.settings[0xD17C] = Int64(v)
                self.append(String(format: "focus: AF frame → col %d row %d OK (0xD17C = 0x%08X)", col, row, v))
                self.recordWriteOutcome(0xD17C, .confirmed(Int64(v)))
            case .failure(let err):
                self.append("focus: 0xD17C did not take — \(err.localizedDescription); sending the 0xD395 string as a fallback")
                let (h, v) = Session.tapToFujiGrid(xf: xf, yf: yf)
                let size = self.afBoxSize
                _ = await Task.detached { [weak self] in try? self?.ptp.setFocusArea(h: h, v: v, size: size) }.value
                self.recordWriteOutcome(0xD17C, .unverified(Int64(FujiHelpers.packAFPoint(current: 0, col: col, row: row, order: order))))
            }
            // Physical half-press over BLE so the camera actually DRIVES
            // AF at the new point — the PTP D208 action path is inert on
            // this body. Debounced: while the user is still moving the
            // box, only the newest tap gets to drive AF, and the BLE work
            // is serialised so two presses can't collide on the
            // characteristic.
            self.afTapSeq += 1
            let seq = self.afTapSeq
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard seq == self.afTapSeq else { return }
            self.serialBLE("focus") { [weak self] in
                guard let self else { return }
                try await self.ble.focus()
                try? await Task.sleep(nanoseconds: 900_000_000)
                try await self.ble.releaseShutter()
                await MainActor.run { self.append("focus: BLE half-press cycle fired at the set point") }
            }
        }
    }

    /// MF drive. Positive = far, negative = near. Called by the MF buttons.
    /// Snap a requested delta to the nearest magnitude the camera's 0xD171
    /// descriptor advertised as allowed. GFX100 II example enum:
    /// `[-40, 22177, 528, 528, 54, 3]` — off-enum writes are silently
    /// dropped. Sign of the input picks direction; magnitude is snapped to
    /// the closest advertised positive value (uses -magnitude for near).
    /// Manual focus. 0xD171 is an absolute INT16 pulse position, so a
    /// "step" is read-add-write; the camera's own descriptor tells us the
    /// travel range and the smallest step it will honour.
    func mfDrive(_ delta: Int16) {
        guard mode == .liveview, !isBusy else { append("mf: not in liveview or busy"); return }
        append("mf: requesting \(delta > 0 ? "+" : "")\(delta) pulses")
        Task {
            let line = await Task.detached { [weak self] () -> String in
                guard let self else { return "session gone" }
                let caps = self.ptp.focusRange()
                if caps.count >= 6, caps.allSatisfy({ $0 == 0 }) {
                    return "the camera reports focus caps as all zeros — it is not offering focus control in this state"
                }
                do {
                    let r = try self.ptp.mfDrive(delta: delta)
                    guard let from = r.from, let to = r.to else { return "position unreadable after the write" }
                    if from == to { return "wrote the new position but the lens did not move (\(from))" }
                    return "moved \(from) → \(to) pulses"
                } catch {
                    return "failed — \(error.localizedDescription)"
                }
            }.value
            self.append("mf: \(line)")
        }
    }

    /// Continuous focus drive — hold the motor for a moment rather than
    /// stepping. 0xD1BA start / 0xD1BB stop, with the stop guaranteed.
    func mfPulse(far: Bool, milliseconds: Int = 300, speed: Int = 4) {
        guard mode == .liveview, !isBusy else { append("mf: not in liveview or busy"); return }
        append("mf: continuous drive \(far ? "FAR" : "NEAR") for \(milliseconds) ms")
        Task {
            let err = await Task.detached { [weak self] () -> String? in
                guard let self else { return "session gone" }
                do { try self.ptp.focusDrivePulse(far: far, speed: speed, milliseconds: milliseconds); return nil }
                catch { return error.localizedDescription }
            }.value
            if let err { self.append("mf: continuous drive failed — \(err)") }
        }
    }

    /// Toggles movie recording (0x9020 start / 0x9021 stop) and PROVES
    /// whether the camera is actually recording.
    ///
    /// The proof is the one the camera itself gives: 0xD22A is the
    /// remaining movie time in seconds, and while a recording is running
    /// it has to tick down in real time. A start that ACKs but leaves
    /// 0xD22A frozen is not recording. So the sampler below reads it once
    /// a second for the whole take and prints the series — that is the
    /// difference between "the opcode returned 0x2001" and "a file is
    /// being written".
    func toggleMovie() {
        guard mode == .liveview, !isBusy else {
            append("movie: refused — not in liveview or busy")
            return
        }
        let want = !recordingMovie
        append("movie: \(want ? "starting recording" : "stopping recording")")
        Task {
            let err = await Task.detached { [weak self] () -> String? in
                guard let self else { return "session gone" }
                do {
                    if want { try self.ptp.startMovie() } else { try self.ptp.stopMovie() }
                    return nil
                } catch { return error.localizedDescription }
            }.value
            if let err {
                self.append("movie: toggle FAILED — \(err)")
                return
            }
            self.recordingMovie = want
            if want {
                self.append("movie: 0x9020 accepted — sampling 0xD22A (movie seconds remaining) once a second")
                self.startMovieWatch()
            } else {
                self.stopMovieWatch()
            }
        }
    }

    /// Per-second 0xD22A sampler that runs for the length of a take.
    private func startMovieWatch() {
        movieWatch?.cancel()
        movieSamples = []
        movieSecondsAtStart = settings[0xD22A]
        movieWatch = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.recordingMovie else { return }
                tick += 1
                // Read it off the wire rather than trusting the event
                // cache, so a stalled event stream cannot fake a result.
                let live = await Task.detached { [weak self] () -> Int64? in
                    guard let self else { return nil }
                    guard let d = try? self.ptp.getProp(0xD22A, readTimeout: 2), d.count >= 4 else { return nil }
                    return FujiPTPClient.decodeInt(d, dataType: 6)
                }.value
                let v = live ?? self.settings[0xD22A]
                if let v { self.movieSamples.append(v) }
                self.append("movie: t+\(tick)s — 0xD22A = \(v.map(String.init) ?? "—")\(live == nil ? " (event cache; direct read empty)" : "")",
                            fileOnly: tick % 5 != 0)
            }
        }
    }

    private func stopMovieWatch() {
        movieWatch?.cancel()
        movieWatch = nil
        let series = movieSamples
        let first = movieSecondsAtStart ?? series.first
        let last = series.last
        switch (first, last) {
        case let (f?, l?) where l < f:
            append("movie: ✅ RECORDED — 0xD22A counted down \(f) → \(l) over the take (\(series.count) samples). The camera was writing a file.")
        case let (f?, l?):
            append("movie: ❌ NOT RECORDING — 0xD22A never moved (\(f) → \(l), \(series.count) samples). 0x9020 returned OK but no file is being written.")
        default:
            append("movie: verdict unavailable — 0xD22A could not be read during the take")
        }
        if !series.isEmpty {
            append("movie: 0xD22A series = \(series.map(String.init).joined(separator: ", "))", fileOnly: true)
        }
        movieSamples = []
    }

    /// The per-second sampler for the current take.
    private var movieWatch: Task<Void, Never>?
    private var movieSamples: [Int64] = []
    /// D22A snapshot at movie start, for the stop-time verdict.
    private var movieSecondsAtStart: Int64?

    /// Two-poll D229 capture verdict, shared by every trigger. The
    /// counter can genuinely lag (it only updates from 1 Hz D212 events)
    /// AND can bounce (718→717→718 measured). So: a decrement counts as a
    /// file only when the LATEST sample is still below baseline; a dip
    /// that came back is UNVERIFIED; no move is NO FILE. Basing the
    /// verdict on the first sample missed real files whose decrement only
    /// surfaced on the second poll.
    func captureVerdict(_ tag: String, before: Int64?) async {
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let first = settings[0xD229]
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let second = settings[0xD229]
        switch (before, first, second) {
        case let (b?, _, s2?) where s2 < b:
            append("\(tag): ✅ FILE WRITTEN — shots remaining \(b) → \(s2)")
        case let (b?, f?, s2?) where f < b && s2 >= b:
            append("\(tag): ⚠︎ UNVERIFIED — shots remaining dipped \(b) → \(f) then returned to \(s2). A dip that comes back is not a file.")
        case let (b?, _, s2?):
            append("\(tag): ❌ NO FILE — shots remaining unchanged at \(s2)")
        default:
            append("\(tag): file verdict unavailable — D229 not seen in events")
        }
    }

    /// Fires the shutter over PTP — restored to the sequence that is
    /// documented WORKING in our own session log: D208 arm, then the
    /// two-transaction 0x100E + 0x9022 capture, with the liveview
    /// open-capture context left ACTIVE. Each press in that era
    /// decremented 0xD229 by exactly one. The pre-terminate and S1 steps
    /// added afterwards are gone; see FujiXAppSession.shutter().
    func shutter() {
        guard mode == .liveview, !isBusy else {
            append("shutter: refused — not in liveview or busy")
            return
        }
        isBusy = true
        Task {
            defer { self.isBusy = false }
            // No pre-fire read gate. The wedge is not predictable by any
            // read (0xD209 read 0x0000 right up until the write hang at the
            // one real-capture wedge; 0x3000 only appeared afterwards), so
            // a degraded marker is worth a WARNING on the verdict, never a
            // refusal to fire.
            let degraded = await Task.detached { [weak self] () -> String? in
                self?.ptp.sessionDegradedMarker()
            }.value
            if let d = degraded {
                self.append("shutter: ⚠︎ firing into a degraded session (\(d)) — the verdict below may be unreliable")
            }
            self.append("shutter: firing (PTP capture, open-capture kept live)…")
            let d229Before = self.settings[0xD229]
            let result = await Task.detached { [weak self] () -> Result<(Int, Int), Error> in
                guard let self else { return .failure(FujiPTPError.timeout("session gone")) }
                do { return .success(try self.ptp.shutter(recipe: .bare)) }
                catch { return .failure(error) }
            }.value
            switch result {
            case .success(let (_, preview)):
                self.shutterTicks += 1
                // Preview size is a one-way signal. In every logged case a
                // NON-ZERO 0x9022 payload came with no file written (3/3),
                // while 0 B appears on both successes and failures — so a
                // JPEG coming back here is worth flagging, but silence
                // proves nothing either way.
                if preview > 0 {
                    self.append("shutter: ⚠︎ 0x9022 returned \(preview) B — in every logged case a non-empty preview came with NO file being written")
                }
                self.append("shutter: transactions OK, preview \(preview) B — verifying (D229)…")
            case .failure(let err):
                self.append("shutter: FAILED — \(err.localizedDescription)")
                return
            }
            // The counter can dip and come back: at 12:32:06 it went
            // 718 → 717 and 2.2 s later returned to 718. So a decrement
            // only counts if it is still there on a second look.
            await self.captureVerdict("shutter", before: d229Before)
            // 0x100E consumes the open-capture context, so the 55742
            // stream goes quiet after every frame — measured again on the
            // first working shot (reader timeout 1/3 … 3/3 right after).
            // Re-arm with the ritual that recovers in one attempt:
            // DF00=6 → drains → DF01=22 → DF2A echo → fresh 0x101C on the
            // KEPT sockets. This runs AFTER the capture, which is the part
            // that matters — it was terminating BEFORE the capture that
            // broke shooting.
            if self.mode == .liveview {
                // Do NOT tear the reader down. The camera keeps streaming
                // (or resumes on its own) and the reader is what keeps the
                // video socket drained; killing it and hammering the busy
                // camera with ritual writes is what killed the session.
                self.append("shutter: waiting for the camera to finish writing the frame…")
                let framesBefore = self.liveviewFrames
                let ready = await Task.detached { [weak self] () -> Bool in
                    self?.ptp.waitForCameraReady() ?? false
                }.value
                // Give the stream a moment to come back by itself.
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                let resumed = self.liveviewFrames > framesBefore
                if resumed {
                    self.append("shutter: stream resumed on its own (\(self.liveviewFrames - framesBefore) frames) — no re-arm needed")
                } else if ready {
                    self.append("shutter: stream still quiet — re-arming once")
                    _ = await Task.detached { [weak self] in
                        self?.ptp.rearmLiveviewAfterCapture()
                    }.value
                    if self.liveviewReaderTask == nil { self.startLiveview() }
                } else {
                    self.append("shutter: camera still busy — leaving the session alone rather than retrying into it")
                }
            }
            if self.autoDownload { self.syncNewShots() }
        }
    }

    /// The BLE physical release — kept as an alternative trigger. Same
    /// bytes as gkoh/furble. Measured: the GATT write succeeds ("shutter
    /// fired") but no frame was taken while the XApp session was open and
    /// PC priority was claimed.
    func shutterBLE() {
        guard mode == .liveview, !isBusy else { append("shutter(BLE): not in liveview or busy"); return }
        isBusy = true
        Task {
            defer { self.isBusy = false }
            let before = self.settings[0xD229]
            self.append("shutter: BLE physical release…")
            do { try await self.ble.fireShutter(); self.shutterTicks += 1 }
            catch { self.append("shutter: BLE release FAILED — \(error.localizedDescription)"); return }
            await self.captureVerdict("shutter(BLE)", before: before)
        }
    }

    /// The PTP capture cycle (D208 arm + 0x100E + 0x9022) — measured NOT
    /// to actuate on this body over XApp; kept as a probe for the trigger
    /// hunt. Command palette only.
    func shutterPTPProbe(recipe: FujiXAppSession.ShutterRecipe = .d208Shoot) {
        guard mode == .liveview, !isBusy else {
            append("shutter: refused — not in liveview or busy")
            return
        }
        isBusy = true
        Task {
            defer { self.isBusy = false }
            self.append("shutter: PTP probe firing (recipe \(recipe))…")
            let d229Before = self.settings[0xD229]
            let result = await Task.detached { [weak self] () -> Result<(Int, Int), Error> in
                guard let self else { return .failure(FujiPTPError.timeout("session gone")) }
                do { return .success(try self.ptp.shutter(recipe: recipe)) }
                catch { return .failure(error) }
            }.value
            switch result {
            case .success(let (_, preview)):
                self.append("shutter: transactions OK, preview \(preview) B — verifying a file was written (D229)…")
                self.shutterTicks += 1
                if self.autoDownload {
                    self.syncNewShots()
                } else if self.mode == .liveview {
                    // gphoto pattern (library.c:5337 + preview lazy re-arm at
                    // :3949): InitiateCapture consumes the open-capture
                    // context, after which the 55742 stream goes quiet —
                    // observed live as "reader timeout ×3 → gave up" right
                    // after every shot. Recovery: fresh InitiateOpenCapture
                    // + fresh aux sockets + reader restart.
                    self.append("shutter: re-arming liveview stream")
                    self.stopLiveview()
                    _ = await Task.detached { [weak self] in
                        self?.ptp.rearmLiveviewAfterCapture()
                    }.value
                    self.startLiveview()
                }
                // File-written verdict — wait for the event stream to push
                // the post-shot D229, then compare.
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                let d229After = self.settings[0xD229]
                switch (d229Before, d229After) {
                case let (b?, a?) where a < b:
                    self.append("shutter: ✅ FILE WRITTEN — shots remaining \(b) → \(a)")
                case let (b?, a?):
                    self.append("shutter: ❌ NO FILE — shots remaining stayed \(b)→\(a). PTP cycle confirmed inert (happens in MF too, so not focus priority).")
                default:
                    self.append("shutter: file verdict unavailable — D229 not seen in events")
                }
            case .failure(let err):
                self.append("shutter: FAILED — \(err.localizedDescription)")
            }
        }
    }

    /// Self-timer countdown then shutter. Displays remaining seconds via
    /// `selfTimerSeconds` so the HUD can render a big countdown.
    func selfTimer(seconds: Int) {
        guard mode == .liveview, !isBusy else {
            append("selftimer: refused — not in liveview or busy"); return
        }
        append("selftimer: \(seconds)s countdown")
        Task {
            for s in stride(from: seconds, to: 0, by: -1) {
                self.selfTimerSeconds = s
                self.append("selftimer: \(s)…")
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            self.selfTimerSeconds = 0
            self.append("selftimer: fire")
            self.shutter()
        }
    }

    /// Interval timer — one shot every `intervalSec` seconds, `total` times.
    /// Toggling while active stops the run.
    func startInterval(everySeconds: Double, totalShots: Int) {
        if intervalActive { stopInterval(); return }
        guard mode == .liveview else {
            append("interval: refused — not in liveview"); return
        }
        append("interval: starting — every \(everySeconds)s × \(totalShots) shots")
        intervalActive = true
        intervalShotsFired = 0
        intervalTask = Task {
            defer {
                Task { @MainActor in
                    self.intervalActive = false
                    self.append("interval: stopped (\(self.intervalShotsFired)/\(totalShots) shots)")
                }
            }
            for i in 1...totalShots {
                if Task.isCancelled { break }
                // Wait for any previous shot to release the session before
                // firing — shutter() holds isBusy for ~5.5 s (capture +
                // two-poll verify) and refuses if busy, so firing on the
                // shutterTicks bump alone counted refused shots as taken.
                var waited = 0
                while self.isBusy, waited < 120 { try? await Task.sleep(nanoseconds: 100_000_000); waited += 1 }
                if self.isBusy {
                    self.append("interval: \(i)/\(totalShots) — skipped, previous shot still finishing")
                    continue
                }
                self.append("interval: \(i)/\(totalShots) — firing")
                let key = self.pendingShots
                self.shutter()
                // Count it only if the shot was actually accepted (isBusy
                // rose) and produced a tick.
                var accepted = false
                for _ in 0..<70 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    if self.pendingShots > key { accepted = true; break }
                }
                if accepted { self.intervalShotsFired += 1 }
                if i < totalShots {
                    let waitNs = UInt64(max(0, everySeconds) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: waitNs)
                }
            }
        }
    }
    func stopInterval() {
        append("interval: stopping")
        intervalTask?.cancel(); intervalTask = nil
    }

    /// HDR / exposure bracket. Fires 3 shots at (currentEV - step, currentEV,
    /// currentEV + step) using 0x5010 ExposureBiasCompensation (INT16
    /// APEX/1000). Restores the original EV at the end.
    func hdrBracket(stops: Double = 1.0) {
        guard mode == .liveview, !isBusy else {
            append("hdr: refused — not in liveview or busy"); return
        }
        // Rebuilt on the 0x902E step opcode. The old version wrote
        // absolute 0x5010 values, which this body ACKs and then reverts
        // ~1 s later even with the EV dial at C — so the bracket was
        // shipping as three identical frames. Steps are counted and
        // unwound rather than restored by value, and the EV echo is read
        // between frames so the log shows whether the bracket was real.
        // Set synchronously, before the actor suspends into the Task —
        // otherwise the flag stays false across the gap and a second
        // action queued in that window passes its own !isBusy guard.
        isBusy = true
        let thirds = max(1, Int((stops * 3).rounded()))
        append("hdr: bracket ±\(stops) EV via 0x902E (\(thirds) third-stop steps per side)")
        Task {
            defer { self.isBusy = false }
            @MainActor func step(_ up: Bool, _ n: Int) async -> String {
                await Task.detached { [weak self] () -> String in
                    guard let self else { return "session gone" }
                    for _ in 0..<n {
                        _ = try? self.ptp.transact(0x902E, params: up ? [1] : [0], readTimeout: 3)
                        usleep(250_000)
                    }
                    guard let d = try? self.ptp.getProp(0x5010, readTimeout: 1), d.count >= 2 else { return "EV n/a" }
                    let v = FujiPTPClient.decodeInt(d, dataType: 3)
                    return FujiPropertyValues.label(code: 0x5010, value: v) ?? "\(v)"
                }.value
            }
            @MainActor func frame(_ label: String) async {
                let before = self.settings[0xD229]
                do { try await self.ble.fireShutter() } catch {
                    self.append("hdr: \(label) release FAILED — \(error.localizedDescription)"); return
                }
                await self.captureVerdict("hdr \(label)", before: before)
            }
            let down = await step(false, thirds)
            self.append("hdr: stepped down → EV \(down)")
            await frame("1/3 (under)")
            let mid = await step(true, thirds)
            self.append("hdr: back to base → EV \(mid)")
            await frame("2/3 (base)")
            let up = await step(true, thirds)
            self.append("hdr: stepped up → EV \(up)")
            await frame("3/3 (over)")
            let back = await step(false, thirds)
            self.append("hdr: unwound to EV \(back) — if these EV readings never changed, 0x902E is inert like the property write")
        }
    }

    /// Named Fuji recipes — hardcoded property snapshots the user can apply
    /// in one tap. Each is (code, value, dataType). Values checked against
    /// FujiPropertyValues tables. Grain/NR/Shadow entries are skipped in the
    /// apply loop because they're wireless-unwritable.
    static let recipes: [String: [(UInt16, Int64, UInt16)]] = [
        "Classic Chrome (punchy)": [
            (0xD001, 11, 4),   // FilmSim = Classic Chrome
            (0x5005, 2, 4),    // WB = Auto
            (0xD032, 20, 4),   // Clarity +2 (menu shows +2)
            (0xD320, -20, 3),  // Highlight tone -2
            (0xD321, -10, 3),  // Shadow tone -1
        ],
        "REALA ACE (natural)": [
            (0xD001, 20, 4),   // FilmSim = REALA ACE
            (0x5005, 2, 4),
            (0xD008, 0, 3),    // Colour 0
            (0xD320, 0, 3),
            (0xD321, 0, 3),
        ],
        "ACROS Red (b&w portrait)": [
            (0xD001, 14, 4),   // ACROS + R filter
            (0x5005, 2, 4),
            (0xD320, -10, 3),
            (0xD321, -10, 3),
        ],
        "Eterna (video)": [
            (0xD001, 16, 4),   // ETERNA
            (0x5005, 2, 4),
            (0xD032, 0, 4),
            (0xD320, -20, 3),
            (0xD321, -10, 3),
        ],
    ]

    func applyRecipe(_ name: String) {
        guard let recipe = Session.recipes[name] else {
            append("recipe: no such recipe '\(name)'"); return
        }
        append("recipe: applying '\(name)' (\(recipe.count) props)")
        Task {
            for (code, value, dt) in recipe {
                // Measured across every session: SetProp(0x500D) was refused
        // 21/21 with 0x201C and SetProp(0x5015) 19/19, in 5-28 ms, with no
        // abnormal state before them. Shutter has a working path (0xD240
        // and the 0x902C stepper); sharpness has none. Sending these only
        // produces user-visible failures.
                if code == 0x500D || code == 0x5015 {
                    // Measured across every session: SetProp(0x500D) refused
                    // 21/21 and SetProp(0x5015) 19/19 with 0x201C. Skip the
                    // entry instead of aborting the whole recipe.
                    self.append(String(format: "recipe: skip 0x%04X — this body refuses direct writes (%@)", code,
                                       code == 0x500D ? "use the SHUT stepper" : "sharpness has no wireless path"))
                    continue
                }
        if Self.wirelessUnwritable.contains(code) {
                    self.append(String(format: "recipe: skip 0x%04X (wireless-unwritable)", code))
                    continue
                }
                self.writeSetting(code, value: value, dataType: dt)
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            self.append("recipe: '\(name)' complete")
        }
    }

    /// Fires N shots back-to-back. Waits for each to complete before firing
    /// the next (the shutter() call itself gates on the InitiateCapture +
    /// GetCapturePreview round-trip, so we won't overlap).
    func burst(count: Int) {
        guard mode == .liveview else {
            append("burst: refused — not in liveview")
            return
        }
        append("burst: firing \(count) shots")
        Task {
            for i in 1...count {
                self.append("burst: shot \(i)/\(count)")
                let key = self.pendingShots
                self.shutter()
                // Poll until pendingShots ticks up or 5 s.
                for _ in 0..<50 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    if self.pendingShots > key { break }
                }
            }
            self.append("burst: complete (\(count) shots)")
        }
    }

    /// Downloads every SD-card object that's newer than what we last saw
    /// during the previous gallery refresh, saving each JPEG to ~/Downloads.
    /// Costs one gallery-mode cycle (~2 s of no liveview) — the mode switch
    /// is required because 0x9054/9055 only work in ClientState=20.
    func syncNewShots() {
        guard case .ready = phase, !isBusy else {
            append("sync: refused — not ready or busy")
            return
        }
        let wasLive = (mode == .liveview)
        let previousHandles = Set(handles)
        append("sync: switching to gallery to fetch handles")
        syncTask?.cancel()
        syncTask = Task {
            defer { self.syncTask = nil }
            // 1. Switch to gallery. switchMode manages isBusy internally.
            self.switchMode(.gallery)
            for _ in 0..<60 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if self.mode == .gallery, !self.isBusy { break }
            }
            // 2. Diff the handle list.
            let fresh = self.handles.filter { !previousHandles.contains($0) }
            self.append("sync: \(fresh.count) new object(s) to download (\(self.handles.count) total, \(previousHandles.count) previously seen)")
            // 3. Download each fresh handle.
            let downloadsDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
            var ok = 0
            for h in fresh {
                if Task.isCancelled { self.append("sync: cancelled"); break }
                let outURL = downloadsDir.appendingPathComponent(String(format: "GFX100RF_%08X.jpg", h))
                self.append(String(format: "sync: downloading 0x%08X → %@", h, outURL.lastPathComponent))
                let pull = Task.detached { [weak self] () -> String? in
                    guard let self else { return "session gone" }
                    do {
                        let data = try self.ptp.downloadObject(h, shouldContinue: { !Task.isCancelled })
                        try data.write(to: outURL)
                        return nil
                    } catch {
                        return error.localizedDescription
                    }
                }
                self.syncDownloadTask = pull
                let result = await pull.value
                self.syncDownloadTask = nil
                if let err = result {
                    self.append(String(format: "sync: 0x%08X FAILED — %@", h, err))
                } else {
                    ok += 1
                    self.append(String(format: "sync: 0x%08X saved (%@)", h, outURL.path))
                }
            }
            self.append("sync: complete — \(ok)/\(fresh.count) saved")
            // 4. Return to liveview if that's where we came from.
            if wasLive {
                self.append("sync: returning to liveview")
                self.switchMode(.liveview)
            }
        }
    }

    /// Dumps the raw bytes of GetDeviceInfo (0x902B, Fuji vendor) to the
    /// session log. Useful for reverse-engineering unknown properties —
    /// the payload lists every DevicePropSupported code the camera advertises.
    func dumpDeviceInfo() {
        guard case .ready = phase, !isBusy else { return }
        append("device: fetching 0x902B GetDeviceInfo…")
        Task {
            let bytes = await Task.detached { [weak self] () -> Data? in
                guard let self else { return nil }
                do {
                    let r = try self.ptp.transact(0x902B, params: [], readTimeout: 5)
                    return r.data
                } catch {
                    self.ptp.onLog?("device: 0x902B failed — \(error.localizedDescription)")
                    return nil
                }
            }.value
            guard let bytes else {
                self.append("device: 0x902B returned no data"); return
            }
            let hex = bytes.map { String(format: "%02x", $0) }.joined()
            self.append("device: 0x902B (\(bytes.count) B) = \(hex)")
            // Also log every 0x1015 GetProp for every unique code we've seen
            // via events, so we get raw payloads for future decoding.
            for code in self.seenEventCodes.sorted() {
                let d = await Task.detached { [weak self] () -> Data? in
                    guard let self else { return nil }
                    return try? self.ptp.getProp(code, readTimeout: 1)
                }.value
                if let d {
                    let h = d.prefix(32).map { String(format: "%02x", $0) }.joined()
                    self.append(String(format: "device: getProp 0x%04X → %d B [%@%@]", code, d.count, h, d.count > 32 ? "…" : ""))
                }
            }
            self.append("device: dump complete")
        }
    }

    func stopLiveview() {
        // Wake any take() call inside the publisher so it exits cleanly.
        liveviewSlot?.close()
        // Do NOT close aux sockets on mode switch. libgphoto2 fujiptpip.c
        // documents that the camera opens 55741/55742 listeners ONLY on
        // the FIRST InitiateOpenCapture — subsequent liveview re-entries
        // do NOT re-arm the listeners, so a closed-then-reopen attempt on
        // 55741 times out. libfuji's opened_liveview_sockets = 1 flag is
        // set once per session and never reset. Sockets get closed only
        // on final ptp.close(). Reader thread exits on its own via the
        // 3-consecutive-timeouts guard when the camera stops streaming.
        liveviewReaderTask?.cancel(); liveviewReaderTask = nil
        liveviewPublisherTask?.cancel(); liveviewPublisherTask = nil
        liveviewSlot = nil
        liveviewTask?.cancel(); liveviewTask = nil
    }

    /// Writes a property to the camera. Runs off the main actor so it
    /// doesn't block UI on socket recv. Updates `settings[code]` optimistically
    /// so the picker shows the new value immediately; the write is then
    /// verified with a get-after-set — if the camera returned OK but did not
    /// actually apply the value, the write is treated as a MISMATCH failure
    /// and the picker snaps back.
    /// Thin wrappers over FujiHelpers so the SwiftUI callers don't need to
    /// import FujiPTP just for these. Real logic + unit tests live in
    /// FujiPTP/FujiPropertyValues.swift FujiHelpers.
    static func tapToFujiGrid(xf: Double, yf: Double) -> (h: Int32, v: Int32) {
        FujiHelpers.tapToFujiGrid(xf: xf, yf: yf)
    }
    static func estimateCCT(r: UInt8, g: UInt8, b: UInt8) -> Int {
        FujiHelpers.estimateCCT(r: r, g: g, b: b)
    }

    /// Filename template rendering for syncNewShots. Substitutes {handle},
    /// {date}, {iso}, {shutter}, {f}, {film} tokens against a settings dict.
    /// Static so the unit test can pin behaviour without touching a Session.
    static func renderSyncFilename(template: String,
                                   handle: UInt32,
                                   date: Date,
                                   settings: [UInt16: Int64]) -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd_HHmmss"
        df.locale = Locale(identifier: "en_US_POSIX")
        func label(_ code: UInt16, fallback: String) -> String {
            guard let v = settings[code] else { return fallback }
            return (FujiPropertyValues.label(code: code, value: v) ?? "\(v)")
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: " ", with: "")
        }
        var out = template
        out = out.replacingOccurrences(of: "{handle}", with: String(format: "%08X", handle))
        out = out.replacingOccurrences(of: "{date}", with: df.string(from: date))
        out = out.replacingOccurrences(of: "{iso}", with: label(0xD02A, fallback: "iso?"))
        out = out.replacingOccurrences(of: "{shutter}", with: label(0x500D, fallback: "shut?"))
        out = out.replacingOccurrences(of: "{f}", with: label(0x5007, fallback: "f?"))
        out = out.replacingOccurrences(of: "{film}", with: label(0xD001, fallback: "film?"))
        return out
    }

    /// Known to be wireless-unwritable on GFX100RF — these props are
    /// fields of the D185 RawConvProfile blob that only the USB RAWCONV
    /// mode accepts. Backed by FujiHelpers.wirelessUnwritable for unit-testability.
    private static var wirelessUnwritable: Set<UInt16> { FujiHelpers.wirelessUnwritable }

    /// GFX100RF: exposure props are gated by PHYSICAL dial positions. The
    /// official rule (Adobe LrC Fuji-tether doc, verbatim; XApp behaves the
    /// same): shutter dial must be at T, aperture ring at A, ISO ring at C,
    /// EV dial at C — otherwise the dial wins and remote writes are
    /// silently ignored. Logged as a hint whenever a write to one of these
    /// codes doesn't verify.
    private func appendDialHintIfRelevant(_ code: UInt16) {
        let hints: [UInt16: String] = [
            0xD02A: "ISO: physical ISO ring must be at C (command) for remote ISO to take effect",
            0x500F: "ISO: physical ISO ring must be at C (command) for remote ISO to take effect",
            0x500D: "Shutter: 0x201C observed even with dial at T — the ladder values we send are likely not in the camera's accepted list, or 0x500D isn't the write path on this body. Run TEST for the shutter probe.",
            0x5010: "EV: physical exposure-comp dial must be at C (command) for remote EV to take effect",
            0x5007: "Aperture: ring must be at C (command). At A the camera's auto-exposure recomputes F and overwrites the remote value (observed: wrote f/3.5, AE snapped back to f/14)",
        ]
        if let hint = hints[code] {
            append("hint → \(hint)")
        }
    }


    /// Cheap checks that explain a failed camera connection before we spend
    /// 45 s retrying TCP. Returns human-readable lines for the log.
    nonisolated static func networkPreflight(interface: String, host: String) -> [String] {
        var out: [String] = []
        func shell(_ cmd: String) -> String? {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", cmd]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            do { try p.run() } catch { return nil }
            let d = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: d, as: UTF8.self)
        }
        // 1. Which interfaces hold the camera's subnet? Two is the trap.
        guard let ifconfigOut = shell("/sbin/ifconfig") else {
            return ["preflight: check could not run (ifconfig failed to spawn) — skipping network diagnosis"]
        }
        var current = ""
        var onSubnet: [(String, String)] = []
        for line in ifconfigOut.split(separator: "\n", omittingEmptySubsequences: false) {
            if !line.hasPrefix("\t") && line.contains(":") {
                current = String(line.prefix(while: { $0 != ":" }))
            } else if line.contains("inet 192.168.0.") {
                let addr = line.split(separator: " ").first(where: { $0.hasPrefix("192.168.0.") }).map(String.init) ?? "?"
                onSubnet.append((current, addr))
            }
        }
        if onSubnet.count > 1 {
            let list = onSubnet.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
            out.append("preflight: ⚠︎ TWO interfaces hold the camera's subnet — \(list). The camera's AP and the house LAN are both 192.168.0.x, so the routing table can send the camera's address to the router. The socket is pinned with IP_BOUND_IF, but unplugging the ethernet removes the ambiguity entirely.")
        }
        // 2. Can we reach the camera's address at the link layer on the
        //    interface we are pinning to? An incomplete ARP entry means we
        //    are not on that network at all, whatever the DHCP lease says.
        _ = shell("/sbin/ping -c 1 -t 1 -b \(interface) \(host) >/dev/null 2>&1")
        let arp = shell("/usr/sbin/arp -n \(host)") ?? ""
        let lines = arp.split(separator: "\n").map(String.init)
        let onIface = lines.first(where: { $0.contains("on \(interface)") })
        if let onIface {
            if onIface.contains("incomplete") {
                out.append("preflight: ❌ \(host) does not answer ARP on \(interface) — this Mac is NOT on the camera's access point right now, even though \(interface) has an address. Re-join FUJIFILM-… in Wi-Fi settings, or wake the camera's Wi-Fi and reconnect.")
            } else {
                out.append("preflight: \(host) is reachable on \(interface) — \(onIface.trimmingCharacters(in: .whitespaces))")
            }
        } else if !lines.isEmpty {
            out.append("preflight: ⚠︎ \(host) is only known on another interface (\(lines.joined(separator: "; "))) — that is the house router, not the camera.")
        }
        return out
    }

    // MARK: - Camera capability model
    //
    // ONE LAW, and every measurement in this project now agrees with it:
    // the camera publishes what it will let us control RIGHT NOW in the
    // 0x902B GetDevicePropDescAll blob, together with each property's
    // data type, current value and the exact set of legal values.
    //   * A property in that set, written with a value from its own enum,
    //     works.
    //   * A property outside the set is ACKed and dropped.
    //   * A value outside a property's enum is ACKed and dropped.
    // The set is NOT fixed for the session — measured on this body, one
    // connect advertised 0x5007 aperture (enum 350/530/710/1000/1100/1600)
    // and no EV, and the next advertised 0x5010 EV (31 values) and no
    // aperture. So it has to be re-read, not cached once.
    //
    // This is why hardcoded ladders were wrong: an invented f/4…f/22
    // third-stop list is mostly off-enum, so those writes were dropped by
    // design. Our tables are for LABELS only; the camera decides values.
    /// What the camera says it will let us control right now.
    @Published var advertised: [UInt16: FujiHelpers.Fuji902BProp] = [:]

    /// Re-reads 0x902B and rebuilds the capability model.
    func refreshCapabilities() {
        guard case .ready = phase else { return }
        Task {
            let blob = await Task.detached { [weak self] () -> Data? in
                guard let self else { return nil }
                guard let r = try? self.ptp.transact(0x902B, readTimeout: 5) else { return nil }
                return r.data
            }.value
            guard let blob, !blob.isEmpty else { append("capabilities: 0x902B returned nothing"); return }
            self.applyCapabilities(blob)
        }
    }

    /// Parses a 0x902B blob into the capability model and the value caches.
    func applyCapabilities(_ blob: Data) {
        let recs = FujiHelpers.parse902B(blob)
        guard !recs.isEmpty else { append("capabilities: 0x902B (\(blob.count) B) parsed to nothing"); return }
        var map: [UInt16: FujiHelpers.Fuji902BProp] = [:]
        for rec in recs {
            map[rec.code] = rec
            if let cur = rec.current { settings[rec.code] = cur }
            if rec.allowed.count > 1 { allowedValues[rec.code] = rec.allowed }
            if rec.dataType != 0 { dataTypes[rec.code] = rec.dataType }
            let pname = fujiPropertyNames[rec.code] ?? fujiSDKPropertyNames[rec.code] ?? "?"
            append(String(format: "902B: 0x%04X %@ dt=%d %@ cur=%@ %@%@",
                          rec.code, pname, rec.dataType,
                          rec.getSet == 1 ? "rw" : "ro",
                          rec.current.map(String.init) ?? "—",
                          rec.form,
                          rec.allowed.isEmpty ? "" : " allowed=\(rec.allowed)"), fileOnly: true)
        }
        advertised = map
        let names = recs.map { code -> String in
            let n = fujiPropertyNames[code.code] ?? "?"
            return String(format: "%@(0x%04X)", n, code.code)
        }
        append("capabilities: camera advertises \(recs.count) controllable properties — \(names.joined(separator: ", "))")
    }

    /// Which exposure control the camera is currently offering, decided by
    /// 0x500E ExposureProgramMode.
    ///
    /// MEASURED, 6/6 capability blobs with zero counterexamples:
    ///   0x500E = 1 → the blob carries 0x5007 aperture and NOT 0x5010 EV
    ///   0x500E = 4 → the blob carries 0x5010 EV and NOT 0x5007 aperture
    /// The blob never contains both and never neither. So "aperture cannot
    /// be changed" was never about a dial: in program 4 the camera is
    /// metering aperture itself and says so by not offering the property,
    /// and any write we send is accepted and discarded. Changing 0x500E is
    /// what moves aperture back under our control.
    var exposureProgramNote: String? {
        guard let mode = settings[0x500E] else { return nil }
        switch mode {
        case 1: return UserCopy.noteExposureAperture
        case 4: return UserCopy.noteExposureEV
        default: return UserCopy.noteExposureUnknown + " (\(mode))"
        }
    }

    /// Attempts to change exposure-program mode so the camera offers
    /// aperture instead of EV. 0x500E is the PASM/mode dial, never in the
    /// advertised set, so this is very likely ACK-and-dropped — the real
    /// control is the body's mode dial. Kept as a probe; it reports
    /// whether the write actually held.
    func setExposureProgram(_ value: Int64) {
        guard case .ready = phase, !isBusy else { return }
        append("exposure program: writing 0x500E = \(value) (1 = aperture on offer, 4 = EV on offer)")
        Task {
            let line = await Task.detached { [weak self] () -> String in
                guard let self else { return "session gone" }
                do {
                    try self.ptp.setProp(0x500E, payload: FujiPTPClient.encodeInt(value, dataType: 4), readTimeout: 5)
                } catch {
                    return "refused — \(error.localizedDescription)"
                }
                Thread.sleep(forTimeInterval: 1.5)
                let back = (try? self.ptp.getProp(0x500E, readTimeout: 2)).flatMap {
                    $0.count >= 2 ? FujiPTPClient.decodeInt($0, dataType: 4) : nil
                }
                // ACK does not mean applied. 0x500E is exposure-program
                // mode, driven by the body's PASM/command dial, and it is
                // never in the advertised set — so this write is very
                // likely ACK-and-dropped. Judge by the read-back.
                switch back {
                case value: return "0x500E is now \(value) — the write held (rare for an unadvertised prop)"
                case .some(let other): return "ACK but DROPPED — 0x500E still reads \(other). This is the body's exposure-mode dial; it cannot be set over wireless. Turn the mode dial on the camera instead."
                case nil: return "ACK but read-back empty — cannot confirm; if aperture/EV did not swap, the dial owns this."
                }
            }.value
            self.append("exposure program: \(line)")
            self.refreshCapabilities()
        }
    }

    /// Legal values for a property, camera-first.
    func legalValues(for code: UInt16) -> [Int64] {
        var values = advertised[code]?.allowed ?? []
        if values.count <= 1 { values = allowedValues[code] ?? [] }
        guard values.count > 1 else { return [] }
        // 0x5010 declares 31 entries but only the first 19 are exposure
        // values: entries 20-31 are the byte-identical trailer
        // [0,0,0,0,0,-2400,2400,25,0,20485,4,1] in every blob that carries
        // the record, unchanged even when the current value changes. Left
        // in, the EV picker offers +20485 as a legal setting.
        if code == 0x5010, values.count > 19 { values = Array(values.prefix(19)) }
        return values
    }

    func writeSetting(_ code: UInt16, value requested: Int64, dataType: UInt16) {
        let name = fujiPropertyNames[code].map { $0 } ?? String(format: "0x%04X", code)
        guard case .ready = phase, !isBusy else {
            append("setting → \(name): busy — try again when the current action finishes")
            recordWriteOutcome(code, .busy)
            return
        }
        // Preflight is pure (WritePolicy, unit-tested): refuse what can never
        // land, snap scalars onto the camera's enum, flag unadvertised
        // properties. An unadvertised property is still sent — it is not
        // proven dead — but nothing is painted until the camera confirms.
        var value = requested
        let capabilitiesLoaded = !advertised.isEmpty
        switch WritePolicy.preflight(code: code, value: value, legal: legalValues(for: code),
                                     advertised: capabilitiesLoaded ? (advertised[code] != nil) : nil) {
        case .refused(let why):
            append("setting → \(name) = \(value) refused: \(why)")
            recordWriteOutcome(code, .refused(why))
            return
        case .snap(let nearest):
            append("setting → \(name): \(value) is not offered — snapping to nearest \(nearest)")
            value = nearest
        case .dropped:
            append("setting → \(name): the camera does not currently advertise this property — sending anyway; the tile changes only if the camera keeps it")
        case .send:
            break
        }
        // Camera-side write constraint: 0xD320 highlight tone and 0xD321
        // shadow tone are only writable when DR priority (0xD02E) is 0.
        // Said out loud now; the nested write leaves its own undo record.
        if (code == 0xD320 || code == 0xD321),
           let cur = settings[0xD02E], cur != 0 {
            append("setting → \(name) needs DR PRI off — writing DR PRI = Off first (undo restores it)")
            writeSetting(0xD02E, value: 0, dataType: 4)
        }
        append("setting → \(name) = \(value) (sent)")
        let previous = settings[code]
        Task {
            let result: (ok: Bool, readBack: Int64?, err: String?) =
                await Task.detached { [weak self] () -> (Bool, Int64?, String?) in
                    guard let self else { return (false, nil, "session gone") }
                    return self.ptp.batch {
                        do {
                            let payload = FujiPTPClient.encodeInt(value, dataType: dataType)
                            try self.ptp.setProp(code, payload: payload, readTimeout: 3)
                            let back = try self.ptp.getProp(code, readTimeout: 3)
                            let readValue = FujiPTPClient.decodeInt(back, dataType: dataType)
                            return (readValue == value, readValue, back.isEmpty ? "empty" : nil)
                        } catch {
                            return (false, nil, error.localizedDescription)
                        }
                    }
                }.value
            let now = Date().timeIntervalSinceReferenceDate
            if let err = result.err, err != "empty" {
                // 0x2019 DeviceBusy on Fuji = user's on-body menu/quick-menu
                // is open. libfuji jank.c:49-50 documents this. Back off,
                // don't retry — the write will just be dropped again.
                if err.contains("2019") {
                    append("setting → \(name) DeviceBusy — camera menu is open, close it and retry")
                    recordWriteOutcome(code, .busy)
                } else {
                    append("setting → \(name) failed: \(err)")
                    recordWriteOutcome(code, .failed(err))
                }
                return
            }
            if result.err == "empty" {
                // GFX100RF returns an empty data phase for most vendor props
                // (D01B/D01C/D023/D029/D030/D189/…): the write may or may not
                // have landed. The tile keeps its last known value and shows
                // a "?" badge; an event carrying the value clears it.
                append("setting → \(name) UNVERIFIED: wrote \(value), camera returned empty on read-back — tile keeps its last known value")
                appendDialHintIfRelevant(code)
                unverifiedWrites[code] = value
                pendingWrites[code] = PendingWrite(code: code, value: value, at: now)
                recordWriteOutcome(code, .unverified(value))
                return
            }
            guard result.ok, let read = result.readBack else {
                append("setting → \(name) MISMATCH: wrote \(value), read back \(result.readBack.map(String.init) ?? "?") — tile unchanged")
                appendDialHintIfRelevant(code)
                recordWriteOutcome(code, .mismatch(result.readBack))
                return
            }
            // Confirmed by read-back: paint now, and watch the event stream
            // for the body restoring its own value within 1.5 s.
            settings[code] = read
            unverifiedWrites.removeValue(forKey: code)
            writeUndoStack.append(WriteRecord(code: code, previous: previous, dataType: dataType))
            if writeUndoStack.count > Self.undoDepth {
                writeUndoStack.removeFirst(writeUndoStack.count - Self.undoDepth)
            }
            pendingWrites[code] = PendingWrite(code: code, value: read, at: now)
            append("setting → \(name) OK (verified read-back)")
            recordWriteOutcome(code, .confirmed(read))
        }
    }

    /// Re-runs gallery reads (D620/D621) with longer timeouts than the
    /// initial xappSetup, since here we're actively waiting on the user.
    func refreshGallery() {
        guard case .ready = phase, !isBusy else { return }
        isBusy = true
        append("gallery: refreshing…")
        Task {
            defer { isBusy = false }
            let snap: FujiXAppSession.GallerySnapshot? = await Task.detached { [weak self] () -> FujiXAppSession.GallerySnapshot? in
                guard let self else { return nil }
                do { return try self.ptp.refreshGallery() }
                catch {
                    await MainActor.run { self.append("gallery: refresh failed — \(error.localizedDescription)") }
                    return nil
                }
            }.value
            if let s = snap {
                objectCount = s.objectCount
                handles = s.handles
                append("gallery: \(s.objectCount.map(String.init) ?? "?") objects, \(s.handles.count) handles")
                // The sentinel probe returned the newest object's thumbnail.
                // Cache it against handle[0] so the grid shows a real image
                // for the first item without another round-trip.
                if let thumb = s.sentinelThumb, let first = s.handles.first {
                    thumbs[first] = thumb
                    append("gallery: sentinel thumb → \(String(format: "0x%08X", first)) (\(thumb.count) B)")
                }
            }
        }
    }

    /// Downloads thumbnails for every known handle over PTP opcode 0x100A.
    /// Publishes each thumb as it arrives so the UI fills in progressively.
    func fetchGalleryThumbs(max: Int = 60) {
        stopFetchThumbs()
        let targets = Array(handles.prefix(max))
        guard !targets.isEmpty else {
            append("gallery: no objects yet — Refresh first")
            return
        }
        // Handles here are sequential 1..N indices — the verified object
        // namespace. The fetch is the standard 0x1008 → 0x100A pair; the
        // 0x905x extension opcodes only ever accept the newest-object
        // sentinel 0x10000001 and were never a per-image path.
        append("gallery: fetching \(targets.count) thumbs via 0x1008+0x100A (sequential handles)")
        thumbFetchTask = Task.detached { [weak self] in
            guard let self else { return }
            var ok = 0, failed = 0
            for seq in targets {
                if Task.isCancelled { break }
                do {
                    let jpeg = try self.ptp.getThumb(seq)
                    ok += 1
                    await MainActor.run { self.thumbs[seq] = jpeg }
                } catch {
                    failed += 1
                    let msg = error.localizedDescription
                    await MainActor.run { self.append("gallery: thumb #\(seq) failed — \(msg)") }
                    if failed >= 3 && ok == 0 {
                        await MainActor.run {
                            self.append("gallery: first \(failed) thumbs all failed — stopping rather than burning the remaining \(targets.count - failed) on the same error")
                        }
                        break
                    }
                }
            }
            await MainActor.run {
                self.append("gallery: thumb fetch done — \(ok) fetched, \(failed) failed, \(self.thumbs.count) cached")
            }
        }
    }

    func stopFetchThumbs() {
        thumbFetchTask?.cancel(); thumbFetchTask = nil
    }

    /// Opens the preview sheet for `handle`, then downloads the full-size
    /// JPEG in the background. The sheet is opened immediately (with a
    /// spinner until the download lands) so the user gets instant feedback.
    func openPreview(_ handle: UInt32) {
        previewHandle = handle
        previewJPEG = nil
        // Tapping another photo cancels the pull for the previous one.
        previewTask?.cancel()
        previewTask = Task.detached { [weak self] in
            guard let self else { return }
            var jpeg: Data?
            do {
                jpeg = try self.ptp.downloadObject(handle, shouldContinue: { !Task.isCancelled })
            } catch FujiPTPError.cancelled {
                await MainActor.run { self.append(String(format: "preview 0x%08X cancelled", handle)) }
            } catch {
                await MainActor.run {
                    self.append(String(format: "preview 0x%08X failed — %@",
                                       handle, error.localizedDescription as CVarArg))
                }
            }
            let result = jpeg
            await MainActor.run {
                // If user closed the sheet before download finished, drop the result.
                guard self.previewHandle == handle else { return }
                self.previewJPEG = result
            }
        }
    }

    func closePreview() {
        previewHandle = nil
        previewJPEG = nil
        previewTask?.cancel(); previewTask = nil
    }

    /// Downloads every handle in `selected` to `~/Downloads/FujiWireless/`.
    /// Names files by handle in hex; caller can re-run without duplicates
    /// because existing files are skipped.
    func downloadSelected() {
        guard !selected.isEmpty else { return }
        let handles = Array(selected).sorted()
        stopDownload()
        let dir = FileManager.default.urls(for: .downloadsDirectory,
                                           in: .userDomainMask)[0]
            .appendingPathComponent("FujiWireless", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        append("download: \(handles.count) file(s) → \(dir.path)")
        downloadStatus = "downloading 0/\(handles.count)"
        downloadTask = Task.detached { [weak self] in
            guard let self else { return }
            for (i, handle) in handles.enumerated() {
                if Task.isCancelled { break }
                let name = String(format: "fuji_%08X.jpg", handle)
                let url = dir.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: url.path) {
                    await MainActor.run { self.append("download: skip existing \(name)") }
                    continue
                }
                await MainActor.run {
                    self.downloadStatus = "downloading \(i + 1)/\(handles.count): \(name)"
                }
                do {
                    let bytes = try self.ptp.downloadObject(handle, shouldContinue: { !Task.isCancelled })
                    try bytes.write(to: url)
                    await MainActor.run {
                        self.append("download: \(name) (\(bytes.count) B) ok")
                    }
                } catch FujiPTPError.cancelled {
                    await MainActor.run { self.append("download: \(name) cancelled") }
                    break
                } catch {
                    await MainActor.run {
                        self.append("download: \(name) failed — \(error.localizedDescription)")
                    }
                }
            }
            await MainActor.run {
                self.downloadStatus = nil
                self.append("download: batch done")
            }
        }
    }

    func stopDownload() {
        downloadTask?.cancel(); downloadTask = nil
        downloadStatus = nil
    }

    /// Cancels every object pull that may hold the command channel. Each
    /// pull polls its task's cancellation between chunks, so the channel
    /// frees within one chunk (≤ 1 MiB) instead of at end-of-object.
    private func cancelTransfers(_ why: String) {
        var n = 0
        if let t = previewTask { t.cancel(); previewTask = nil; n += 1 }
        if downloadTask != nil { stopDownload(); n += 1 }
        if let t = syncDownloadTask { t.cancel(); syncDownloadTask = nil; n += 1 }
        if let t = syncTask { t.cancel(); syncTask = nil; n += 1 }
        if n > 0 { append("transfer: cancelling \(n) pull(s) — \(why)") }
    }

    /// Writes a single-property test to a stored slot — enough to prove the
    /// session end to end without needing to type in a full recipe. All PTP
    /// I/O is on Task.detached because setProp/getProp block on socket recv.
    func writeTest(slot: Int, filmSimulation: Int) async {
        isBusy = true
        defer { isBusy = false }
        let lines: [String] = await Task.detached { [weak self] () -> [String] in
            guard let self else { return ["write: session gone"] }
            return self.ptp.batch { () -> [String] in
                // fudge jank.c comment (Fuji Wireless Tether protocol):
                //   PtpGetPropValue must be called after PtpSetPropValue
                // Every write needs its own read to commit — including the
                // cursor. Without the cursor get-after-set, D192 write may
                // land against the wrong slot or be silently dropped.
                var out: [String] = []
                do {
                    try self.ptp.setProp(0xD18C, payload: FujiPTPClient.encodeInt(Int64(slot), dataType: 4))
                    let cursorBack = try self.ptp.getProp(0xD18C)
                    let cursorRead = FujiPTPClient.decodeInt(cursorBack, dataType: 4)
                    out.append("cursor set to C\(slot) — read back: \(cursorRead) \(cursorRead == Int64(slot) ? "OK" : "MISMATCH")")

                    try self.ptp.setProp(0xD192, payload: FujiPTPClient.encodeInt(Int64(filmSimulation), dataType: 4))
                    let back = try self.ptp.getProp(0xD192)
                    let read = FujiPTPClient.decodeInt(back, dataType: 4)
                    out.append("film simulation \(filmSimulation) written — read back: \(read) \(read == Int64(filmSimulation) ? "OK" : "MISMATCH")")
                } catch {
                    out.append("write failed: \(error.localizedDescription)")
                }
                return out
            }
        }.value
        for line in lines { append(line) }
    }

    // MARK: - Sequence

    private func runConnect(clientName: String, opcode: [UInt8], mode: CameraMode) async {
        resetCameraCaches()
        do {
            phase = .searchingBluetooth
            let candidates = try await ble.scan(timeout: 6)
            guard let camera = ble.bestCandidate(from: candidates) else {
                phase = .failed("no camera in Bluetooth range"); return
            }
            append("selected \(camera.describeLine)")
            // Remember this camera so a future reconnect can go straight to
            // the same body without user disambiguation.
            let serial = camera.describeLine
                .components(separatedBy: "serial=").last?
                .components(separatedBy: " ").first ?? ""
            if !serial.isEmpty {
                self.lastCameraSerial = serial
                UserDefaults.standard.set(serial, forKey: "fuji.lastCameraSerial")
                append("connect: remembered camera serial=\(serial) for next launch")
            }

            phase = .connectingBluetooth
            try await ble.connect(camera)
            try await ble.performHandshake(clientName: clientName)

            phase = .wakingWiFi
            let info: FujiBLEClient.CameraWiFi
            do {
                info = try await ble.startCameraWiFi(opcode: opcode)
            } catch {
                // Standby returns "busy" — 0x0080 — until we write to the wake
                // characteristic. Try that once and repeat the WiFi request.
                let text = error.localizedDescription
                if text.contains("0080") || text.contains("Busy") {
                    append("camera in standby — sending wake")
                    try await ble.wake()
                    info = try await ble.startCameraWiFi(opcode: opcode)
                } else {
                    throw error
                }
            }
            ssid = info.ssid
            append("camera SSID \(info.ssid)  passphrase \(info.passphrase == nil ? "(none)" : "•••")")

            phase = .joiningNetwork(info.ssid)
            let ssid = info.ssid, pass = info.passphrase
            try await Task.detached { [weak self] in
                try self?.associate(ssid: ssid, passphrase: pass)
            }.value
            append("issued networksetup join for \(ssid)")

            phase = .openingSession
            let wifiInterface = "en0"
            // Preflight. Fifteen identical "TCP connect timed out" lines
            // look like a protocol regression and are not: every time so
            // far the cause has been that the Mac was not actually on the
            // camera's access point, or that a second interface holds the
            // same 192.168.0.x subnet and steals the route. Both are
            // answerable in a few milliseconds, so say which it is.
            for line in Self.networkPreflight(interface: wifiInterface, host: "192.168.0.1") {
                append(line)
            }
            let deadline = Date().addingTimeInterval(45)
            var opened = false
            var lastError: Error?
            var attempt = 0
            while Date() < deadline, !Task.isCancelled {
                attempt += 1
                let result = await Task.detached { [weak self] () -> Error? in
                    guard let self else { return NSError(domain: "s", code: 0) }
                    do {
                        try self.ptp.connect(host: "192.168.0.1", port: 55740,
                                             interface: wifiInterface, timeout: 3)
                        return nil
                    } catch { return error }
                }.value
                if result == nil { opened = true; break }
                lastError = result
                if attempt <= 3 || attempt % 5 == 0, let err = result {
                    append("attempt \(attempt): \(err.localizedDescription)")
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            if !opened {
                throw lastError ?? NSError(domain: "wifi", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "the camera never accepted our TCP connection"])
            }
            append("TCP link to 192.168.0.1 up (attempt \(attempt))")

            // Blocking recv() calls — must not run on the main actor.
            // xappSetup uses a 300s readTimeout on the ClientState write while
            // waiting for the user to answer the camera dialog, so this would
            // pin the UI thread and macOS would kill the app as unresponsive.
            let clientState = mode.clientState
            let iface = wifiInterface
            let handshakeResult = try await Task.detached { [weak self] () -> (String, FujiXAppSession.SetupSummary) in
                guard let self else { throw FujiPTPError.notConnected }
                let name = try self.ptp.initHandshake(deviceName: clientName)
                try self.ptp.openSession()
                // xappSetup runs the full 8-step libfuji fuji_config_liveview
                // sequence and ends at DF01=20 (XApp gallery), matching what
                // real XApp puts the camera in. Initial mode is always
                // gallery; Liveview transition is done via `switchMode`.
                let s = try self.ptp.xappSetup(clientState: clientState, interface: iface)
                return (name, s)
            }.value
            let name = handshakeResult.0
            let summary = handshakeResult.1
            append("PTP session open — camera \"\(name)\"")
            startKeepalive()
            append("XApp setup: cameraState=\(summary.cameraState)  mode=\(mode.label) (ClientState=\(mode.clientState))"
                 + (summary.skipped.isEmpty ? "" : "  skipped: \(summary.skipped.joined(separator: ","))"))
            handles = summary.handles
            objectCount = summary.objectCount

            phase = .ready(name)

            if let blob = ptp.lastDeviceInfoBlob { applyCapabilities(blob) }

            // Auto-refresh gallery on connect — refreshGallery kicks off
            // thumb fetch itself once handles are populated.
            if mode == .gallery { refreshGallery() }
        } catch {
            append("failed: \(error.localizedDescription)")
            phase = .failed(error.localizedDescription)
        }
    }

    /// Joins the camera's access point. We already have the SSID and password
    /// from the BLE handover, so this goes straight through networksetup —
    /// CoreWLAN's associate refused this specific hidden WPA2/WPA3 AP with
    /// tmpErr and there is no reason to scan again when we know the name.
    /// Fires networksetup once with the SSID and password we got over BLE.
    /// Does not verify — the ptp.connect poll below is the real gate.
    /// Matches the original working flow from fuji-cli's wifi-connect.
    nonisolated func associate(ssid: String, passphrase: String?) throws {
        let task = Process()
        task.launchPath = "/usr/sbin/networksetup"
        task.arguments = ["-setairportnetwork", "en0", ssid, passphrase ?? ""]
        try task.run()
        task.waitUntilExit()
    }

    /// Snapshot of the network state right before we try TCP to the camera.
    /// Prints the interface's SSID, IPv4 address, whether the default gateway
    /// sits on 192.168.0.x, and whether the camera has answered ARP.
    nonisolated func networkStateLines(interface: String, ssid expected: String) -> [String] {
        var out: [String] = []
        let ssid = runShell("/usr/sbin/networksetup", ["-getairportnetwork", interface]) ?? ""
        out.append("state: \(ssid.trimmingCharacters(in: .whitespacesAndNewlines))")
        if !ssid.contains(expected) {
            out.append("state: not on \(expected) yet — join may still be in flight")
        }
        if let addr = runShell("/usr/sbin/ipconfig", ["getifaddr", interface]) {
            out.append("state: local IPv4 = \(addr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        if let route = runShell("/sbin/route", ["-n", "get", "192.168.0.1"]) {
            for line in route.split(separator: "\n") where line.contains("interface:") || line.contains("gateway:") {
                out.append("state: \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        if let arp = runShell("/usr/sbin/arp", ["-n", "192.168.0.1"]) {
            out.append("state: arp \(arp.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return out
    }

    /// Quick TCP probe of each candidate port so we can see which one the
    /// camera has actually opened in its current mode. Uses per-port POSIX
    /// sockets bound to the Wi-Fi interface so the probe cannot leak over
    /// Ethernet or cellular.
    nonisolated func portProbeLines(host: String, interface: String, ports: [UInt16]) -> [String] {
        let ifIndex = if_nametoindex(interface)
        return ports.map { port in
            "port \(port): \(probePort(host: host, port: port, ifIndex: ifIndex))"
        }
    }

    nonisolated func probePort(host: String, port: UInt16, ifIndex: UInt32) -> String {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return "socket() failed" }
        defer { Darwin.close(sock) }
        var index = ifIndex
        setsockopt(sock, IPPROTO_IP, IP_BOUND_IF, &index,
                   socklen_t(MemoryLayout<UInt32>.size))
        // Non-blocking with a 2-second poll deadline.
        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return "open (immediate)" }
        if errno != EINPROGRESS { return "refused/unreachable (\(String(cString: strerror(errno))))" }
        var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&pfd, 1, 2000)
        if ready == 0 { return "no response (2s timeout)" }
        if ready < 0 { return "poll failed" }
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(sock, SOL_SOCKET, SO_ERROR, &err, &len)
        if err == 0 { return "open" }
        return "closed (\(String(cString: strerror(err))))"
    }

    nonisolated func runShell(_ path: String, _ args: [String]) -> String? {
        let task = Process()
        let out = Pipe()
        task.launchPath = path
        task.arguments = args
        task.standardOutput = out
        task.standardError = Pipe()
        do { try task.run() } catch { return nil }
        task.waitUntilExit()
        return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
    }

    nonisolated func wifiInterfaceName() -> String { _wifiInterfaceName() }
    /// The Wi-Fi interface on this Mac. Almost always en0, but a Mac with
    /// USB-Ethernet or with the Wi-Fi radio at a different slot may not be.
    /// networksetup lists the mapping.
    nonisolated private func _wifiInterfaceName() -> String {
        let task = Process()
        let pipe = Pipe()
        task.launchPath = "/usr/sbin/networksetup"
        task.arguments = ["-listallhardwareports"]
        task.standardOutput = pipe
        try? task.run(); task.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(),
                         encoding: .utf8) ?? ""
        var device: String?
        var isWiFi = false
        for line in out.split(separator: "\n") {
            if line.hasPrefix("Hardware Port:") {
                isWiFi = line.contains("Wi-Fi") || line.contains("AirPort")
            }
            if isWiFi, line.hasPrefix("Device:"),
               let name = line.split(separator: " ", maxSplits: 1).last {
                device = String(name).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        return device ?? "en0"
    }

    /// Undo the last property write — pops from the undo stack and issues
    /// a write to the previous value. If there was no previous value we log
    /// and skip (removing a value from Fuji requires a specific opcode
    /// we don't have).
    func undoLastWrite() {
        guard let rec = writeUndoStack.popLast() else {
            append("undo: nothing to undo"); return
        }
        let name = fujiPropertyNames[rec.code].map { $0 } ?? String(format: "0x%04X", rec.code)
        guard let prev = rec.previous else {
            append("undo: \(name) had no previous value — cannot restore")
            return
        }
        append("undo: \(name) → \(prev) (was recent write target)")
        // writeSetting will push a NEW undo record; pop it so redo doesn't
        // loop us back and forth.
        let stackDepth = writeUndoStack.count
        writeSetting(rec.code, value: prev, dataType: rec.dataType)
        if writeUndoStack.count > stackDepth {
            writeUndoStack.removeLast()
        }
    }

    /// Save the currently-known tile values to a user-picked .json file.
    /// The snapshot is a dict {hex-code: {value: N, dataType: T}} that
    /// applyPresetFile() can consume later.
    func exportPreset() {
        let payload: [String: [String: Int64]] = Dictionary(uniqueKeysWithValues:
            settings.map { (String(format: "0x%04X", $0.key), ["value": $0.value, "dataType": Int64(dataTypes[$0.key] ?? 4)]) })
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
            append("preset: serialize failed"); return
        }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)
            .first!.appendingPathComponent("FujiPreset_\(stamp).json")
        do {
            try data.write(to: url)
            append("preset: exported \(payload.count) props → \(url.path)")
        } catch {
            append("preset: export failed — \(error.localizedDescription)")
        }
    }

    /// Load a preset .json (from exportPreset) and apply every value it
    /// contains, skipping the wireless-unwritable codes.
    func importPresetFromFile(_ url: URL) {
        do {
            let data = try Data(contentsOf: url)
            guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: [String: Int64]] else {
                append("preset: file isn't the expected {code: {value:, dataType:}} shape"); return
            }
            append("preset: loaded \(payload.count) props from \(url.lastPathComponent)")
            Task {
                for (hexCode, entry) in payload {
                    let hex = hexCode.hasPrefix("0x") ? String(hexCode.dropFirst(2)) : hexCode
                    guard let code = UInt16(hex, radix: 16),
                          let value = entry["value"],
                          let dt = entry["dataType"] else { continue }
                    if Self.wirelessUnwritable.contains(code) {
                        self.append(String(format: "preset: skip 0x%04X (wireless-unwritable)", code)); continue
                    }
                    self.writeSetting(code, value: value, dataType: UInt16(dt))
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                self.append("preset: import complete")
            }
        } catch {
            append("preset: read failed — \(error.localizedDescription)")
        }
    }

    /// Save current settings as a named recipe. Persists across launches
    /// via UserDefaults.
    func saveNamedRecipe(_ name: String) {
        namedRecipes[name] = settings
        persistNamedRecipes()
        append("recipe: saved '\(name)' (\(settings.count) props)")
    }
    func deleteNamedRecipe(_ name: String) {
        namedRecipes.removeValue(forKey: name)
        persistNamedRecipes()
        append("recipe: deleted '\(name)'")
    }
    func applyNamedRecipe(_ name: String) {
        guard let recipe = namedRecipes[name] else {
            append("recipe: no saved recipe '\(name)'"); return
        }
        append("recipe: applying saved '\(name)' (\(recipe.count) props)")
        Task {
            for (code, value) in recipe {
                if Self.wirelessUnwritable.contains(code) { continue }
                if let dt = self.dataTypes[code] {
                    self.writeSetting(code, value: value, dataType: dt)
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
            self.append("recipe: '\(name)' complete")
        }
    }

    /// Sample the current liveview at (xf, yf) and set the camera's WB
    /// Kelvin (0xD017) to the estimated temp. Very rough — uses R/B ratio;
    /// don't expect studio accuracy, but useful for mixed-light rebalancing.
    func wbEyedropperAt(xf: Double, yf: Double) {
        guard mode == .liveview,
              let img = liveviewImage,
              let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            append("wb: no frame to sample"); return
        }
        let x = Int(Double(cg.width) * xf)
        let y = Int(Double(cg.height) * yf)
        let cs = CGColorSpaceCreateDeviceRGB()
        var pixel = [UInt8](repeating: 0, count: 4)
        pixel.withUnsafeMutableBufferPointer { buf in
            if let ctx = CGContext(data: buf.baseAddress, width: 1, height: 1,
                                   bitsPerComponent: 8, bytesPerRow: 4,
                                   space: cs,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.draw(cg, in: CGRect(x: -x, y: -(cg.height - y - 1), width: cg.width, height: cg.height))
            }
        }
        let r = Double(pixel[0]), g = Double(pixel[1]), b = Double(pixel[2])
        // McCamy-ish approximation from RGB → correlated colour temperature.
        let xN = 0.4124 * r + 0.3576 * g + 0.1805 * b
        let yN = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let zN = 0.0193 * r + 0.1192 * g + 0.9505 * b
        let sum = max(1, xN + yN + zN)
        let cx = xN / sum, cy = yN / sum
        let n = (cx - 0.3320) / (0.1858 - cy)
        let cct = 449 * pow(n, 3) + 3525 * pow(n, 2) + 6823.3 * n + 5520.33
        let clamped = max(2500, min(10000, Int(cct)))
        append(String(format: "wb: eyedropper (%.2f, %.2f) R=%d G=%d B=%d → %d K", xf, yf, pixel[0], pixel[1], pixel[2], clamped))
        // Also set WB mode to Colour Temp (0x5005 = 32775) so 0xD017 is
        // honoured by the camera.
        writeSetting(0x5005, value: 32775, dataType: 4)
        writeSetting(0xD017, value: Int64(clamped), dataType: 4)
    }

    /// Assemble every JPEG in ~/Downloads matching the FujiPreset-style
    /// naming into a single time-lapse mp4 at 30 fps. Uses AVAssetWriter
    /// so it stays on-device.
    func exportTimelapse(fps: Int32 = 30) {
        append("timelapse: scanning ~/Downloads for GFX100RF_*.jpg…")
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
        let files: [URL]
        do {
            files = try FileManager.default
                .contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("GFX100RF_") && $0.pathExtension.lowercased() == "jpg" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        } catch {
            append("timelapse: scan failed — \(error.localizedDescription)"); return
        }
        guard files.count > 1 else {
            append("timelapse: found \(files.count) files — need at least 2"); return
        }
        append("timelapse: assembling \(files.count) frames at \(fps) fps")
        Task {
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let outURL = dir.appendingPathComponent("timelapse_\(stamp).mp4")
            let err = await Task.detached { () -> String? in
                do {
                    guard let firstData = try? Data(contentsOf: files[0]),
                          let firstImg = NSImage(data: firstData),
                          let firstCG = firstImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                        return "couldn't decode first frame"
                    }
                    let w = firstCG.width, h = firstCG.height
                    let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
                    let settings: [String: Any] = [
                        AVVideoCodecKey: AVVideoCodecType.h264,
                        AVVideoWidthKey: w,
                        AVVideoHeightKey: h,
                    ]
                    let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
                    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                        assetWriterInput: input,
                        sourcePixelBufferAttributes: [
                            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                            kCVPixelBufferWidthKey as String: w,
                            kCVPixelBufferHeightKey as String: h,
                        ])
                    writer.add(input)
                    writer.startWriting()
                    writer.startSession(atSourceTime: .zero)
                    var frameIndex: Int64 = 0
                    for url in files {
                        guard let d = try? Data(contentsOf: url),
                              let img = NSImage(data: d),
                              let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
                        while !input.isReadyForMoreMediaData { try? await Task.sleep(nanoseconds: 10_000_000) }
                        var pb: CVPixelBuffer? = nil
                        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
                        guard let pixel = pb else { continue }
                        CVPixelBufferLockBaseAddress(pixel, [])
                        let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pixel),
                                            width: CVPixelBufferGetWidth(pixel),
                                            height: CVPixelBufferGetHeight(pixel),
                                            bitsPerComponent: 8,
                                            bytesPerRow: CVPixelBufferGetBytesPerRow(pixel),
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue |
                                                        CGBitmapInfo.byteOrder32Little.rawValue)
                        ctx?.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                        CVPixelBufferUnlockBaseAddress(pixel, [])
                        let time = CMTime(value: frameIndex, timescale: fps)
                        adaptor.append(pixel, withPresentationTime: time)
                        frameIndex += 1
                    }
                    input.markAsFinished()
                    await writer.finishWriting()
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            if let err {
                self.append("timelapse: FAILED — \(err)")
            } else {
                self.append("timelapse: written → \(outURL.path)")
            }
        }
    }

    /// Detect the correct battery-percent source on this body. Fuji uses
    /// different codes across generations (verified via workflow scan of
    /// libfuji/vcam/gphoto issue dumps):
    ///   1. Standard 0x5001 BatteryLevel — Range [0..N], percent = v*100/N.
    ///      Works on X-T3+ / GFX-line.
    ///   2. 0xD36B FUJI_BatteryInfo2 — ASCII CSV "percent,x,y". Older bodies.
    ///   3. 0xD242 FUJI_BatteryLevel — icon-index [0..N]. Coarsest fallback.
    /// Resolved once per liveview entry and cached in batteryPercent.
    func detectBattery() {
        Task {
            let outcome: (percent: Int?, max: Int, source: String, raw: String) =
                await Task.detached { [weak self] () -> (Int?, Int, String, String) in
                    guard let self else { return (nil, 10, "no session", "-") }
                    var rawLog: [String] = []
                    // Probe all three candidates + log raw payloads so the
                    // user can see the actual bytes and correlate with the
                    // camera's on-screen display.
                    func hex(_ d: Data) -> String { d.prefix(16).map { String(format: "%02x", $0) }.joined() }

                    // 1a. Standard 0x5001 DevicePropDesc → get Range.MaxValue.
                    var stdMax: Int? = nil
                    if let descReply = try? self.ptp.transact(0x1014, params: [UInt32(0x5001)], readTimeout: 2),
                       descReply.ok, let data = descReply.data, data.count >= 8 {
                        let pv = FujiPTPClient.parsePropDesc(data, code: 0x5001, name: "battery-std")
                        rawLog.append("desc 0x5001 raw[\(hex(data))] cur=\(pv.current) dt=\(pv.dataType) allowed=\(pv.allowed)")
                        if let mx = pv.allowed.max(), mx > 0 { stdMax = Int(mx) }
                    }
                    if let d = try? self.ptp.getProp(0x5001, readTimeout: 2) {
                        rawLog.append("val 0x5001 \(d.count)B [\(hex(d))]")
                        if d.count >= 1, let mx = stdMax, mx > 0 {
                            let v = Int(d[d.startIndex])
                            let pct = min(100, v * 100 / mx)
                            return (pct, mx, "0x5001 v=\(v)/\(mx)", rawLog.joined(separator: "; "))
                        }
                    }
                    // 2. 0xD36B ASCII CSV — first field is percent 0..100.
                    if let d = try? self.ptp.getProp(0xD36B, readTimeout: 2) {
                        rawLog.append("val 0xD36B \(d.count)B [\(hex(d))]")
                        if d.count > 1 {
                            let count = Int(d[d.startIndex])
                            if count >= 1 {
                                var chars: [UInt16] = []
                                let base = d.startIndex + 1
                                for i in 0..<(count - 1) {
                                    let lo = base + i * 2
                                    guard lo + 1 < d.endIndex else { break }
                                    let unit = UInt16(d[lo]) | (UInt16(d[lo + 1]) << 8)
                                    chars.append(unit)
                                }
                                let s = String(utf16CodeUnits: chars, count: chars.count)
                                rawLog.append("D36B str '\(s)'")
                                let parts = s.split(separator: ",")
                                if let first = parts.first, let pct = Int(first) {
                                    return (min(100, max(0, pct)), 100, "0xD36B CSV '\(s)'", rawLog.joined(separator: "; "))
                                }
                            }
                        }
                    }
                    // 3. 0xD242 — full descriptor via the real parser (the
                    // earlier hand-rolled offset walk assumed UINT8 and
                    // produced a bogus "max=4"). Raw hex logged so the
                    // layout can be verified by eye.
                    if let descReply = try? self.ptp.transact(0x1014, params: [UInt32(0xD242)], readTimeout: 2),
                       descReply.ok, let data = descReply.data, data.count >= 8 {
                        let pv = FujiPTPClient.parsePropDesc(data, code: 0xD242, name: "battery")
                        rawLog.append("desc 0xD242 raw[\(hex(data))] cur=\(pv.current) dt=\(pv.dataType) allowed=\(pv.allowed)")
                    } else {
                        rawLog.append("desc 0xD242 empty/refused")
                    }
                    if let d = try? self.ptp.getProp(0xD242, readTimeout: 2), d.count >= 1 {
                        let v = Int(d[d.startIndex])
                        rawLog.append("val 0xD242 = \(v) (\(d.count)B [\(hex(d))])")
                        // Scale unresolved — the SDK-enum reading (10=60%)
                        // was disproven against the real body. Log the
                        // candidate decodes side by side; the user can
                        // match one against the camera LCD to settle it.
                        let sdkEnum = FujiPropertyValues.batteryCapacity[Int64(v)] ?? "?"
                        rawLog.append(String(format: "candidates: sdk-enum=%@ / linear-of-11=%d%% / linear-of-12=%d%%",
                                             sdkEnum, v * 100 / 11, v * 100 / 12))
                        // Don't claim a percent we can't back — HUD shows raw.
                        return (nil, 100, "0xD242 raw \(v) (scale unresolved)", rawLog.joined(separator: "; "))
                    }
                    return (nil, 10, "all sources empty", rawLog.joined(separator: "; "))
                }.value
            self.batteryPercent = outcome.percent
            self.batteryMax = outcome.max
            self.append("battery: \(outcome.source) → \(outcome.percent.map { "\($0)%" } ?? "unknown")")
            self.append("battery raw probes: \(outcome.raw)")
        }
    }

    /// Auto-tester — cycles through every writable tile code, writes 2-3
    /// distinct values, and classifies each based on read-back + event
    /// stream. Result is a CSV report in the log ready for user to paste.
    /// Automates the "figure out which props actually work over wireless"
    /// investigation the user should never have to do by hand.
    func autoTestWrites() {
        guard mode == .liveview, !isBusy else {
            append("autotest: refused — needs liveview + idle")
            return
        }
        // Own the session for the duration. Last run got corrupted when a
        // shutter fired mid-test — the session desynced and every result
        // after that point was garbage (all the ✗ MISMATCH rows).
        isBusy = true
        append("autotest: START — other controls locked until done")
        // (code, name, dt, testValues)
        var probes: [(UInt16, String, UInt16, [Int64])] = [
            (0xD001, "FilmSim",           4, [1, 11, 20]),
            (0x5005, "WB",                4, [2, 32771, 4]),
            (0xD023, "Grain",             4, [1, 3, 2]),
            (0xD029, "Shadowing",         4, [1, 2, 3]),
            (0xD01C, "NR",                4, [8192, 4096, 12288]),
            (0xD018, "Quality",           4, [1, 2, 5]),
            (0xD030, "ChromeFXBlue",      4, [1, 2, 3]),
            (0xD189, "SmoothSkin",        4, [1, 2, 3]),
            // DriveMode: values are DISCRIMINATORS for the three-way source
            // conflict — 4=Single is measured; 0x1000/0x10F0 are
            // GFX100RF.h CL/CH candidates.
            (0xD201, "DriveMode",         4, [4, 0x1000, 0x10F0]),
            (0xD032, "Clarity",           4, [0, 20, -20]),
            (0xD008, "Colour",            3, [0, 20, -20]),
            (0xD320, "HighlightTone",     3, [0, 10, -10]),
            (0xD321, "ShadowTone",        3, [0, 10, -10]),
            (0x5015, "Sharpness",         4, [0, 20, -20]),
            (0xD00B, "WBshift_RC",        3, [0, 3, -3]),
            (0xD00C, "WBshift_BY",        3, [0, 3, -3]),
            // ColorTemp: old values 5500/7500 DO NOT EXIST in the firmware's
            // 31-entry Kelvin list — they were silently dropped by design.
            // The loop also pre-writes WB=0x8007 for this code (below).
            (0xD017, "ColorTemp",         4, [3200, 5600, 10000]),
            (0xD007, "DR",                4, [100, 200, 400]),
            (0xD02E, "DR_Priority",       4, [0, 1, 2]),
            // 0xD241 AspectRatio removed: physical dial owns it (revert
            // measured — wrote 12, camera restored 9); testing again only
            // re-proves the dial.
            // FaceDetect/LongExpNR/FullTimeMF: SDK generic two-state,
            // 1=On 2=Off. The old [1,2,3]/[0,1,2] wrote off-enum values.
            (0xD020, "FaceDetect",        4, [1, 2]),
            (0xD322, "LongExpNR",         4, [1, 2]),
            // 0xD213 AELock removed: lock is a Release cameraaction
            // (AEON 0x9000), not a property write — testing the property
            // only re-proved the empty read-back.
            (0xD025, "FocusPointsGrid",   4, [1, 3, 4]),
            (0xD323, "FullTimeMF",        4, [1, 2]),
            (0xD35F, "FocusScaleUnit",    4, [1, 2]),
            (0xD207, "PriorityMode",      4, [1, 2]),
            // 0x500A FocusMode removed: physical focus-mode selector owns
            // it (revert measured with D207=2 already set).
            (0x5007, "FNumber",           4, [400, 800, 1600]),
            (0x5010, "EVComp",            3, [0, 333, -333]),
        ]
        // Probes for the properties the CAMERA itself advertises in this
        // mode (0x902B set) that we have never written. Values come from
        // the camera's own enum rather than a guess, so an off-enum drop
        // can't be confused with a refusal. 0xD246 is DriveMode per
        // Fujifilm's PC AutoSave binary — the one Capture One control
        // that is GFX100RF-write-capable and might be reachable here.
        for code in [0xD246, 0x5012, 0x500C, 0xD019, 0xD245] as [UInt16] {
            let cam = allowedValues[code] ?? []
            guard cam.count > 1 else {
                append(String(format: "autotest: skip 0x%04X — camera advertised no enum to pick from", code))
                continue
            }
            let dt = dataTypes[code] ?? fujiSDKPropertyTypes[code] ?? 4
            let name = fujiPropertyNames[code] ?? "?"
            probes.append((code, "\(name) [advertised]", dt, Array(cam.prefix(3))))
        }
        Task {
            // defer guarantees the lock is released even if the run throws
            // or the task is cancelled mid-sweep — the manual reset at the
            // end could be skipped, freezing every other control.
            defer { self.isBusy = false }
            var confirmed: [String] = []
            var reverted: [String] = []
            var unverified: [String] = []
            var refused: [String] = []
            var mismatch: [String] = []
            for (code, name, dt, values) in probes {
                guard case .ready = self.phase else {
                    self.append("autotest: session closed — stopping")
                    return
                }
                if Self.wirelessUnwritable.contains(code) {
                    refused.append("0x\(String(format: "%04X", code)) \(name)")
                    self.append("autotest: skip \(name) (wireless-unwritable set)")
                    continue
                }
                if code == 0xD017 {
                    // Kelvin writes mean nothing outside colour-temperature
                    // WB mode (0x5005 = 0x8007) — enter it for this probe.
                    _ = await Task.detached { [weak self] in
                        try? self?.ptp.setProp(0x5005, payload: FujiPTPClient.encodeInt(32775, dataType: 4), readTimeout: 3)
                    }.value
                    self.append("autotest: ColorTemp — WB set to 0x8007 colour-temp mode for this probe")
                }
                var successes = 0, empties = 0, misses = 0
                for v in values {
                    // Prefer descriptor-supplied type, then SDK table, then
                    // hardcoded probe dt. Same fallback ladder as PropTile.
                    let effectiveDt = self.dataTypes[code] ?? fujiSDKPropertyTypes[code] ?? dt
                    let outcome: (empty: Bool, matches: Bool) =
                        await Task.detached { [weak self] () -> (Bool, Bool) in
                            guard let self else { return (false, false) }
                            let pl = FujiPTPClient.encodeInt(v, dataType: effectiveDt)
                            do {
                                try self.ptp.setProp(code, payload: pl, readTimeout: 3)
                                let back = try self.ptp.getProp(code, readTimeout: 2)
                                if back.isEmpty { return (true, false) }
                                let readValue = FujiPTPClient.decodeInt(back, dataType: effectiveDt)
                                return (false, readValue == v)
                            } catch {
                                return (false, false)
                            }
                        }.value
                    if outcome.empty { empties += 1 }
                    else if outcome.matches { successes += 1 }
                    else { misses += 1 }
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
                let tag = "0x\(String(format: "%04X", code)) \(name)"
                let stats = "ok=\(successes) empty=\(empties) mismatch=\(misses)"
                if successes == values.count {
                    // Read-back passing is NOT the end of the story: the
                    // camera ACKs + mirrors the value, then restores its own
                    // setting ~1 s later via the event stream (measured on
                    // Quality: wrote 4, "OK verified", event D018: 4 → 1).
                    // Wait for the event window, then compare the cached
                    // settings (event-updated) against the last write.
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    let lastWritten = values.last!
                    if let now = self.settings[code], now != lastWritten {
                        reverted.append("\(tag) [wrote \(lastWritten), camera restored \(now)]")
                        self.append("autotest: ↩️ \(tag) REVERTED by camera — wrote \(lastWritten), events restored \(now). ACK is cosmetic; body setting wins.")
                    } else {
                        confirmed.append("\(tag) [\(stats)]")
                        self.append("autotest: ✅ \(tag) confirmed writable + sticky (\(stats))")
                    }
                } else if empties == values.count {
                    unverified.append("\(tag) [\(stats)]")
                    self.append("autotest: ⚠︎ \(tag) unverified — empty read-back (\(stats))")
                } else {
                    mismatch.append("\(tag) [\(stats)]")
                    self.append("autotest: ✗ \(tag) mixed / mismatch (\(stats))")
                }
                if code == 0xD017 {
                    _ = await Task.detached { [weak self] in
                        try? self?.ptp.setProp(0x5005, payload: FujiPTPClient.encodeInt(2, dataType: 4), readTimeout: 3)
                    }.value
                    self.append("autotest: ColorTemp — WB restored to Auto")
                }
            }
            // Shutter write-path probe — 0x500D returned 0x201C even with
            // the dial at T, so either our microsecond ladder values aren't
            // in the camera's accepted list, or 0x500D isn't the write path.
            // Three discriminating experiments:
            //   1. Echo-write the camera's OWN current metered value (D240,
            //      flag-masked) back into 0x500D. Same value → if THIS also
            //      gets 0x201C, 0x500D rejects writes wholesale (not a
            //      value problem).
            //   2. Write directly to 0xD240.
            //   3. Vendor opcode 0x902C StepShutterSpeed with param=1 then
            //      param=0xFFFFFFFF (-1) — the Camera-Remote-era relative
            //      step. Zero OSS callers; params are a guess, camera's
            //      response code tells us if the opcode is even accepted.
            self.append("autotest: shutter write-path probe")
            let d240 = self.settings[0xD240].map { UInt32(truncatingIfNeeded: $0) & 0x7FFF_FFFF }
            guard case .ready = self.phase else {
                self.append("autotest: session closed before the shutter probe — stopping")
                return
            }
            let probeResults: [String] = await Task.detached { [weak self] () -> [String] in
                guard let self else { return ["session gone"] }
                var out: [String] = []
                if let cur = d240, cur > 0 {
                    do {
                        try self.ptp.setProp(0x500D, payload: FujiPTPClient.encodeInt(Int64(cur), dataType: 6), readTimeout: 3)
                        out.append("echo current \(cur)µs into 0x500D → OK (values were the problem, not the prop)")
                    } catch {
                        out.append("echo current \(cur)µs into 0x500D → REFUSED (\(error.localizedDescription)) — 0x500D itself rejects writes")
                    }
                    do {
                        try self.ptp.setProp(0xD240, payload: FujiPTPClient.encodeInt(Int64(cur), dataType: 6), readTimeout: 3)
                        out.append("write \(cur)µs into 0xD240 → OK")
                    } catch {
                        out.append("write into 0xD240 → REFUSED (\(error.localizedDescription))")
                    }
                } else {
                    out.append("no D240 metered value available — echo probes skipped")
                }
                // 0x902C step opcode: CONFIRMED live — param=1 returned OK
                // and the metered shutter stepped 60000→50000 µs (1/3 stop
                // faster). param=0xFFFFFFFF got 0x2006, so the reverse
                // direction uses a different encoding. Sweep candidates and
                // read D240 between attempts to see which way each steps.
                func d240Now() -> String {
                    if let d = try? self.ptp.getProp(0xD240, readTimeout: 1), d.count >= 4 {
                        var v: UInt32 = 0
                        _ = withUnsafeMutableBytes(of: &v) { d.copyBytes(to: $0, count: 4) }
                        return "\(v & 0x7FFF_FFFF)µs"
                    }
                    return "n/a (watch event 0xD240 in log)"
                }
                out.append("D240 before steps: \(d240Now())")
                // Measured last run: param=1 stepped DOWN, param=0 ALSO
                // stepped down, param=2 → 0x2006. Direction may live in a
                // SECOND param slot — the [x,1] probes were never isolated
                // against [x,0], so this sweep adds the missing half.
                let stepCandidates: [(String, [UInt32])] = [
                    ("param=1", [1]),
                    ("param=0", [0]),
                    ("params=1,0", [1, 0]),
                    ("params=0,0", [0, 0]),
                    ("params=1,1", [1, 1]),
                    ("params=0,1", [0, 1]),
                    ("params=2,1", [2, 1]),
                    ("params=1,2", [1, 2]),
                ]
                for (label, params) in stepCandidates {
                    do {
                        let r = try self.ptp.transact(0x902C, params: params, readTimeout: 3)
                        out.append("0x902C(\(label)) → 0x\(String(format: "%04X", r.code)); D240 now \(d240Now())")
                    } catch {
                        out.append("0x902C(\(label)) → error \(error.localizedDescription)")
                    }
                    usleep(300_000)
                }
                // Same sweep shape for aperture (0x902D) and EV (0x902E) —
                // one param=1 probe each, to learn whether the whole step
                // family is alive on this body.
                // 0x9026/0x9027: gphoto names them SetFocusPoint(LockS1Lock)
                // / ResetFocusPoint(UnlockS1Lock) — candidate REAL S1 path
                // over XApp (D208 actions are inert). Probe with no params.
                for (name, op) in [("SetFocusPoint/LockS1Lock", UInt16(0x9026)), ("ResetFocusPoint/UnlockS1Lock", UInt16(0x9027))] {
                    do {
                        let r = try self.ptp.transact(op, params: [], readTimeout: 3)
                        out.append("0x\(String(format: "%04X", op)) \(name)() → 0x\(String(format: "%04X", r.code))")
                    } catch {
                        out.append("0x\(String(format: "%04X", op)) \(name)() → error \(error.localizedDescription)")
                    }
                    usleep(300_000)
                }
                for (name, op) in [("StepFNumber", UInt16(0x902D)), ("StepExposureBias", UInt16(0x902E))] {
                    do {
                        let r = try self.ptp.transact(op, params: [1], readTimeout: 3)
                        out.append("0x\(String(format: "%04X", op)) \(name)(1) → 0x\(String(format: "%04X", r.code))")
                    } catch {
                        out.append("0x\(String(format: "%04X", op)) \(name)(1) → error \(error.localizedDescription)")
                    }
                    usleep(300_000)
                }
                // D240 direct-write efficacy: write a DIFFERENT value (half
                // the current) and see if the meter follows — echo-writes
                // can't distinguish accepted-and-applied from ignored.
                if let cur = d240, cur > 200 {
                    let target = cur / 2
                    do {
                        try self.ptp.setProp(0xD240, payload: FujiPTPClient.encodeInt(Int64(target), dataType: 6), readTimeout: 3)
                        usleep(600_000)
                        out.append("write \(target)µs into 0xD240 → OK; D240 now \(d240Now()) (if unchanged, D240 write is cosmetic)")
                    } catch {
                        out.append("write \(target)µs into 0xD240 → REFUSED (\(error.localizedDescription))")
                    }
                }
                return out
            }.value
            for line in probeResults { self.append("autotest: shutter-probe — \(line)") }

            // 0x902B cross-check — the blob's prop set is authoritative for
            // the current mode (gphoto discards its entire injected list
            // for it). This settles which empty-readback props even EXIST
            // over wireless XApp, and hands us their real current values +
            // enums. A single-value enum / [0-0] range = currently
            // disabled or dial-owned.
            let blobLines: [String] = await Task.detached { [weak self] () -> [String] in
                guard let self else { return [] }
                guard let r = try? self.ptp.transact(0x902B, readTimeout: 5),
                      let d = r.data, !d.isEmpty else { return ["0x902B refetch failed"] }
                let recs = FujiHelpers.parse902B(d)
                var lines = ["0x902B: \(d.count) B, \(recs.count) props parsed"]
                for rec in recs {
                    let name = fujiSDKPropertyNames[rec.code] ?? fujiPropertyNames[rec.code] ?? "?"
                    let allowedStr = rec.allowed.isEmpty ? "" : " allowed=\(rec.allowed)"
                    lines.append(String(format: "0x902B: 0x%04X %@ dt=%d %@ cur=%@ %@%@",
                                        rec.code, name, rec.dataType,
                                        rec.getSet == 1 ? "rw" : "ro",
                                        rec.current.map(String.init) ?? "—",
                                        rec.form, allowedStr))
                }
                let present = Set(recs.map(\.code))
                let tested = probes.map(\.0)
                let absent = tested.filter { !present.contains($0) }
                if !absent.isEmpty {
                    lines.append("0x902B: tested-but-ABSENT (not exposed over XApp): "
                                 + absent.map { String(format: "0x%04X", $0) }.joined(separator: " "))
                }
                return lines
            }.value
            for line in blobLines { self.append("autotest: \(line)") }

            self.append("autotest: DONE — \(confirmed.count) sticky, \(reverted.count) reverted-by-camera, \(unverified.count) empty-readback, \(mismatch.count) mismatch, \(refused.count) refused")
            self.append("autotest: CONFIRMED writable+sticky — \(confirmed.joined(separator: "; "))")
            if !reverted.isEmpty {
                self.append("autotest: REVERTED (ACK cosmetic, body setting wins) — \(reverted.joined(separator: "; "))")
            }
            if !unverified.isEmpty {
                self.append("autotest: EMPTY read-back (probably silently dropped) — \(unverified.joined(separator: "; "))")
            }
            if !mismatch.isEmpty {
                self.append("autotest: MISMATCH / partial — \(mismatch.joined(separator: "; "))")
            }
            self.append("autotest: controls unlocked")
        }
    }

    /// Bulb exposure — camera Manual mode required. Sets shutter to bulb
    /// sentinel, half-presses AF, opens shutter, holds for `seconds`, closes.
    func bulb(seconds: Double) {
        guard mode == .liveview, !isBusy else {
            append("bulb: refused — not in liveview or busy"); return
        }
        isBusy = true
        Task {
            defer { self.isBusy = false }
            // Routed through the BLE release: the PTP bulb sat on the
            // 0xD208 0x0500 / 0x000C pair, the same action family proven
            // inert for stills here, and shipped with no verdict at all.
            // The BLE hold is the same physical press that works for
            // normal frames, just held open.
            self.append("bulb: BLE hold \(seconds)s — camera must be in B (bulb) on the shutter dial")
            let before = self.settings[0xD229]
            do {
                try await self.ble.bulbExposure(seconds: seconds)
                self.shutterTicks += 1
            } catch {
                self.append("bulb: FAILED — \(error.localizedDescription)"); return
            }
            await self.captureVerdict("bulb", before: before)
        }
    }

    /// Half-press AF trigger (S1) over BLE — the physical half-press. The
    /// PTP D208 0x0200 action ACKed but never drove AF on this body
    /// (D209 stayed 0), same inert class as the shoot action. Hold ends
    /// with cancelHalfPress().
    /// Wi-Fi half-press — the path XApp's own library uses (0x9026 LockS1Lock
    /// with an AFArea param, released with 0x9027 UnlockS1Lock). Unlike the BLE
    /// hold this needs no Bluetooth, so it works inside a SoftAP-only session.
    func halfPressAFWiFi(holdMs: Int = 1200) {
        guard mode == .liveview, !isBusy else { append("halfpress-wifi: not in liveview or busy"); return }
        isBusy = true
        Task { @MainActor in
            defer { self.isBusy = false }
            let out = await Task.detached { () -> String in
                let p = self.ptp
                var lines: [String] = []
                do {
                    let a = try p.lockS1()
                    lines.append("0x9026 LockS1Lock -> \(String(format: "0x%04X", a))")
                    usleep(UInt32(holdMs) * 1000)
                    let b = try p.unlockS1()
                    lines.append("0x9027 UnlockS1Lock -> \(String(format: "0x%04X", b))")
                } catch {
                    lines.append("failed: \(error.localizedDescription)")
                }
                return lines.joined(separator: "; ")
            }.value
            self.append("halfpress-wifi: \(out)")
        }
    }

    /// MORE ▸ Diagnostics: writes three corners through 0xD17C with each
    /// byte order, 3 s apart, so the camera screen shows which order moves
    /// the AF frame top-left → top-right → bottom-left (AP-02).
    func afPointCalibrate() {
        guard mode == .liveview, !isBusy else { append("af-calib: needs liveview + idle"); return }
        isBusy = true
        let dims = afGridDims
        append("af-calib: watch the camera — for each order: top-left, top-right, bottom-left, 3 s apart")
        Task {
            defer { self.isBusy = false }
            for order in [FujiHelpers.AFPointOrder.colHigh, .rowHigh] {
                for (name, col, row) in [("top-left", 1, 1), ("top-right", dims.cols, 1), ("bottom-left", 1, dims.rows)] {
                    let line = await Task.detached { [weak self] () -> String in
                        guard let self else { return "session gone" }
                        do { return String(format: "0x%08X", try self.ptp.setAFPointD17C(col: col, row: row, order: order)) }
                        catch { return "failed — \(error.localizedDescription)" }
                    }.value
                    self.append("af-calib \(order.rawValue) \(name) (col \(col), row \(row)) → \(line)")
                    self.afPoint = (col, row, dims.cols, dims.rows)
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
            }
            self.append("af-calib: done — pick the order whose three moves matched the camera under MORE ▸ Diagnostics")
        }
    }

    /// MORE ▸ Diagnostics: measures the PTP half-press candidates without
    /// taking a picture (HP-02 reads the lines it logs).
    func halfPressProbeRun() {
        guard mode == .liveview, !isBusy else { append("halfpress-probe: needs liveview + idle"); return }
        isBusy = true
        append("halfpress-probe: A 0x9026(0) / B 0x9026(1) / C D208 S1 — no picture is taken")
        Task {
            defer { self.isBusy = false }
            let lines = await Task.detached { [weak self] in self?.ptp.halfPressProbe() ?? [] }.value
            for l in lines { self.append("halfpress-probe \(l.step): \(l.text)") }
            self.append("halfpress-probe: done — \(lines.count) step(s) recorded")
        }
    }

    /// 0x9030 CancelInitiateCapture — the documented way to unwedge a capture
    /// the camera accepted but never finished.
    func cancelCapture() {
        Task { @MainActor in
            let out = await Task.detached { () -> String in
                let p = self.ptp
                do { return String(format: "0x%04X", try p.cancelInitiateCapture()) }
                catch { return "failed: \(error.localizedDescription)" }
            }.value
            self.append("cancel-capture: 0x9030 -> \(out)")
        }
    }

    func halfPressAF() {
        guard mode == .liveview else { append("halfpress: not in liveview"); return }
        append("halfpress: BLE focus hold (physical S1)")
        afHolding = true
        serialBLE("halfpress") { [weak self] in try await self?.ble.focus() }
    }

    /// Relative shutter step via 0x902C — the only live shutter path found:
    /// 0x500D refuses ALL writes (even echoing its own value). param=1
    /// measured to step 1/3 stop faster (60000→50000 µs, dial at T);
    /// with the dial at A the camera keeps metering and steps are ignored
    /// (D240 carries the auto flag). param=0's direction is still being
    /// isolated by TEST — every press here logs D240 before → after, so
    /// each tap is itself a measurement.
    /// MEASURED param direction, all three opcodes consistent (log,
    /// 2026-08-24): **param 0 lowers the exposure value, param 1 raises
    /// it.** 0x902C param=0 makes the shutter faster (D240 µs falls:
    /// 20000→13000→5000); 0x902D param=0 stops down (f/4.0→f/7.1); 0x902E
    /// param=0 lowers EV. The earlier `up:` abstraction inverted the
    /// shutter — pressing "faster" sent param 1 and slowed it. Each
    /// caller now names the raw param from the log directly.
    func shutterStep(faster: Bool) {
        // faster = shorter exposure = param 0.
        stepOpcode(0x902C, prop: 0x500D, param: faster ? 0 : 1, tag: "shutter-step")
    }

    /// Relative aperture step via 0x902D StepFnumber (first-party name from
    /// Fujifilm's own ImportCore binary).
    func apertureStep(smaller: Bool) {
        // smaller aperture = stop down = larger f = less light = param 0.
        stepOpcode(0x902D, prop: 0x5007, param: smaller ? 0 : 1, tag: "f-step")
    }

    /// Shared driver for the 0x902C/0x902D/0x902E step family.
    private func stepOpcode(_ opcode: UInt16, prop: UInt16, param: UInt32, tag: String) {
        guard mode == .liveview, !isBusy else { append("\(tag): not in liveview or busy"); return }
        let params: [UInt32] = [param]
        let liveCode: UInt16 = (prop == 0x500D) ? 0xD240 : prop
        let before = settings[liveCode]
        func show(_ v: Int64?) -> String {
            guard let v else { return "—" }
            let masked = (liveCode == 0xD240) ? Int64(UInt32(truncatingIfNeeded: v) & 0x7FFF_FFFF) : v
            return FujiPropertyValues.label(code: prop, value: masked) ?? "\(masked)"
        }
        Task {
            let code = await Task.detached { [weak self] () -> UInt16 in
                guard let self else { return 0 }
                return (try? self.ptp.transact(opcode, params: params, readTimeout: 3))?.code ?? 0
            }.value
            // Watch the value for 2.5 s instead of taking one reading. The
            // camera publishes the change ~1 s later, and in an auto
            // exposure mode it then pulls the value back on its own — a
            // single sample cannot tell "never moved" from "moved and was
            // overridden", and those need different answers.
            var trajectory: [Int64] = []
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if let v = self.settings[liveCode], trajectory.last != v { trajectory.append(v) }
            }
            let moved = trajectory.first(where: { $0 != before })
            let settled = self.settings[liveCode]
            let path = ([before].compactMap { $0 } + trajectory).map(show).joined(separator: " → ")
            if moved == nil {
                self.append("\(tag): 0x\(String(format: "%04X", opcode))(param=\(params[0])) → 0x\(String(format: "%04X", code)); value never moved from \(show(before))")
            } else if settled == before {
                self.append("\(tag): 0x\(String(format: "%04X", opcode))(param=\(params[0])) → 0x\(String(format: "%04X", code)); MOVED then the camera restored it: \(path). The camera is metering this value itself (exposure program 0x500E = \(self.settings[0x500E].map(String.init) ?? "?")), so it overrides ours.")
            } else {
                self.append("\(tag): 0x\(String(format: "%04X", opcode))(param=\(params[0])) → 0x\(String(format: "%04X", code)); \(path)")
            }
        }
    }

    /// Relative EV step via 0x902E.
    /// names this opcode StepExposureBias (`_FTL_PTP_StepExposureBias`,
    /// 1 param), so the step family is first-party, not a gphoto guess —
    /// and 0x902C from the same family is the only thing that has ever
    /// moved an exposure value on this body. Property writes to 0x5010
    /// ACK then revert ~1 s later even with the EV dial at C, so this is
    /// the remaining candidate path for exposure compensation.
    func evStep(up: Bool) {
        // EV up = more light = param 1.
        stepOpcode(0x902E, prop: 0x5010, param: up ? 1 : 0, tag: "ev-step")
    }

    /// AE / AF lock. SDK Release-action table
    /// CameraAction fire, NOT a property — ON codes live in the high byte
    /// (AEON=0x9000, AFON=0x9100), release codes in the low byte
    /// (AFOFF=0x0001, AEOFF=0x0002). Same value scheme our proven shoot
    /// arm uses (SDK_Shoot 0x0304 = S2|S1OFF). 0xD213 writes ACK empty
    /// and change nothing — that tile is gone.
    func toggleAELock() {
        lockAction(name: "AE-L", code: aeLocked ? 0x0002 : 0x9000, engaging: !aeLocked) { self.aeLocked = $0 }
    }
    func toggleAFLock() {
        lockAction(name: "AF-L", code: afLocked ? 0x0001 : 0x9100, engaging: !afLocked) { self.afLocked = $0 }
    }
    private func lockAction(name: String, code: UInt16, engaging: Bool,
                            apply: @escaping (Bool) -> Void) {
        guard mode == .liveview, !isBusy else {
            append("\(name): not in liveview or busy"); return
        }
        append(String(format: "%@: %@ (cameraaction 0x%04X)", name, engaging ? "engage" : "release", code))
        Task {
            let err = await Task.detached { [weak self] () -> String? in
                guard let self else { return "session gone" }
                do { try self.ptp.cameraAction(code); return nil }
                catch { return error.localizedDescription }
            }.value
            if let err {
                self.append("\(name): FAILED — \(err)")
            } else {
                apply(engaging)
                if engaging, name == "AE-L" {
                    self.append("AE-L: fired ok — if the hold is real, the 0x5007/0xD240 metering events stop drifting until release")
                }
            }
        }
    }

    /// Start continuous AF drive (AF-C). Camera keeps tracking focus until
    /// afDriveStop is called. cameraaction 0x9300 start; release is
    /// XSDK_RELEASE_N_AF = 0x0020 (XAPI.H:297) — the old 0x0005 was an
    /// unsourced AFOFF|S1OFF composite the header never defines as the
    /// AF pair.
    func afDriveStart() {
        guard mode == .liveview else { append("afdrive: not in liveview"); return }
        append("afdrive: start continuous AF (0x9300)")
        Task { try? await Task.detached { [weak self] in
            try self?.ptp.cameraAction(0x9300)
        }.value }
    }
    func afDriveStop() {
        append("afdrive: stop continuous AF (0x0020 N_AF)")
        Task { try? await Task.detached { [weak self] in
            try self?.ptp.cameraAction(0x0020)
        }.value }
    }

    /// EXP1 — legacy DF01=5 remote-mode fire. On pre-XApp bodies this is
    /// the state where a bare 0x100E genuinely actuates (hkr X-T1 recipe:
    /// DF01=5, DF24 echo, 0x101C left ACTIVE, no D208, no pre-terminate).
    /// libfuji never sends 5 on the XApp transport, so whether this
    /// generation still implements it is untested by anyone. May wedge
    /// the session — reconnect if liveview doesn't come back.
    func expLegacyRemoteFire() {
        guard mode == .liveview, !isBusy else { append("EXP1: needs liveview + idle"); return }
        isBusy = true
        append("EXP1: legacy DF01=5 fire — if the camera wedges, reconnect")
        // Stop the 1 Hz keepalive for the duration: it runs transact() on
        // its own detached task, and EXP1 touches lastCaptureTxid /
        // currentTxid outside ioLock. Removing the concurrent writer
        // avoids the race entirely (close() does the same).
        stopKeepalive()
        Task {
            defer { self.isBusy = false; self.startKeepalive() }
            let d229Before = self.settings[0xD229]
            self.stopLiveview()
            let lines = await Task.detached { [weak self] () -> [String] in
                guard let self else { return ["session gone"] }
                let p = self.ptp
                var out: [String] = []
                func hex(_ c: UInt16) -> String { String(format: "0x%04X", c) }
                if p.lastCaptureTxid != 0 {
                    _ = try? p.transact(0x1018, params: [p.lastCaptureTxid], readTimeout: 3)
                    p.lastCaptureTxid = 0
                }
                p.drainEvents("exp1")
                do { try p.setProp16(0xDF01, 5, readTimeout: 5); out.append("DF01=5 accepted") }
                catch { out.append("DF01=5 REFUSED — \(error.localizedDescription)"); return out }
                p.drainEvents("exp1")
                if let v = try? p.getProp(0xDF24), !v.isEmpty {
                    _ = try? p.setProp(0xDF24, payload: v)
                    out.append("DF24 echoed (\(v.count) B)")
                }
                _ = try? p.transact(0x902B, readTimeout: 5)
                let tx = p.currentTxid
                if let r = try? p.transact(0x101C, params: [0, 0], readTimeout: 5) {
                    out.append("0x101C → \(hex(r.code)) — LEFT ACTIVE")
                    if r.ok { p.lastCaptureTxid = tx }
                } else { out.append("0x101C failed") }
                p.drainEvents("exp1")
                do {
                    let r = try p.transact(0x100E, params: [0, 0], readTimeout: 8)
                    out.append("bare 0x100E → \(hex(r.code)) — listen for the shutter!")
                } catch { out.append("bare 0x100E failed — \(error.localizedDescription)") }
                usleep(800_000)
                p.drainEvents("exp1")
                if let r = try? p.transact(0x9022, params: [], readTimeout: 5) {
                    out.append("0x9022 drain → \(hex(r.code)), \(r.data?.count ?? 0) B preview")
                }
                p.drainEvents("exp1")
                return out
            }.value
            for l in lines { self.append("EXP1: \(l)") }
            _ = await Task.detached { [weak self] in self?.ptp.rearmLiveviewAfterCapture() }.value
            self.startLiveview()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            switch (d229Before, self.settings[0xD229]) {
            case let (b?, a?) where a < b: self.append("EXP1: ✅ FILE WRITTEN (\(b)→\(a)) — DF01=5 is the trigger!")
            case let (b?, a?): self.append("EXP1: no file (D229 \(b)→\(a))")
            default: self.append("EXP1: D229 verdict unavailable")
            }
        }
    }

    /// EXP2 — S1-lock arming probe inside the current session:
    /// 0x9026 LockS1Lock → bare 0x100E → 0x9030 CancelInitiateCapture →
    /// 0x9027 UnlockS1Lock, plus a D207 stick-vs-drop isolation first.
    /// 0x9030's existence in current libfuji headers implies 0x100E is
    /// still a live concept in the modern protocol; none of these have
    /// OSS call sites.
    func expS1LockFire() {
        guard mode == .liveview, !isBusy else { append("EXP2: needs liveview + idle"); return }
        isBusy = true
        append("EXP2: 0x9026 S1-lock + bare 0x100E probe")
        Task {
            defer { self.isBusy = false }
            let d229Before = self.settings[0xD229]
            self.stopLiveview()
            let lines = await Task.detached { [weak self] () -> [String] in
                guard let self else { return ["session gone"] }
                let p = self.ptp
                var out: [String] = []
                func hex(_ c: UInt16) -> String { String(format: "0x%04X", c) }
                // D207 isolation: does the write stick, drop, or refuse?
                do {
                    try p.setProp16(0xD207, 2, readTimeout: 3)
                    let back = try? p.getProp(0xD207, readTimeout: 2)
                    out.append("D207=2 write OK, read-back \(back?.isEmpty == false ? "\(FujiPTPClient.decodeInt(back!, dataType: 4))" : "EMPTY (dropped like D208)")")
                } catch { out.append("D207=2 REFUSED — \(error.localizedDescription)") }
                // 0x9026 takes ONE param per Fujifilm's own binary
                // (_FTL_PTP_LockS1Lock, param count 1) — the earlier
                // zero-param call was based on gphoto's SetFocusPoint
                // guess. Try 1 and 0 as the argument.
                for arg in [UInt32(1), UInt32(0)] {
                    if let r = try? p.transact(0x9026, params: [arg], readTimeout: 3) {
                        out.append("0x9026 LockS1Lock(\(arg)) → \(hex(r.code))")
                    } else { out.append("0x9026 LockS1Lock(\(arg)) failed") }
                    usleep(300_000)
                }
                usleep(500_000)
                do {
                    let r = try p.transact(0x100E, params: [0, 0], readTimeout: 8)
                    out.append("bare 0x100E (no D208, no terminate) → \(hex(r.code))")
                } catch { out.append("bare 0x100E failed — \(error.localizedDescription)") }
                usleep(800_000)
                p.drainEvents("exp2")
                if let r = try? p.transact(0x9030, params: [], readTimeout: 3) { out.append("0x9030 CancelInitiateCapture → \(hex(r.code))") }
                if let r = try? p.transact(0x9027, params: [], readTimeout: 3) { out.append("0x9027 UnlockS1Lock → \(hex(r.code))") }
                p.drainEvents("exp2")
                return out
            }.value
            for l in lines { self.append("EXP2: \(l)") }
            _ = await Task.detached { [weak self] in self?.ptp.rearmLiveviewAfterCapture() }.value
            self.startLiveview()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            switch (d229Before, self.settings[0xD229]) {
            case let (b?, a?) where a < b: self.append("EXP2: ✅ FILE WRITTEN (\(b)→\(a)) — S1-lock arming works!")
            case let (b?, a?): self.append("EXP2: no file (D229 \(b)→\(a))")
            default: self.append("EXP2: D229 verdict unavailable")
            }
        }
    }

    /// EXP3 — the ReleaseEx arming path. Fujifilm's XAPI picks the
    /// arming property at RUNTIME: XSDK_Release (api 0x1112) writes UINT16
    /// 0xD208, while XSDK_ReleaseEx (api 0x1116) writes a completely
    /// separate UINT32 property 0xD039 with a different value scheme —
    /// 0x00010000 S1, 0x01000000 one-push AF, 0x00080000 auto-WB,
    /// 0x00000001 CancelS1 — each committed with a bare 0x100E. We have
    /// only ever tried the 0xD208 half, which is measured inert here, so
    /// 0xD039 is an untouched arming surface inside the SoftAP session.
    /// Also fires the two D208 actions we never sent (0x8000 auto-WB,
    /// 0x0600 one-push AF from the model-specific path) since a visible
    /// AWB measurement or lens movement would prove the action channel is
    /// alive even if the shutter is gated separately.
    func expReleaseExFire() {
        guard mode == .liveview, !isBusy else { append("EXP3: needs liveview + idle"); return }
        isBusy = true
        append("EXP3: 0xD039 ReleaseEx arming path + untried D208 actions")
        Task {
            defer { self.isBusy = false }
            let d229Before = self.settings[0xD229]
            let lines = await Task.detached { [weak self] () -> [String] in
                guard let self else { return ["session gone"] }
                let p = self.ptp
                var out: [String] = []
                func hex(_ c: UInt16) -> String { String(format: "0x%04X", c) }
                func fire(_ label: String) {
                    do {
                        let r = try p.transact(0x100E, params: [0, 0], readTimeout: 8)
                        out.append("  \(label): 0x100E → \(hex(r.code))")
                    } catch { out.append("  \(label): 0x100E failed — \(error.localizedDescription)") }
                }
                // Read D039 first — if it answers at all, it exists here.
                if let d = try? p.getProp(0xD039, readTimeout: 2), !d.isEmpty {
                    out.append("0xD039 reads \(FujiPTPClient.decodeInt(d, dataType: 6)) (\(d.count) B) — property exists")
                } else {
                    out.append("0xD039 read empty — may still accept writes (D208 reads empty too)")
                }
                let releaseEx: [(String, Int64)] = [
                    ("S1 0x00010000", 0x0001_0000),
                    ("S2/shoot 0x00020000?", 0x0002_0000),
                    ("one-push AF 0x01000000", 0x0100_0000),
                ]
                for (label, v) in releaseEx {
                    do {
                        try p.setProp(0xD039, payload: FujiPTPClient.encodeInt(v, dataType: 6), readTimeout: 3)
                        out.append("0xD039 = \(label) armed OK")
                        fire(label)
                    } catch {
                        out.append("0xD039 = \(label) REFUSED — \(error.localizedDescription)")
                    }
                    usleep(600_000)
                }
                _ = try? p.setProp(0xD039, payload: FujiPTPClient.encodeInt(1, dataType: 6), readTimeout: 3)
                // Untried D208 actions. Auto-WB is visible on the body's
                // own screen, so it discriminates "action channel dead"
                // from "shutter specifically gated".
                for (label, code) in [("auto-WB 0x8000", UInt16(0x8000)), ("one-push AF 0x0600", UInt16(0x0600))] {
                    do {
                        try p.cameraAction(code)
                        out.append("D208 \(label) + 0x100E OK — watch the camera for a visible reaction")
                    } catch { out.append("D208 \(label) failed — \(error.localizedDescription)") }
                    usleep(800_000)
                }
                p.drainEvents("exp3")
                return out
            }.value
            for l in lines { self.append("EXP3: \(l)") }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            switch (d229Before, self.settings[0xD229]) {
            case let (b?, a?) where a < b: self.append("EXP3: ✅ FILE WRITTEN (\(b)→\(a)) — ReleaseEx path fires!")
            case let (b?, a?): self.append("EXP3: no file (D229 \(b)→\(a))")
            default: self.append("EXP3: D229 verdict unavailable")
            }
        }
    }

    /// EXP4 — Fujifilm's OWN capture-capability test, run against our
    /// SoftAP session. XAPI's CCommandOpenClose::Open_IsShootingCamera
    /// issues PTP 0x1001 GetDeviceInfo, scans the OperationsSupported
    /// array for opcode 0x100E, and refuses to open a shooting session
    /// (SDKErr 0x4B) when it is absent. We skip 0x1001 entirely at
    /// bootstrap, so this has never been checked. If 0x100E is missing
    /// from the array in ClientState 22, that is the camera stating in
    /// its own words that this session cannot shoot — which settles the
    /// inert-capture question instead of inferring it from D229.
    func expShootingCapabilityCheck() {
        guard case .ready = phase, !isBusy else { append("EXP4: needs a live session"); return }
        isBusy = true
        Task {
            defer { self.isBusy = false }
            let lines = await Task.detached { [weak self] () -> [String] in
                guard let self else { return ["session gone"] }
                let p = self.ptp
                var out: [String] = []
                guard let r = try? p.transact(0x1001, params: [], readTimeout: 5), let d = r.data, d.count > 12 else {
                    out.append("0x1001 GetDeviceInfo returned nothing — Fuji's own gate would be unevaluable here")
                    return out
                }
                out.append("0x1001 GetDeviceInfo → \(d.count) B")
                out.append("raw = \(d.prefix(160).map { String(format: "%02x", $0) }.joined())")
                // Standard PTP DeviceInfo: u16 std ver, u32 vendor ext id,
                // u16 vendor ver, then a string, then the operations array
                // (u32 count + u16 codes). The leading string length is a
                // byte count of UTF-16 units, so walk it rather than guess.
                let b = [UInt8](d)
                var i = 8
                if i < b.count { i += 1 + Int(b[i]) * 2 }   // VendorExtensionDesc string
                func u32(_ k: Int) -> UInt32? {
                    guard k + 4 <= b.count else { return nil }
                    return UInt32(b[k]) | UInt32(b[k+1]) << 8 | UInt32(b[k+2]) << 16 | UInt32(b[k+3]) << 24
                }
                if i + 2 <= b.count { i += 2 }              // FunctionalMode u16
                guard let n = u32(i), n < 512 else {
                    out.append("operations array not where standard PTP puts it — inspect the raw dump above")
                    return out
                }
                i += 4
                var ops: [UInt16] = []
                for _ in 0..<Int(n) {
                    guard i + 2 <= b.count else { break }
                    ops.append(UInt16(b[i]) | UInt16(b[i+1]) << 8)
                    i += 2
                }
                out.append("OperationsSupported (\(ops.count)): " + ops.map { String(format: "%04X", $0) }.joined(separator: " "))
                let canShoot = ops.contains(0x100E)
                out.append(canShoot
                    ? "0x100E IS advertised — by Fujifilm's own test this session is capture-capable, so the block is elsewhere (state, not capability)"
                    : "0x100E is NOT advertised — Fujifilm's own SDK would refuse to open a shooting session here (SDKErr 0x4B). Capture over this transport is closed by design.")
                for (name, op) in [("InitiateOpenCapture", UInt16(0x101C)), ("MovieCapture", UInt16(0x9020)), ("StepShutterspeed", UInt16(0x902C)), ("StepExposureBias", UInt16(0x902E))] {
                    out.append("  \(name) \(String(format: "0x%04X", op)): \(ops.contains(op) ? "advertised" : "absent")")
                }
                return out
            }.value
            for l in lines { self.append("EXP4: \(l)") }
        }
    }

    /// EXP5 — is PC priority what is killing the release? Fujifilm's SDK
    /// devotes a section to Camera-priority vs PC-priority mode, and we
    /// have been claiming PC priority (0xD207=2 + 0xD38C=1) on every
    /// liveview entry while having no working PC-side release. This hands
    /// priority back, fires the BLE release, and reports the D229 verdict;
    /// then optionally re-claims so the state is where it started.
    func expReleasePriorityTest() {
        guard mode == .liveview, !isBusy else { append("EXP5: needs liveview + idle"); return }
        isBusy = true
        Task {
            defer { self.isBusy = false }
            self.append("EXP5: handing priority back to the camera, then BLE release")
            await Task.detached { [weak self] in
                guard let self else { return }
                do { try self.ptp.setProp16(0xD207, 1, readTimeout: 3); self.ptp.onLog?("EXP5: 0xD207 = 1 (Camera priority) ok") }
                catch { self.ptp.onLog?("EXP5: 0xD207 = 1 refused — \(error.localizedDescription)") }
                do { try self.ptp.setProp16(0xD38C, 0, readTimeout: 3); self.ptp.onLog?("EXP5: 0xD38C = 0 (PC Mode off) ok") }
                catch { self.ptp.onLog?("EXP5: 0xD38C = 0 refused — \(error.localizedDescription)") }
            }.value
            try? await Task.sleep(nanoseconds: 800_000_000)
            let before = self.settings[0xD229]
            do { try await self.ble.fireShutter() }
            catch { self.append("EXP5: BLE release failed — \(error.localizedDescription)") }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            switch (before, self.settings[0xD229]) {
            case let (b?, a?) where a < b:
                self.append("EXP5: ✅ FILE WRITTEN (\(b)→\(a)) — PC priority was blocking the release. Keep ownership OFF.")
            case let (b?, a?):
                self.append("EXP5: ❌ still no file (D229 \(b)→\(a)) — priority is not the blocker; the body ignores the BLE release while the XApp Wi-Fi session is open.")
            default:
                self.append("EXP5: verdict unavailable — D229 not seen")
            }
        }
    }

    /// EXP6 — does the camera take a picture at all while this Wi-Fi
    /// session is open? Pure control experiment, no wire traffic: it
    /// watches 0xD229 for 20 s so the user can press the camera's OWN
    /// shutter button. If the physical button also fails to decrement
    /// D229, the blocker is the wireless session itself and no remote
    /// path (PTP or BLE) can win; if it works, the body is shootable and
    /// only our trigger is wrong.
    func expPhysicalShutterWatch() {
        guard mode == .liveview else { append("EXP6: needs liveview"); return }
        let before = settings[0xD229]
        append("EXP6: press the camera's OWN shutter button now — watching D229 (\(before.map(String.init) ?? "?")) for 20 s")
        Task {
            for i in 1...20 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if let b = before, let a = self.settings[0xD229], a < b {
                    self.append("EXP6: ✅ physical shutter WORKS during the Wi-Fi session (\(b)→\(a) after \(i)s) — the body is shootable, our trigger is the problem")
                    return
                }
            }
            self.append("EXP6: ❌ no frame in 20 s. If you did press the button, the camera refuses to shoot while this wireless session is open — that is a camera-side lockout, not a protocol bug.")
        }
    }

    /// EXP7 — is 0xD17C the writable AF point? The blob advertises it rw
    /// (dt=6, range form), events carry values like 0x04030705 whose low
    /// bytes track the AF box, and the first-party namespace calls it the
    /// AF frame coordinate. If a write moves the box on the camera screen,
    /// we gain a second AF-point path with read-back — something 0xD395
    /// (write-only string) cannot give us.
    func expWriteAFPoint(col: Int, row: Int) {
        guard mode == .liveview, !isBusy else { append("EXP7: needs liveview + idle"); return }
        Task {
            let line = await Task.detached { [weak self] () -> String in
                guard let self else { return "session gone" }
                guard let cur = (try? self.ptp.getProp(0xD17C, readTimeout: 2)).flatMap({ d -> UInt32? in
                    d.count >= 4 ? d.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian : nil
                }) else { return "0xD17C unreadable" }
                let target = (cur & 0xFFFF_0000) | UInt32(UInt16(clamping: col) ) | (UInt32(UInt16(clamping: row)) << 8)
                var le = target.littleEndian
                do {
                    try self.ptp.setProp(0xD17C, payload: Data(bytes: &le, count: 4), readTimeout: 3)
                } catch { return String(format: "write 0x%08X refused — %@", target, error.localizedDescription) }
                Thread.sleep(forTimeInterval: 1.5)
                let after = (try? self.ptp.getProp(0xD17C, readTimeout: 2)).flatMap({ d -> UInt32? in
                    d.count >= 4 ? d.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian : nil
                })
                return String(format: "0xD17C 0x%08X → wrote 0x%08X → now %@ — check whether the AF box moved on the CAMERA screen",
                              cur, target, after.map { String(format: "0x%08X", $0) } ?? "unreadable")
            }.value
            self.append("EXP7: \(line)")
        }
    }

    /// Per-prop verdicts measured on THIS body over wireless XApp. Keyed
    /// notes surface in the tile picker and dim the tile. Evidence: the
    /// camera's own 0x902B prop set (11 props only), empty read-backs,
    /// event-stream reverts, and the physical controls the official
    /// manual documents.
    /// Measured facts that the capability model cannot express by itself.
    /// NOTE: physical dial / selector positions are deliberately NOT cited
    /// here. Attributing reverts to dial positions was wrong — the user
    /// reproduced the same behaviour independently of every physical
    /// control, and the 0x902B evidence explains it better: a property the
    /// camera does not currently advertise is ACKed and dropped, and a
    /// value outside a property's own enum is dropped too.
    static let xappPropNote: [UInt16: String] = [
        0x5015: UserCopy.noteSharpnessRefused,
        0xD01B: UserCopy.noteLiveviewZoom,
    ]

    /// The live capability verdict for a tile, derived from what the
    /// camera is advertising right now rather than from a fixed table.
    func capabilityNote(for code: UInt16) -> String? {
        if let measured = Self.xappPropNote[code] { return measured }
        guard !advertised.isEmpty else { return nil }
        guard let rec = advertised[code] else {
            // For the two exposure controls the camera swaps between, say
            // exactly why rather than the generic line.
            if code == 0x5007 || code == 0x5010, let why = exposureProgramNote {
                return why + UserCopy.noteExposureProgramSuffix
            }
            return UserCopy.noteNotOffered
        }
        if rec.getSet != 1 { return UserCopy.noteReadOnly }
        if rec.allowed.count == 1 { return UserCopy.noteSingleValue }
        return nil
    }

    /// Instant AF — the AF-push that works while the body is in MF mode.
    /// XSDK_RELEASE_INSTANTAF = 0xA000, release = N_INSTANTAF 0x0010
    /// (XAPI.H:289/298; gphoto's AFDriveManual uses the same 0xA000).
    /// Momentary: fire, let AF settle via 0xD209, release.
    func instantAF() {
        guard mode == .liveview, !isBusy else { append("instantAF: not in liveview or busy"); return }
        append("instantAF: firing 0xA000 (MF-mode AF push)")
        Task {
            let err = await Task.detached { [weak self] () -> String? in
                guard let self else { return "session gone" }
                do {
                    try self.ptp.cameraAction(0xA000)
                    // Poll AF status until it leaves "operating" (max 3 s).
                    let deadline = Date().addingTimeInterval(3)
                    while Date() < deadline {
                        if let d = try? self.ptp.getProp(0xD209, readTimeout: 1), d.count >= 2 {
                            let s = d.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }.littleEndian
                            if s != 1 { break }
                        }
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                    try self.ptp.cameraAction(0x0010)
                    return nil
                } catch { return error.localizedDescription }
            }.value
            if let err { self.append("instantAF: FAILED — \(err)") }
            else { self.append("instantAF: done — check 0xD209 events for lock (2) vs fail (3)") }
        }
    }

    /// Reset the 2.5× centre-crop pan back to the middle.
    func resetZoomPan() {
        zoomPanX = 0; zoomPanY = 0
        append("overlay: zoom pan reset to centre")
    }

    /// Screenshot the current liveview with every current tile value burned
    /// in as an overlay. Handy for reference frames where you want to see
    /// the settings baked into the image itself.
    func screenshotWithBurnIn() {
        guard let base = liveviewImage,
              let cg = base.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            append("screenshot: no frame"); return
        }
        // Draw base + overlay text via CoreGraphics.
        let w = cg.width, h = cg.height
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            append("screenshot: ctx failed"); return
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        // Bottom-left settings ribbon.
        let ribbon = CGRect(x: 0, y: 0, width: w, height: 44)
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.55))
        ctx.fill(ribbon)
        let iso = FujiPropertyValues.label(code: 0xD02A, value: settings[0xD02A] ?? 0) ?? "—"
        let shut = FujiPropertyValues.label(code: 0x500D, value: settings[0x500D] ?? 0) ?? "—"
        let f = FujiPropertyValues.label(code: 0x5007, value: settings[0x5007] ?? 400) ?? "—"
        let film = FujiPropertyValues.label(code: 0xD001, value: settings[0xD001] ?? 1) ?? "—"
        let wb = FujiPropertyValues.label(code: 0x5005, value: settings[0x5005] ?? 2) ?? "—"
        let text = "ISO \(iso)   \(shut)   \(f)   \(film)   \(wb)"
        let ns = NSAttributedString(string: text, attributes: [
            .foregroundColor: NSColor.white,
            .font: NSFont.monospacedSystemFont(ofSize: 20, weight: .semibold),
        ])
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ns.draw(at: CGPoint(x: 16, y: 12))
        NSGraphicsContext.restoreGraphicsState()
        guard let out = ctx.makeImage(),
              let tiff = NSImage(cgImage: out, size: NSSize(width: w, height: h)).tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.92]) else {
            append("screenshot: encode failed"); return
        }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)
            .first!.appendingPathComponent("liveview_burn_\(stamp).jpg")
        do {
            try jpeg.write(to: url)
            append("screenshot: burned metadata → \(url.path) (\(jpeg.count) B)")
        } catch {
            append("screenshot: write failed — \(error.localizedDescription)")
        }
    }

    /// Release a held BLE half-press.
    func cancelHalfPress() {
        guard mode == .liveview else { return }
        append("halfpress: BLE release")
        afHolding = false
        serialBLE("halfpress") { [weak self] in try await self?.ble.releaseShutter() }
    }

    /// Screenshots the current liveview NSImage to ~/Downloads. Client-side
    /// only — this is whatever the preview stream is showing, not a real
    /// shutter capture. Useful for quick reference frames.
    func screenshotLiveview() {
        guard let img = liveviewImage,
              let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg,
                                            properties: [.compressionFactor: 0.92]) else {
            append("screenshot: no frame available")
            return
        }
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let url = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)
            .first!.appendingPathComponent("liveview_\(stamp).jpg")
        do {
            try jpeg.write(to: url)
            append("screenshot: saved \(url.path) (\(jpeg.count) B)")
        } catch {
            append("screenshot: write failed — \(error.localizedDescription)")
        }
    }

    /// Freeze the current frame for A/B compare. Call again with nil to
    /// clear (or via the "Unfreeze" button).
    func toggleFreeze() {
        if frozenFrame != nil {
            frozenFrame = nil
            append("compare: unfroze")
        } else {
            frozenFrame = liveviewImage
            append("compare: froze current frame for A/B compare")
        }
    }

    /// Focus stacking — fire N shots, each with a small MF drive between
    /// them, so the user can composite later in Photoshop / Helicon.
    func focusStack(count: Int, stepPerShot: Int16 = 20) {
        guard mode == .liveview, !isBusy else {
            append("fstack: refused — not in liveview or busy"); return
        }
        append("fstack: \(count) shots, MF step \(stepPerShot) per shot (0xD171)")
        Task {
            for i in 1...count {
                self.append("fstack: \(i)/\(count) — shoot")
                let key = self.pendingShots
                self.shutter()
                for _ in 0..<50 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    if self.pendingShots > key { break }
                }
                if i < count {
                    self.append("fstack: MF drive +\(stepPerShot)")
                    self.mfDrive(stepPerShot)
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
            }
            self.append("fstack: complete (\(count) shots)")
        }
    }

    /// Save every currently-known tile value as a named snapshot so the
    /// user can restore it later.
    func saveSnapshot() {
        savedSnapshot = settings
        append("snapshot: saved \(settings.count) property values")
    }
    func applySnapshot() {
        guard let snap = savedSnapshot else {
            append("snapshot: nothing saved"); return
        }
        append("snapshot: applying \(snap.count) props")
        Task {
            for (code, value) in snap {
                if Self.wirelessUnwritable.contains(code) { continue }
                if let dt = self.dataTypes[code] {
                    self.writeSetting(code, value: value, dataType: dt)
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
            self.append("snapshot: applied")
        }
    }

    /// Wipe the in-memory log. Doesn't touch the persisted file — the
    /// user can still recover it from ~/Library/Logs/FujiWireless/session.log.
    func clearLog() {
        log.removeAll()
        append("log: cleared")
    }

    /// Time formatter for log line prefix. HH:MM:SS.mmm — millisecond
    /// resolution is essential for spotting where a mode-switch stalls or
    /// how long the camera holds a response.
    private static let logTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// `fileOnly` entries skip the on-screen log (which is capped at 400
    /// lines) and go straight to the session file — used for the wire
    /// trace, which logs EVERY transaction including the 1 Hz keepalive.
    func append(_ line: String, fileOnly: Bool = false) {
        // Prefix every entry with a wall-clock timestamp — earlier logs
        // had no time axis so ordering / hangs weren't diagnosable.
        let stamped = "[\(Session.logTimeFormatter.string(from: Date()))] \(line)"
        if !fileOnly {
            log.append(stamped)
            if log.count > 400 { log.removeFirst(log.count - 400) }
        }
        writeToLogFile(stamped)
    }
}

// MARK: - View

/// Identifiable wrapper around a UInt32 handle so `sheet(item:)` can key on it.
struct HandleID: Identifiable, Equatable {
    let handle: UInt32
    var id: UInt32 { handle }
}

/// Displays a pre-decoded NSImage. Session decodes JPEG (and applies false
/// color) off the main actor; this view just paints — no per-frame work on
/// the render thread.
struct LiveviewImage: View {
    let image: NSImage?
    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.medium)
                    .aspectRatio(contentMode: .fit)
            } else {
                Color.black
            }
        }
    }

    static let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    static let falseColorLUT: CIImage = FalseColor.gradientLUT()

    /// Decodes JPEG bytes to NSImage. If `falseColor`, applies the CIColorMap
    /// LUT before rasterising. Runs off the main actor.
    static func decode(_ bytes: Data, falseColor: Bool) -> NSImage? {
        guard let ci = CIImage(data: bytes) else { return NSImage(data: bytes) }
        let processed: CIImage
        if falseColor {
            let mono = ci.applyingFilter("CIColorControls",
                                         parameters: ["inputSaturation": 0.0])
            processed = mono.applyingFilter("CIColorMap",
                                            parameters: ["inputGradientImage": falseColorLUT])
        } else {
            processed = ci
        }
        guard let cg = ciContext.createCGImage(processed, from: processed.extent)
        else { return NSImage(data: bytes) }
        return NSImage(cgImage: cg, size: processed.extent.size)
    }
}

/// False-color LUT builder. Canonical exposure-zone palette (Blackmagic /
/// Atomos-style, values as % IRE): 0–2 purple, 3–19 blue, 20–42 teal,
/// 43–52 dark green, 53–77 grayscale (skin tones), 78–84 pink, 85–92
/// yellow, 93–99 orange, 100 red-clip.
enum FalseColor {
    struct Stop { let luma: Double; let rgb: (Double, Double, Double) }
    static let stops: [Stop] = [
        .init(luma: 0.00, rgb: (0.30, 0.00, 0.50)),   // purple
        .init(luma: 0.03, rgb: (0.00, 0.15, 0.75)),   // deep blue
        .init(luma: 0.20, rgb: (0.00, 0.55, 0.55)),   // teal
        .init(luma: 0.43, rgb: (0.15, 0.45, 0.15)),   // dark green (18% grey lower)
        .init(luma: 0.53, rgb: (0.50, 0.50, 0.50)),   // grey (skin low)
        .init(luma: 0.65, rgb: (0.70, 0.70, 0.70)),   // grey (skin mid)
        .init(luma: 0.77, rgb: (0.90, 0.90, 0.90)),   // grey (skin high)
        .init(luma: 0.78, rgb: (0.95, 0.55, 0.75)),   // pink
        .init(luma: 0.85, rgb: (0.95, 0.95, 0.15)),   // yellow
        .init(luma: 0.93, rgb: (0.98, 0.55, 0.10)),   // orange
        .init(luma: 1.00, rgb: (1.00, 0.05, 0.05)),   // red clip
    ]

    /// Builds a 256-pixel-wide 1-pixel-tall gradient CIImage — that's the
    /// input CIColorMap expects. Interpolates linearly between stops.
    static func gradientLUT() -> CIImage {
        let width = 256
        var bytes = [UInt8](repeating: 0, count: width * 4)
        for i in 0..<width {
            let x = Double(i) / Double(width - 1)
            let (r, g, b) = sample(x)
            bytes[i * 4 + 0] = UInt8((max(0.0, min(1.0, r))) * 255)
            bytes[i * 4 + 1] = UInt8((max(0.0, min(1.0, g))) * 255)
            bytes[i * 4 + 2] = UInt8((max(0.0, min(1.0, b))) * 255)
            bytes[i * 4 + 3] = 255
        }
        let data = Data(bytes)
        return CIImage(bitmapData: data,
                       bytesPerRow: width * 4,
                       size: CGSize(width: width, height: 1),
                       format: .RGBA8,
                       colorSpace: CGColorSpaceCreateDeviceRGB())
    }

    private static func sample(_ x: Double) -> (Double, Double, Double) {
        for i in 0..<(stops.count - 1) {
            let a = stops[i], b = stops[i + 1]
            if x >= a.luma && x <= b.luma {
                let t = (x - a.luma) / (b.luma - a.luma)
                return (a.rgb.0 + (b.rgb.0 - a.rgb.0) * t,
                        a.rgb.1 + (b.rgb.1 - a.rgb.1) * t,
                        a.rgb.2 + (b.rgb.2 - a.rgb.2) * t)
            }
        }
        return stops.last!.rgb
    }
}

/// Blackmagic-style tile bar under the liveview preview. Two-line tiles
/// (small caps label + bold value), dark background, tap to open a picker
/// for writable named properties or a read-only display for numeric ones.
struct LiveControls: View {
    @ObservedObject var session: Session

    /// Top row — the exposure triangle + focus/WB + focus assist.
    private let expoRow: [(code: UInt16, label: String)] = [
        (0xD02A, "ISO"),
        (0x500D, "SHUT"),
        (0x5007, "F"),
        (0x5010, "EV"),
        (0xD007, "DR"),        // Dynamic range 100/200/400/AUTO
        (0xD02E, "DR PRI"),    // DR priority off/weak/strong/auto
        // AE lock is NOT a property: 0xD213 writes ACK empty and do
        // nothing (measured). It is a Release cameraaction — see the
        // AE-L / AF-L buttons in bottomButtons.
        (0x500A, "FOCUS"),
        (0xD020, "FACE"),      // Face detection basic on/off
        (0xD026, "ASSIST"),
        (0xD01B, "LV ZOOM"),
        (0x5005, "WB"),
        (0xD017, "TEMP"),
        (0xD00B, "WB R-Cy"),
        (0xD00C, "WB B-Ye"),
    ]
    /// Bottom row — creative / image-processing. FilmSim first.
    /// Grain / Shadow / NR are marked with ⚠︎ suffix — writes over wireless
    /// XApp are silently rejected by GFX100RF firmware (only USB RAWCONV
    /// mode packing them into a D185 profile blob commits). See
    /// find-all-fuji-features workflow, BUG 1.
    private let lookRow: [(code: UInt16, label: String)] = [
        (0xD001, "FILM SIM"),
        (0xD023, "GRAIN ⚠︎"),
        (0xD029, "CHROME ⚠︎"),  // SDK calls 0xD029 "Shadowing"; frames record it as Colour Chrome Effect
        (0xD030, "CHR BLUE"),
        (0xD189, "SKIN"),
        (0xD01C, "NR ⚠︎"),
        (0xD032, "CLARITY"),
        (0xD008, "COLOR"),
        (0xD320, "HL"),
        (0xD321, "SHD"),
        (0x5015, "SHARP"),
        (0xD018, "QUALITY"),
        (0xD201, "DRIVE"),
        (0xD241, "ASPECT ⓘ"),   // GFX100RF: physical dial wins — must be at "C"
        (0xD322, "LONG NR"),  // LongExposureNR toggle
        (0xD025, "AF GRID"),  // Focus point density 91/117/325/425
        (0xD323, "DMF"),      // Full-time MF override
        (0xD35F, "UNIT"),     // Focus scale unit m vs ft
        (0xD207, "AF PRI"),   // Priority mode AF vs release
    ]

    var body: some View {
        VStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(expoRow, id: \.code) { p in
                        PropTile(session: session, code: p.code, label: p.label)
                    }
                }
                .padding(.horizontal, 4)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(lookRow, id: \.code) { p in
                        PropTile(session: session, code: p.code, label: p.label)
                    }
                }
                .padding(.horizontal, 4)
            }
        }
        .padding(.vertical, 4)
        .background(Color.black)
    }
}

/// One property tile. Always shows label + current value, and is a Button
/// that toggles a popover with the allowed-values list from the camera's
/// GetDevicePropDesc (0x1014). If we don't have an allowed list, the popover
/// says so. If we have a list but no current value yet, the value shows "—".
struct PropTile: View {
    @ObservedObject var session: Session
    let code: UInt16
    let label: String
    @State private var showPicker = false

    private var current: Int64? { session.settings[code] }
    /// Preferred lookup order: descriptor-reported dataType (session
    /// populated from GetPropDesc) → hardcoded SDK type table (catches
    /// signed props whose descriptor comes back empty on GFX100RF, e.g.
    /// Clarity/Colour/HL/SHD/Sharp/WB shifts — all INT16 not UINT16) →
    /// UINT16 default. Getting sign wrong turns a valid −5 into a rejected
    /// 65531 write.
    private var dataType: UInt16 {
        if let dt = session.dataTypes[code] { return dt }
        if let sdk = fujiSDKPropertyTypes[code] { return sdk }
        if let wire = FujiHelpers.wireDataTypeFallback[code] { return wire }
        return 4
    }

    /// The picker's value list. Order of preference:
    /// 1. Descriptor's enum form from the camera (when count > 1).
    /// 2. Our hardcoded enum table for named props (FilmSim, WB, etc.) —
    ///    the camera returns an enum with only the current value on GFX100RF
    ///    XApp, but the menu-visible list is well-known and lives in
    ///    FujiPropertyValues.
    /// 3. A generated range for scalar props with a known scale (Clarity
    ///    -5..5 in tens = -50..50 step 10, WB shift -9..9, etc.).
    private var allowed: [Int64] {
        // CAMERA FIRST. The 0x902B set is the camera stating what it will
        // accept right now, and an off-enum write is dropped by design —
        // overriding it with an invented ladder is what broke aperture.
        let fromCamera = session.legalValues(for: code)
        if !fromCamera.isEmpty { return FujiPropertyValues.sortedForDisplay(code: code, values: fromCamera) }
        // Fallbacks below apply only when the camera advertises nothing
        // for this property.
        if code == 0xD017 { return FujiHelpers.kelvinLadder }
        if code == 0xD320 || code == 0xD321 { return FujiHelpers.toneLadder }
        if code == 0x5015 || code == 0xD008 { return FujiHelpers.sharpColorLadder }
        if code == 0x5007 { return FujiHelpers.fnumberLadder }
        switch FujiPropertyValues.presentation(for: code) {
        case .named(let table):
            // Meaning order (magnification, strength, size), never the SDK
            // wire-code order the keys happen to sort into.
            return FujiPropertyValues.displayOrder(for: code) ?? table.keys.sorted()
        case .divided(let by):
            // e.g. Clarity displays -5..5 but wire values are -50..50 in 10s.
            let range: [Int64] = stride(from: -5, through: 5, by: 1).map { Int64($0) * by }
            return range
        case .scale:
            // WB shift ±9, EV comp ±5 — one-unit steps.
            return stride(from: -9, through: 9, by: 1).map { Int64($0) }
        case .iso:
            // Camera's descriptor only echoes the current value (allowed=1
            // observed live) — that left the ISO picker with NOTHING to
            // choose, which is why "ISO can't be changed". Full ladder.
            return FujiHelpers.isoLadder
        case .shutter:
            return FujiHelpers.shutterLadder
        case .ev1000:
            return FujiHelpers.evLadder
        default:
            return session.allowedValues[code] ?? []
        }
    }

    private var displayValue: String {
        if let v = current {
            if let s = FujiPropertyValues.label(code: code, value: v) { return s }
            return "\(v)"
        }
        // SHUT tile: 0x500D never answers on GFX100RF XApp, but the event
        // stream pushes 0xD240 — the LIVE metered shutter. Observed:
        // 0x8000EA60 = auto flag (bit 31) + 60000 µs ≈ 1/17 s. Mask the
        // flag, decode with the same microsecond formatter, tag "A".
        if code == 0x500D, let metered = session.settings[0xD240] {
            let u = UInt32(truncatingIfNeeded: metered)
            let auto = (u & 0x8000_0000) != 0
            let base = Int64(u & 0x7FFF_FFFF)
            if base > 0 {
                let s = FujiPropertyValues.label(code: 0x500D, value: base) ?? "\(base)"
                return auto ? "\(s) A" : s
            }
        }
        return "—"
    }

    /// Verdict for this prop measured on the real body, if any — dims the
    /// tile and heads the picker so dead controls stop looking live.
    private var propNote: String? { session.capabilityNote(for: code) }

    var body: some View {
        let dimmed = propNote != nil
        Button {
            if !allowed.isEmpty { showPicker = true }
        } label: {
            VStack(alignment: .center, spacing: 2) {
                Text(label)
                    .font(.system(size: 9, weight: .bold))
                    .kerning(0.5)
                    .foregroundStyle(allowed.isEmpty ? Color.white.opacity(0.35) : Color.white.opacity(0.6))
                Text(displayValue)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(allowed.isEmpty ? Color.white.opacity(0.7) : Color.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.55)
            }
            .frame(width: 84)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.white.opacity(allowed.isEmpty ? 0.05 : 0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.white.opacity(0.15), lineWidth: 1)
            )
            .overlay(alignment: .topTrailing) {
                // A write the camera answered with nothing: not painted,
                // flagged until an event or 0x902B settles it.
                if session.unverifiedWrites[code] != nil {
                    Text("?")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Color.orange)
                        .padding(3)
                        .help(UserCopy.helpUnverifiedBadge)
                }
            }
            .opacity(dimmed ? 0.45 : 1.0)
        }
        .buttonStyle(.plain)
        .disabled(session.isBusy || allowed.isEmpty)
        .help(propNote ?? "")
        .popover(isPresented: $showPicker, arrowEdge: .bottom) {
            if code == 0x500D {
                // Shutter has NO absolute write path on this body — the
                // popover is a stepper driving the 0x902C opcode instead
                // of a ladder that would 0x201C on every tap.
                StepperPopover(
                    title: UserCopy.shutterStepTitle,
                    note: UserCopy.shutterStepNote,
                    downLabel: "▼ slower", upLabel: "▲ faster",
                    onStep: { session.shutterStep(faster: $0) })
            } else if code == 0x5007 {
                // Aperture: absolute writes work ONLY with the ring at C
                // (measured: at any other position the camera restores the
                // ring value ~1 s later). Offer the step opcode as well —
                // same family as the shutter stepper that works.
                StepperPopover(
                    title: UserCopy.apertureStepTitle,
                    note: UserCopy.apertureStepNote,
                    downLabel: "▼ wider", upLabel: "▲ smaller",
                    onStep: { session.apertureStep(smaller: $0) },
                    ladder: (allowed: allowed, code: code, current: current, dataType: dataType,
                             onPick: { v in
                                 session.writeSetting(code, value: v, dataType: dataType)
                                 showPicker = false
                             }))
            } else if code == 0x5010 {
                // EV: property writes ACK then revert even with the dial at
                // C (measured), so the stepper is the only candidate.
                StepperPopover(
                    title: UserCopy.evStepTitle,
                    note: UserCopy.evStepNote,
                    downLabel: "▼ −1/3", upLabel: "▲ +1/3",
                    onStep: { session.evStep(up: $0) })
            } else {
                PropTilePicker(code: code, label: label,
                               allowed: allowed, current: current,
                               dataType: dataType,
                               note: propNote,
                               onPick: { value in
                                   session.writeSetting(code, value: value, dataType: dataType)
                                   showPicker = false
                               })
            }
        }
    }
}

/// Stepper popover for the SHUT tile. Absolute 0x500D writes are refused
/// wholesale by the GFX100RF over XApp; the live path is the relative
/// 0x902C step opcode (dial at T required — at A the value reads "… A"
/// and steps are ignored). Every press logs D240 before → after.
struct StepperPopover: View {
    let title: String
    let note: String
    let downLabel: String
    let upLabel: String
    let onStep: (Bool) -> Void          // true = up / faster
    /// Optional absolute-value list shown under the stepper (aperture keeps
    /// its ladder because absolute writes DO stick with the ring at C).
    var ladder: (allowed: [Int64], code: UInt16, current: Int64?, dataType: UInt16, onPick: (Int64) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
            Text(note)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button(downLabel) { onStep(false) }
                Button(upLabel) { onStep(true) }
            }
            Text("Each press logs the value before → after in the session log.")
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
            if let l = ladder, !l.allowed.isEmpty {
                Divider()
                Text("or set directly")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(l.allowed, id: \.self) { v in
                            Button { l.onPick(v) } label: {
                                HStack {
                                    Text(FujiPropertyValues.label(code: l.code, value: v) ?? "\(v)")
                                        .font(.system(size: 12, design: .monospaced))
                                    Spacer()
                                    if v == l.current {
                                        Image(systemName: "checkmark").font(.system(size: 10))
                                    }
                                }
                                .contentShape(Rectangle())
                                .padding(.vertical, 3)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 160)
            }
        }
        .padding(12)
        .frame(width: 280)
    }
}

/// Popover contents shown when a tile is tapped. Renders each allowed value
/// through the same FujiPropertyValues.label formatter the tile uses, so the
/// dropdown reads the same units as the tile face (f/4.0, 1/125, +1/3 EV).
struct PropTilePicker: View {
    let code: UInt16
    let label: String
    let allowed: [Int64]
    let current: Int64?
    let dataType: UInt16
    var note: String? = nil
    let onPick: (Int64) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 4)
            if let note {
                Text("⚠︎ \(note)")
                    .font(.system(size: 9))
                    .foregroundStyle(Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                    .frame(maxWidth: 220, alignment: .leading)
            }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(allowed, id: \.self) { v in
                        Button {
                            onPick(v)
                        } label: {
                            HStack {
                                Text(FujiPropertyValues.label(code: code, value: v) ?? "\(v)")
                                    .foregroundStyle(.primary)
                                Spacer()
                                if v == current {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 320)
        }
        .padding(.bottom, 6)
        // Popover content MUST have a definite width. Without it NSPopover
        // measured this view at 806 pt tall for any row count and centred
        // the content in it (empty top, list cut off at the bottom) —
        // reproduced in a harness: 806 pt → 391 pt (17 rows) / 155 pt (3
        // rows) with this one frame. StepperPopover already does the same.
        .frame(width: 240)
    }
}

/// One way of reaching the camera on the idle screen.
struct ConnectionCard: View {
    let symbol: String
    let title: String
    let detail: String
    let action: String
    let isDefault: Bool
    let run: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(isDefault ? Color.accentColor : Color.secondary)
                .frame(height: 26)
            Text(title).font(.system(size: 14, weight: .semibold))
            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if isDefault {
                Button(action, action: run).keyboardShortcut(.defaultAction).controlSize(.large)
            } else {
                Button(action, action: run).controlSize(.large)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
    }
}

/// One thumbnail tile in the gallery grid. Shows the JPEG if it has been
/// fetched, otherwise a placeholder with the handle in hex. Whole cell is
/// tappable to open the full-size preview; a corner checkbox toggles
/// multi-selection for batch download.
struct ThumbCell: View {
    let handle: UInt32
    let jpeg: Data?
    let isSelected: Bool
    let onTap: () -> Void
    let onToggle: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            Button(action: onTap) {
                ZStack {
                    Rectangle().fill(Color(.textBackgroundColor).opacity(0.35))
                    if let jpeg, let img = NSImage(data: jpeg) {
                        Image(nsImage: img)
                            .resizable()
                            .interpolation(.medium)
                            .aspectRatio(contentMode: .fit)
                    } else {
                        Text(String(format: "0x%08X", handle))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                .aspectRatio(1, contentMode: .fit)
                .cornerRadius(3)
            }
            .buttonStyle(.plain)
            Button(action: onToggle) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.white.opacity(0.85))
                    .background(Circle().fill(Color.black.opacity(0.5)))
            }
            .buttonStyle(.plain)
            .padding(4)
        }
    }
}

/// Full-screen preview sheet. Shows the downloaded JPEG plus a Save button
/// that lets the user drop the file wherever they want; while the download
/// is in flight, a spinner sits in the middle.
struct PreviewSheet: View {
    @ObservedObject var session: Session
    let handle: UInt32

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(String(format: "0x%08X", handle))
                    .font(.system(.caption, design: .monospaced))
                Spacer()
                if let jpeg = session.previewJPEG {
                    Button("Save…") { savePanel(jpeg: jpeg) }
                }
                Button("Close") { session.closePreview() }
            }
            .padding(10)
            Divider()
            ZStack {
                Color.black
                if let jpeg = session.previewJPEG, let img = NSImage(data: jpeg) {
                    Image(nsImage: img)
                        .resizable()
                        .interpolation(.medium)
                        .aspectRatio(contentMode: .fit)
                } else {
                    ProgressView("Downloading…").foregroundStyle(.white)
                }
            }
        }
        .frame(minWidth: 700, minHeight: 500)
    }

    private func savePanel(jpeg: Data) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = String(format: "fuji_%08X.jpg", handle)
        panel.allowedContentTypes = [.jpeg]
        if panel.runModal() == .OK, let url = panel.url {
            try? jpeg.write(to: url)
        }
    }
}

struct RootView: View {
    @Environment(\.openWindow) private var openWindow
    @StateObject private var session = Session()
    @State private var slot = 7
    @State private var filmSimulation = 20 // REALA ACE
    /// Which "raise Wi-Fi" opcode to send over BLE. Different values put the
    /// camera into different modes and open different ports; 0x0400 is what
    /// fuji-cli's wifi-connect defaults to and the one that has worked for the
    /// AP path. The picker is here for when a run refuses to connect and we
    /// need to sweep the other codes to find the mode this body expects.
    @State private var opcode: UInt16 = 0x0400

    var body: some View {
        ZStack {
            Group {
                if session.mode == .liveview, case .ready = session.phase {
                    controlColumn.padding(16)
                        // The liveview screen hides the session log, so a
                        // write's outcome shows up here for 3 s instead.
                        .overlay(alignment: .top) {
                            WriteNoticeBanner(session: session).padding(.top, 8)
                        }
                } else {
                    HSplitView {
                        controlColumn.frame(minWidth: 520).padding(16)
                        logColumn.padding(16)
                    }
                }
            }
            // ⌘K command palette — floats above everything else.
            if session.commandPaletteOpen {
                Color.black.opacity(0.35).ignoresSafeArea()
                    .onTapGesture { session.commandPaletteOpen = false }
                CommandPalette(session: session)
            }
            // Invisible button to catch ⌘K globally.
            Button("") { session.commandPaletteOpen.toggle() }
                .keyboardShortcut("k", modifiers: [.command])
                .opacity(0)
                .allowsHitTesting(false)
        }
        .sheet(item: Binding(
            get: { session.previewHandle.map { HandleID(handle: $0) } },
            set: { if $0 == nil { session.closePreview() } }
        )) { id in
            PreviewSheet(session: session, handle: id.handle)
        }
    }

    @ViewBuilder private var controlColumn: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Fuji Wireless").font(.title).bold()
            phaseLabel

            if case .ready = session.phase {
                Divider()
                Picker("Mode", selection: Binding(
                    get: { session.mode },
                    set: { session.switchMode($0) }
                )) {
                    ForEach(Session.CameraMode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(session.isBusy)
                if session.isBusy {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("working…").foregroundStyle(.secondary)
                    }
                } else {
                switch session.mode {
                case .gallery:
                    HStack {
                        Text(session.objectCount.map { "Objects: \($0)" } ?? "Objects: —")
                        Spacer()
                        Text("\(session.handles.count) handles · \(session.thumbs.count) thumbs · \(session.selected.count) selected")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("Refresh") { session.refreshGallery() }
                        Button("Fetch thumbs") { session.fetchGalleryThumbs() }
                            .disabled(session.handles.isEmpty)
                        Button("Stop thumbs") { session.stopFetchThumbs() }
                        Divider().frame(height: 16)
                        Button("Select all") { session.selected = Set(session.handles) }
                            .disabled(session.handles.isEmpty)
                        Button("Clear") { session.selected.removeAll() }
                            .disabled(session.selected.isEmpty)
                        Button("Download selected") { session.downloadSelected() }
                            .disabled(session.selected.isEmpty)
                        Button("Stop") { session.stopDownload() }
                            .disabled(session.downloadStatus == nil)
                    }
                    if let status = session.downloadStatus {
                        Text(status).font(.caption).foregroundStyle(.secondary)
                    }
                    if !session.handles.isEmpty {
                        ScrollView {
                            let columns = [GridItem(.adaptive(minimum: 90), spacing: 4)]
                            LazyVGrid(columns: columns, spacing: 4) {
                                ForEach(session.handles.prefix(60), id: \.self) { h in
                                    ThumbCell(
                                        handle: h,
                                        jpeg: session.thumbs[h],
                                        isSelected: session.selected.contains(h),
                                        onTap: { session.openPreview(h) },
                                        onToggle: {
                                            if session.selected.contains(h) {
                                                session.selected.remove(h)
                                            } else {
                                                session.selected.insert(h)
                                            }
                                        }
                                    )
                                }
                            }
                            .padding(2)
                        }
                        .frame(maxHeight: 320)
                    }
                case .liveview:
                    LiveviewCanvas(session: session)
                        .frame(maxHeight: .infinity)
                    LiveControls(session: session)
                }
                } // else (isBusy)
            }

            Spacer()
            HStack {
                switch session.phase {
                case .idle, .failed:
                    // 0x0400 is the XApp opcode and the only value that has
                    // ever worked. The wake / enumerate / opcode picker were
                    // diagnostic during protocol RE and no longer belong on
                    // the main UI.
                    HStack(alignment: .top, spacing: 12) {
                        ConnectionCard(symbol: "camera.aperture", title: "Wireless Tether",
                                       detail: "Full control and pictures sent to this Mac. Needs one shared network; an iPhone hotspot is enough.",
                                       action: "Open Tether…", isDefault: true) { openWindow(id: "tether") }
                        ConnectionCard(symbol: "dot.radiowaves.left.and.right", title: "Quick Remote",
                                       detail: "Bluetooth and the camera's own Wi-Fi. No setup, with liveview, shutter and the card gallery.",
                                       action: "Connect", isDefault: false) { session.connect(opcode: [0x04, 0x00]) }
                    }
                case .ready:
                    Button("Close") { session.close() }
                default:
                    Button("Cancel", role: .destructive) { session.cancel() }
                }
            }
        }
    }

    @ViewBuilder private var phaseLabel: some View {
        Group {
            phaseLabelBody
        }
        .textSelection(.enabled)
    }

    @ViewBuilder private var phaseLabelBody: some View {
        switch session.phase {
        case .idle:
            Label("Idle", systemImage: "wifi.slash").foregroundStyle(.secondary)
        case .searchingBluetooth:
            Label("Searching for the camera over Bluetooth…", systemImage: "dot.radiowaves.left.and.right")
        case .connectingBluetooth:
            Label("Handshaking over Bluetooth…", systemImage: "dot.radiowaves.left.and.right")
        case .wakingWiFi:
            Label("Waking the camera's Wi-Fi…", systemImage: "wifi.exclamationmark")
        case .joiningNetwork(let ssid):
            Label("Joining \(ssid)…", systemImage: "wifi")
        case .openingSession:
            Label("Opening the PTP session…", systemImage: "arrow.right.arrow.left")
        case .ready(let name):
            Label("\(name) — session open", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }

    @State private var logFilter: String = ""

    @ViewBuilder private var logColumn: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Log").font(.headline)
                TextField("filter…", text: $logFilter)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 160)
                if !logFilter.isEmpty {
                    Button("×") { logFilter = "" }.buttonStyle(.borderless)
                }
                Spacer()
                if case .ready = session.phase {
                    Button("Dump 902B") { session.dumpDeviceInfo() }
                        .buttonStyle(.borderless)
                        .help("Log 0x902B GetDeviceInfo raw bytes + getProp for every code seen via events")
                }
                Button("File") { NSWorkspace.shared.open(Session.sessionLogFileURL) }
                    .buttonStyle(.borderless)
                    .help("Open the full session log — includes the wire trace (every transaction with sent/received hex) that the on-screen log omits")
                if !session.log.isEmpty {
                    Button("Copy") {
                        let filtered = filteredLog.joined(separator: "\n")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(filtered, forType: .string)
                    }.buttonStyle(.borderless)
                    Button("Clear") { session.clearLog() }
                        .buttonStyle(.borderless)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    if session.log.isEmpty {
                        Text("nothing logged yet").foregroundStyle(.secondary)
                    } else if filteredLog.isEmpty {
                        Text("no log lines match '\(logFilter)'").foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(filteredLog.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color(.textBackgroundColor).opacity(0.5))
        }
    }

    private var filteredLog: [String] {
        guard !logFilter.isEmpty else { return session.log }
        let needle = logFilter.lowercased()
        return session.log.filter { $0.lowercased().contains(needle) }
    }
}

/// Single-frame drop-oldest mailbox between the liveview reader and
/// publisher. Any unread frame is silently overwritten by the next one —
/// the point is that the SwiftUI publisher never falls behind wire speed
/// and never introduces back-pressure onto the camera's TCP window.
///
/// `take()` BLOCKS until a frame is available or `close()` is called, via a
/// DispatchSemaphore. That's the important detail — an earlier version had
/// the publisher sleep 66 ms between takes, which added a hard 66 ms of
/// staleness to every frame even though the reader was already sitting
/// with one ready. Now the publisher wakes the moment a frame lands and
/// renders it immediately.
///
/// `@unchecked Sendable` because thread safety is enforced by the internal
/// NSLock + semaphore, not the compiler. Data is a value type; the copy the
/// publisher gets from `take()` is independent of what the reader does next.
final class LiveviewSlot: @unchecked Sendable {
    private let lock = NSLock()
    private let sem = DispatchSemaphore(value: 0)
    private var latest: Data?
    private var _closed = false

    var closed: Bool {
        lock.lock(); defer { lock.unlock() }
        return _closed
    }

    func put(_ jpeg: Data) {
        lock.lock()
        let wasEmpty = (latest == nil)
        latest = jpeg
        lock.unlock()
        // Only signal on empty→full transition so we don't grow the
        // semaphore count past 1 (we're a single-slot, not a queue).
        if wasEmpty { sem.signal() }
    }

    /// Blocks until a frame is available or `close()` is called.
    /// Returns nil once the slot has been closed.
    func take() -> Data? {
        while true {
            lock.lock()
            if _closed { lock.unlock(); return nil }
            if let j = latest { latest = nil; lock.unlock(); return j }
            lock.unlock()
            sem.wait()
        }
    }

    /// Wakes any blocked `take()` so the publisher task can exit cleanly.
    func close() {
        lock.lock(); _closed = true; lock.unlock()
        sem.signal()
    }
}

// MARK: - Client-side liveview overlays

/// Small square button in the top-right overlay bar. Yellow when active,
/// white when off; capsule background so it stays legible over any frame.
struct OverlayToggle: View {
    let title: String
    let on: Bool
    let action: () -> Void
    init(_ title: String, on: Bool, action: @escaping () -> Void) {
        self.title = title; self.on = on; self.action = action
    }
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(on ? Color.yellow : Color.white)
                .frame(width: 38, height: 22)
                .background(Capsule().fill(Color.black.opacity(0.55)))
        }
        .buttonStyle(.plain)
    }
}

/// Rule-of-thirds — 2 vertical + 2 horizontal lines, dividing the frame in
/// thirds. This is what the camera body shows on its own LCD when Grid ON.
struct RuleOfThirdsOverlay: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            Path { p in
                p.move(to: CGPoint(x: w / 3, y: 0)); p.addLine(to: CGPoint(x: w / 3, y: h))
                p.move(to: CGPoint(x: 2 * w / 3, y: 0)); p.addLine(to: CGPoint(x: 2 * w / 3, y: h))
                p.move(to: CGPoint(x: 0, y: h / 3)); p.addLine(to: CGPoint(x: w, y: h / 3))
                p.move(to: CGPoint(x: 0, y: 2 * h / 3)); p.addLine(to: CGPoint(x: w, y: 2 * h / 3))
            }
            .stroke(Color.white.opacity(0.35), lineWidth: 0.5)
        }
    }
}

/// Center crosshair — 24 px horizontal + 24 px vertical tick meeting at the
/// exact frame centre. Useful for precise centering.
struct CenterMarkerOverlay: View {
    var body: some View {
        GeometryReader { geo in
            let cx = geo.size.width / 2
            let cy = geo.size.height / 2
            Path { p in
                p.move(to: CGPoint(x: cx - 12, y: cy)); p.addLine(to: CGPoint(x: cx + 12, y: cy))
                p.move(to: CGPoint(x: cx, y: cy - 12)); p.addLine(to: CGPoint(x: cx, y: cy + 12))
            }
            .stroke(Color.yellow.opacity(0.8), lineWidth: 1)
        }
    }
}

/// Virtual level — draws a bar at frame centre that rotates with the
/// camera's roll and shifts vertically with pitch. `tilt` is the reading
/// polled from 0xD216 AccelerometerXYZ; when nil we fall back to a static
/// grey line so the tile still communicates "level indicator is on".
/// Green when within ±1° of horizontal, yellow otherwise.
struct LevelOverlay: View {
    let tilt: (roll: Double, pitch: Double)?
    var body: some View {
        GeometryReader { geo in
            let cx = geo.size.width / 2
            let cy = geo.size.height / 2
            let roll = tilt?.roll ?? 0
            let pitch = tilt?.pitch ?? 0
            let color: Color = tilt == nil ? Color.gray :
                (abs(roll) < 1 && abs(pitch) < 1 ? Color.green : Color.yellow)
            let pitchOffset = CGFloat(max(-30, min(30, pitch))) * 2   // 2 px / degree
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: cx - 120, y: cy)); p.addLine(to: CGPoint(x: cx + 120, y: cy))
                }
                .stroke(color.opacity(0.75), lineWidth: 2)
                .rotationEffect(.degrees(roll), anchor: .center)
                .offset(y: pitchOffset)
                if tilt != nil {
                    Text(String(format: "R %+.1f°  P %+.1f°", roll, pitch))
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(color)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(0.55)))
                        .offset(x: cx - 60, y: cy + 20)
                }
            }
        }
    }
}

/// Aspect ratio guide — semi-transparent letterbox bars showing what would
/// be cropped for common shooting aspect ratios. Preview aspect is the
/// camera's native (3:2 on the GFX100RF); we compute the crop rect for
/// each target ratio and dim the outside.
enum AspectGuide: String, CaseIterable {
    case off, r1x1, r4x3, r16x9, r235
    var label: String {
        switch self {
        case .off: return "no guide"
        case .r1x1: return "1:1"
        case .r4x3: return "4:3"
        case .r16x9: return "16:9"
        case .r235: return "2.35:1 cinema"
        }
    }
    var short: String {
        switch self {
        case .off: return "ASP"
        case .r1x1: return "1:1"
        case .r4x3: return "4:3"
        case .r16x9: return "16:9"
        case .r235: return "2.35"
        }
    }
    var ratio: Double? {
        switch self {
        case .off: return nil
        case .r1x1: return 1
        case .r4x3: return 4.0 / 3.0
        case .r16x9: return 16.0 / 9.0
        case .r235: return 2.35
        }
    }
}

struct AspectGuideOverlay: View {
    let guide: AspectGuide
    var body: some View {
        GeometryReader { geo in
            if let target = guide.ratio {
                let w = geo.size.width, h = geo.size.height
                let frameRatio = w / h
                if target > Double(frameRatio) {
                    // Target wider than frame — letterbox top/bottom.
                    let cropH = w / CGFloat(target)
                    let bar = (h - cropH) / 2
                    Rectangle().fill(Color.black.opacity(0.6))
                        .frame(width: w, height: bar).position(x: w/2, y: bar/2)
                    Rectangle().fill(Color.black.opacity(0.6))
                        .frame(width: w, height: bar).position(x: w/2, y: h - bar/2)
                } else {
                    // Target taller/squarer — pillarbox left/right.
                    let cropW = h * CGFloat(target)
                    let bar = (w - cropW) / 2
                    Rectangle().fill(Color.black.opacity(0.6))
                        .frame(width: bar, height: h).position(x: bar/2, y: h/2)
                    Rectangle().fill(Color.black.opacity(0.6))
                        .frame(width: bar, height: h).position(x: w - bar/2, y: h/2)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// Processed liveview — routes the raw NSImage through Core Image filters
/// for zebra (over-exposure warning), focus peaking (edge highlight), and
/// centre-crop 2.5× zoom. Cheap because it operates on the already-decoded
/// preview NSImage (640×480), not the raw sensor.
struct ProcessedLiveview: View {
    @ObservedObject var session: Session

    var body: some View {
        let base = session.liveviewImage
        let processed: NSImage? = {
            guard let base else { return nil }
            var img: NSImage = base
            if session.overlayZebra || session.overlayPeaking || session.overlayShadowZebra || session.isolateChannel != 0 {
                if let p = ProcessedLiveview.applyEffects(img,
                                                          zebra: session.overlayZebra,
                                                          shadowZebra: session.overlayShadowZebra,
                                                          peaking: session.overlayPeaking,
                                                          isolate: session.isolateChannel) {
                    img = p
                }
            }
            if session.zoom100,
               let cropped = ProcessedLiveview.centerCrop(img,
                                                          factor: 2.5,
                                                          panX: session.zoomPanX,
                                                          panY: session.zoomPanY) {
                img = cropped
            }
            return img
        }()
        // A/B split OR onion skin OR plain preview. Onion wins if both
        // frozen + onion are on, because a split already shows both frames.
        if session.overlayOnionSkin, let frozen = session.frozenFrame, let live = processed {
            ZStack {
                LiveviewImage(image: live)
                LiveviewImage(image: frozen).opacity(0.45)
            }
        } else if let frozen = session.frozenFrame, let live = processed {
            HStack(spacing: 0) {
                LiveviewImage(image: frozen).frame(maxWidth: .infinity)
                Rectangle().fill(Color.yellow).frame(width: 1)
                LiveviewImage(image: live).frame(maxWidth: .infinity)
            }
        } else {
            LiveviewImage(image: processed)
        }
    }

    /// Applies zebra + shadow-zebra + peaking via Core Image.
    /// * `zebra`  → orange over pixels with luminance > 0.92 (clip highlight)
    /// * `shadowZebra` → blue over pixels with luminance < 0.05 (clip shadow)
    /// * `peaking` → cyan on edges (in-focus highlight)
    /// All three composite over the original.
    static func applyEffects(_ nsimg: NSImage, zebra: Bool, shadowZebra: Bool = false, peaking: Bool, isolate: Int = 0) -> NSImage? {
        guard let cg = nsimg.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        var ci = CIImage(cgImage: cg)
        // Channel isolate — zero out the other two channels. Not a colour
        // conversion, just a look at what one channel contributes.
        if isolate == 1 {
            ci = ci.applyingFilter("CIColorMatrix", parameters: [
                "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
        } else if isolate == 2 {
            ci = ci.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
        } else if isolate == 3 {
            ci = ci.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
        }
        if zebra {
            // Any pixel above the threshold → orange. Keep the rest untouched.
            let mask = ci.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
                "inputGVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
                "inputBVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ]).applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.92])
            let orange = CIImage(color: CIColor(red: 1, green: 0.55, blue: 0)).cropped(to: ci.extent)
            ci = orange.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: ci,
                kCIInputMaskImageKey: mask,
            ])
        }
        if shadowZebra {
            let mask = ci.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
                "inputGVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
                "inputBVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
            // Invert so dark pixels become bright in mask, then threshold.
            let inverted = mask.applyingFilter("CIColorInvert")
                .applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.95])
            let blue = CIImage(color: CIColor(red: 0.1, green: 0.4, blue: 1)).cropped(to: ci.extent)
            ci = blue.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: ci,
                kCIInputMaskImageKey: inverted,
            ])
        }
        if peaking {
            let edges = ci.applyingFilter("CIEdges", parameters: ["inputIntensity": 8.0])
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0.333, y: 0.333, z: 0.333, w: 0),
                    "inputGVector": CIVector(x: 0.333, y: 0.333, z: 0.333, w: 0),
                    "inputBVector": CIVector(x: 0.333, y: 0.333, z: 0.333, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                    "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                ])
                .applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.45])
            let cyan = CIImage(color: CIColor(red: 0.2, green: 1, blue: 1)).cropped(to: ci.extent)
            let highlight = cyan.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: ci.extent),
                kCIInputMaskImageKey: edges,
            ])
            ci = highlight.applyingFilter("CISourceOverCompositing", parameters: [
                kCIInputBackgroundImageKey: ci,
            ])
        }
        let ctx = CIContext(options: nil)
        guard let out = ctx.createCGImage(ci, from: ci.extent) else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: out.width, height: out.height))
    }

    /// Crop for real focus-check zoom, with optional pan (-1..+1 in each
    /// axis, 0 = centered). panX +1 slides the crop all the way to the
    /// right edge; panY +1 all the way to the bottom.
    static func centerCrop(_ nsimg: NSImage, factor: Double, panX: Double = 0, panY: Double = 0) -> NSImage? {
        guard let cg = nsimg.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        // Pixel math extracted to FujiHelpers.centerCropRect for unit tests.
        let r = FujiHelpers.centerCropRect(w: cg.width, h: cg.height,
                                           factor: factor, panX: panX, panY: panY)
        guard let out = cg.cropping(to: CGRect(x: r.x, y: r.y, width: r.w, height: r.h)) else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: out.width, height: out.height))
    }
}

/// Live RGB histogram computed from the current preview frame. Downscales
/// the NSImage to 128×… before scanning so the count loop stays cheap
/// enough to run every publish tick without hurting the video framerate.
struct HistogramOverlay: View {
    let image: NSImage?
    var body: some View {
        Canvas { ctx, size in
            guard let bins = Self.compute(image) else { return }
            let maxCount = max(bins.r.max() ?? 1,
                               bins.g.max() ?? 1,
                               bins.b.max() ?? 1)
            let w = size.width / 256
            let h = size.height
            let bg = Path(CGRect(origin: .zero, size: size))
            ctx.fill(bg, with: .color(Color.black.opacity(0.55)))
            for (values, color) in [(bins.r, Color.red),
                                    (bins.g, Color.green),
                                    (bins.b, Color.blue)] {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: h))
                for i in 0..<256 {
                    let x = CGFloat(i) * w
                    let y = h - (CGFloat(values[i]) / CGFloat(maxCount)) * h
                    path.addLine(to: CGPoint(x: x, y: y))
                }
                path.addLine(to: CGPoint(x: size.width, y: h))
                path.closeSubpath()
                ctx.fill(path, with: .color(color.opacity(0.55)))
            }
        }
        .cornerRadius(4)
    }

    /// Downsample to ~128 px on the long edge, then count each 8-bit
    /// channel value into a 256-bin per channel. That's ~16k pixels — a few
    /// hundred microseconds on Apple Silicon, well under one frame time.
    static func compute(_ nsimg: NSImage?) -> (r: [Int], g: [Int], b: [Int])? {
        guard let nsimg,
              let src = nsimg.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let targetW = min(128, src.width)
        let targetH = max(1, Int(Double(src.height) * Double(targetW) / Double(src.width)))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil,
                                  width: targetW, height: targetH,
                                  bitsPerComponent: 8,
                                  bytesPerRow: targetW * 4,
                                  space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(src, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        guard let buf = ctx.data else { return nil }
        let ptr = buf.assumingMemoryBound(to: UInt8.self)
        var r = [Int](repeating: 0, count: 256)
        var g = [Int](repeating: 0, count: 256)
        var b = [Int](repeating: 0, count: 256)
        let n = targetW * targetH * 4
        var i = 0
        while i < n {
            r[Int(ptr[i])] &+= 1
            g[Int(ptr[i + 1])] &+= 1
            b[Int(ptr[i + 2])] &+= 1
            i += 4
        }
        return (r, g, b)
    }
}

/// Top-left overlay in liveview — camera-state readouts (battery, remaining
/// shots, movie time remaining). Each field logs its state via the tile
/// values in Session.settings; formatting comes from FujiPropertyValues.
struct StatusHUD: View {
    @ObservedObject var session: Session
    var body: some View {
        HStack(spacing: 8) {
            HUDPill(label: "BAT",
                    value: session.batteryPercent.map { "\($0)%" } ?? (fmt(0xD242) ?? "—"),
                    tint: batteryTint())
            HUDPill(label: "SHOTS",
                    value: fmt(0xD229) ?? "—",
                    tint: .white)
            if session.settings[0xD22A] != nil {
                HUDPill(label: "MOV",
                        value: fmt(0xD22A) ?? "—",
                        tint: .white)
            }
            HUDPill(label: "AF", value: afLabel(), tint: afTint())
            // Focus position readout — raw D171 (INT16 position) or D17D
            // (UINT32 focus length / subject distance) if the camera reports
            // it. Both come from the descriptor seed / MF drive read-back.
            if let pos = session.settings[0xD171] {
                HUDPill(label: "FPOS", value: "\(pos)", tint: .white)
            }
            if let dist = session.settings[0xD17D] {
                HUDPill(label: "DIST", value: "\(dist)", tint: .white)
            }
        }
    }
    private func afLabel() -> String {
        FujiHelpers.afStatusLabel(session.afStatus)   // SDK enum mapping
    }
    private func afTint() -> Color {
        switch session.afStatus {
        case 2: return .green
        case 3: return .red
        case 1: return .yellow
        default: return .white
        }
    }
    private func fmt(_ code: UInt16) -> String? {
        guard let v = session.settings[code] else { return nil }
        return FujiPropertyValues.label(code: code, value: v) ?? "\(v)"
    }
    private func batteryTint() -> Color {
        if let p = session.batteryPercent {
            if p <= 15 { return .red }
            if p <= 30 { return .yellow }
            return .white
        }
        return .white
    }
}

/// Three-second banner for the last write outcome on the liveview screen.
struct WriteNoticeBanner: View {
    @ObservedObject var session: Session
    @State private var shownAt: Date?

    private func color(_ tone: NoticeTone) -> Color {
        switch tone {
        case .ok: return Color.green.opacity(0.85)
        case .info: return Color.gray.opacity(0.85)
        case .warn: return Color.orange.opacity(0.9)
        case .error: return Color.red.opacity(0.9)
        }
    }

    var body: some View {
        Group {
            if let o = session.lastWriteOutcome, shownAt == o.at {
                Text(Notice.message(code: o.code, outcome: o.outcome))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Capsule().fill(color(Notice.classify(o.outcome))))
                    .transition(.opacity)
            }
        }
        .onChange(of: session.lastWriteOutcome?.at) { at in
            shownAt = at
            guard let at else { return }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if shownAt == at { shownAt = nil }
            }
        }
    }
}

struct HUDPill: View {
    let label: String
    let value: String
    let tint: Color
    var body: some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(tint.opacity(0.6))
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Capsule().fill(Color.black.opacity(0.55)))
    }
}

/// The whole liveview presentation: preview + overlays + toolbars + shutter
/// button + REC button + MF drive buttons. Pulled out so the main ContentView
/// switch stays readable.
struct LiveviewCanvas: View {
    @ObservedObject var session: Session
    // Captured at gesture start so panX/Y move by (start - drag) instead
    // of accumulating unbounded each onChanged callback.
    @State private var panStartX: Double = 0
    @State private var panStartY: Double = 0
    @GestureState private var isDragging: Bool = false
    var body: some View {
        VStack(spacing: 0) {
            videoStack
            toolbarStrip
        }
    }

    private var videoStack: some View {
        GeometryReader { proxy in
            // The frame is aspect-FIT inside this area (LiveviewImage uses
            // .fit), so the displayed image occupies a letterboxed subrect.
            // Taps and the AF box/grid must all map through THIS rect —
            // using raw view fractions put the yellow box off by the full
            // bar width.
            let imgSize = session.liveviewImage?.size ?? NSSize(width: 640, height: 480)
            let fitT = FujiHelpers.fitRect(imageW: Double(imgSize.width), imageH: Double(imgSize.height),
                                           containerW: Double(proxy.size.width), containerH: Double(proxy.size.height))
            let fit = CGRect(x: fitT.x, y: fitT.y, width: fitT.w, height: fitT.h)
            ZStack {
                // Preview: tap-to-focus. Tap coordinates go through
                // session.tapFocus which maps to Fuji grid (h, v) and writes
                // 0xD395 FocusArea4. See the log for what grid cell landed.
                // The .frame pins this view to the FULL proxy size so the
                // tap gesture's local coordinates share the ZStack's space
                // (aspectRatio(.fit) otherwise shrinks the view to the
                // fitted image, giving taps a different origin than the
                // overlays — the first letterbox fix double-corrected and
                // silently swallowed every tap through the 0...1 guard).
                ProcessedLiveview(session: session)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        let xf = Double((location.x - fit.minX) / fit.width)
                        let yf = Double((location.y - fit.minY) / fit.height)
                        guard (0.0...1.0).contains(xf), (0.0...1.0).contains(yf) else { return }
                        session.tapFocus(atViewFraction: xf, yf)
                    }
                    // Drag = pan the 2.5× centre-crop when zoomed. No-op
                    // when not zoomed so tap-focus still fires cleanly.
                    .gesture(DragGesture(minimumDistance: 5)
                        .updating($isDragging) { _, s, _ in s = true }
                        .onChanged { g in
                            guard session.zoom100 else { return }
                            if !isDragging {
                                panStartX = session.zoomPanX
                                panStartY = session.zoomPanY
                            }
                            let dx = Double(g.translation.width / proxy.size.width) * 2
                            let dy = Double(g.translation.height / proxy.size.height) * 2
                            session.zoomPanX = max(-1, min(1, panStartX - dx))
                            session.zoomPanY = max(-1, min(1, panStartY - dy))
                        })
                    // Mouse-wheel scroll = MF drive. Down = far, up = near.
                    // Signed line count, scaled to give ~50-unit steps per
                    // notch on a standard scroll wheel.
                    .onContinuousHover { _ in }  // ensure the modifier below has a target
                    .background(
                        ScrollListener { deltaY in
                            guard session.mode == .liveview else { return }
                            let step = Int16(max(-300, min(300, Int(deltaY * 20))))
                            if step != 0 { session.mfDrive(step) }
                        }
                    )
                // Client-side visualisation overlays.
                if session.overlayGrid { RuleOfThirdsOverlay() }
                if session.overlayCenter { CenterMarkerOverlay() }
                if session.overlayLevel { LevelOverlay(tilt: session.tiltDegrees) }
                if session.overlayAFGrid { AFGridOverlay(imageRect: fit) }
                AspectGuideOverlay(guide: session.aspectGuide)
                if let box = session.afPoint {
                    AFBoxOverlay(point: box, size: Int(session.afBoxSize), imageRect: fit)
                }
                if session.overlayHist {
                    VStack { Spacer()
                        HistogramOverlay(image: session.liveviewImage)
                            .frame(height: 60).padding(8)
                    }
                }
                if session.overlayWaveform {
                    VStack { Spacer()
                        WaveformOverlay(image: session.liveviewImage)
                            .frame(height: 80).padding(8)
                    }
                }
                if session.overlayVectorscope {
                    VStack { Spacer()
                        HStack { Spacer()
                            VectorscopeOverlay(image: session.liveviewImage)
                                .frame(width: 140, height: 140).padding(8)
                        }
                    }
                }
                // Self-timer big countdown, center of frame.
                if session.selfTimerSeconds > 0 {
                    Text("\(session.selfTimerSeconds)")
                        .font(.system(size: 120, weight: .black, design: .rounded))
                        .foregroundStyle(Color.yellow)
                        .shadow(color: .black.opacity(0.7), radius: 8)
                }
                // Last-shot review popup, top-right corner. Dismiss on tap.
                if let jpeg = session.lastShotPreview, let img = NSImage(data: jpeg) {
                    VStack {
                        HStack {
                            Spacer()
                            Button(action: { session.lastShotPreview = nil }) {
                                ZStack(alignment: .topTrailing) {
                                    Image(nsImage: img)
                                        .resizable()
                                        .aspectRatio(contentMode: .fit)
                                        .frame(maxWidth: 320, maxHeight: 240)
                                        .cornerRadius(6)
                                    Text("✕")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundStyle(.white)
                                        .padding(4)
                                        .background(Circle().fill(Color.black.opacity(0.6)))
                                        .padding(4)
                                }
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.4), lineWidth: 1))
                                .shadow(radius: 6)
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer()
                    }
                    .padding(64)  // clear the FC toolbar column
                }
                // Status HUD — top-left.
                VStack { HStack { StatusHUD(session: session); Spacer() }; Spacer() }
                    .padding(8)
                // REC indicator — top-center when recording.
                if session.recordingMovie {
                    VStack { RecordingIndicator(); Spacer() }
                }
                // Shutter + REC + MF buttons — kept as bottom overlay per
                // user request. The overlay toolbar used to live on the
                // right column inside this ZStack and blocked the video;
                // it's been moved out below (see toolbarStrip).
                VStack { Spacer(); bottomButtons.padding(.bottom, 16) }
            }
        }
        .background(Color.black)
    }

    /// Overlay-toggle strip — moved OUT of the video overlay so FC/PEAK/etc
    /// don't cover a column of pixels down the right side. Horizontal
    /// scroll accommodates the ~20 toggles without wrapping into rows.
    private var toolbarStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) { overlayToolbar }
                .padding(.horizontal, 4)
        }
        .frame(height: 30)
        .background(Color.black)
    }

    private var overlayToolbar: some View {
        // Built in ToolbarLayout order: view aids, then focus/exposure
        // analysis, then settings and files, with a divider between groups.
        HStack(spacing: 4) {
            ForEach(Array(ToolbarLayout.groups.enumerated()), id: \.offset) { gi, group in
                if gi > 0 { Divider().frame(height: 18).overlay(Color.white.opacity(0.25)) }
                ForEach(group.items, id: \.self) { item in toolbarControl(item) }
            }
        }
    }

    private func capsuleLabel(_ text: String, active: Bool, width: CGFloat = 38) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(active ? Color.yellow : Color.white)
            .frame(width: width, height: 22)
            .background(Capsule().fill(Color.black.opacity(0.55)))
    }

    @ViewBuilder private func toolbarControl(_ item: LiveToolbarItem) -> some View {
        let label = ToolbarLayout.label(item)
        switch item {
        case .zoomCrop:
            OverlayToggle(label, on: session.zoom100) {
                session.zoom100.toggle()
                session.append("overlay: zoom → \(session.zoom100 ? "2.5× centre crop" : "fit")")
            }
            if session.zoom100 && (session.zoomPanX != 0 || session.zoomPanY != 0) {
                Button(action: { session.resetZoomPan() }) {
                    Text("⌖").font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 38, height: 22).background(Capsule().fill(Color.black.opacity(0.55)))
                }.buttonStyle(.plain).help("Reset zoom pan to centre")
            }
        case .aspectGuide:
            Menu {
                ForEach(AspectGuide.allCases, id: \.self) { g in
                    Button(g.label) {
                        session.aspectGuide = g
                        session.append("overlay: aspect guide → \(g.label)")
                    }
                }
            } label: {
                capsuleLabel(session.aspectGuide == .off ? label : session.aspectGuide.short, active: session.aspectGuide != .off)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .help("Aspect guide")
        case .grid:
            OverlayToggle(label, on: session.overlayGrid) {
                session.overlayGrid.toggle()
                session.append("overlay: grid → \(session.overlayGrid ? "on" : "off")")
            }
        case .center:
            OverlayToggle(label, on: session.overlayCenter) {
                session.overlayCenter.toggle()
                session.append("overlay: center → \(session.overlayCenter ? "on" : "off")")
            }
        case .level:
            OverlayToggle(label, on: session.overlayLevel) {
                session.overlayLevel.toggle()
                session.append("overlay: level → \(session.overlayLevel ? "on" : "off") (tilt=\(session.tiltDegrees.map { String(format: "roll %.1f°, pitch %.1f°", $0.roll, $0.pitch) } ?? "not read yet"))")
            }
        case .afGrid:
            OverlayToggle(label, on: session.overlayAFGrid) {
                session.overlayAFGrid.toggle()
                session.append("overlay: AF grid → \(session.overlayAFGrid ? "on" : "off")")
            }
        case .afBoxSize:
            Button {
                let next = (session.afBoxSize % 5) + 1
                session.afBoxSize = next
                session.append("focus: AF box size → \(next)")
            } label: {
                capsuleLabel("\(label)\(session.afBoxSize)", active: false)
            }.buttonStyle(.plain).help("AF box size (1 small … 5 large)")
        case .freeze:
            OverlayToggle(label, on: session.frozenFrame != nil) { session.toggleFreeze() }
        case .onion:
            OverlayToggle(label, on: session.overlayOnionSkin) {
                session.overlayOnionSkin.toggle()
                session.append("overlay: onion skin → \(session.overlayOnionSkin ? "on (needs FREEZE)" : "off")")
            }
        case .peaking:
            OverlayToggle(label, on: session.overlayPeaking) {
                session.overlayPeaking.toggle()
                session.append("overlay: focus peaking → \(session.overlayPeaking ? "on" : "off")")
            }
        case .falseColor:
            OverlayToggle(label, on: session.falseColor) {
                session.falseColor.toggle()
                session.append("overlay: false color → \(session.falseColor ? "on" : "off")")
            }
        case .zebra:
            OverlayToggle(label, on: session.overlayZebra) {
                session.overlayZebra.toggle()
                session.append("overlay: zebra → \(session.overlayZebra ? "on" : "off")")
            }
        case .shadowZebra:
            OverlayToggle(label, on: session.overlayShadowZebra) {
                session.overlayShadowZebra.toggle()
                session.append("overlay: shadow zebra → \(session.overlayShadowZebra ? "on" : "off")")
            }
        case .histogram:
            OverlayToggle(label, on: session.overlayHist) {
                session.overlayHist.toggle()
                session.append("overlay: histogram → \(session.overlayHist ? "on" : "off")")
            }
        case .waveform:
            OverlayToggle(label, on: session.overlayWaveform) {
                session.overlayWaveform.toggle()
                session.append("overlay: waveform → \(session.overlayWaveform ? "on" : "off")")
            }
        case .vectorscope:
            OverlayToggle(label, on: session.overlayVectorscope) {
                session.overlayVectorscope.toggle()
                session.append("overlay: vectorscope → \(session.overlayVectorscope ? "on" : "off")")
            }
        case .rgbIsolate:
            Button {
                session.isolateChannel = (session.isolateChannel + 1) % 4
                let name = ["off", "R only", "G only", "B only"][session.isolateChannel]
                session.append("overlay: isolate channel → \(name)")
            } label: {
                capsuleLabel(label + " " + ["OFF", "R", "G", "B"][session.isolateChannel], active: session.isolateChannel != 0, width: 56)
            }.buttonStyle(.plain).help("Show one RGB channel only")
        case .undo:
            Button(action: { session.undoLastWrite() }) {
                capsuleLabel(label, active: false, width: 56)
            }.buttonStyle(.plain).help("Undo last property write (⌘Z)")
                .keyboardShortcut("z", modifiers: [.command])
        case .snapshot:
            Menu {
                Button("Save current values") { session.saveSnapshot() }
                Button(session.savedSnapshot == nil ? "No saved snapshot" : "Apply saved snapshot") {
                    session.applySnapshot()
                }.disabled(session.savedSnapshot == nil)
                Divider()
                Button("Export preset .json to Downloads…") { session.exportPreset() }
                Button("Import preset .json…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.json]
                    panel.begin { resp in
                        if resp == .OK, let url = panel.url { session.importPresetFromFile(url) }
                    }
                }
            } label: {
                capsuleLabel(label, active: session.savedSnapshot != nil)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden)
            .help("Save, restore, export or import the current settings")
        case .screenshot:
            Button(action: { session.screenshotLiveview() }) {
                Text(label).font(.system(size: 12))
                    .frame(width: 38, height: 22).background(Capsule().fill(Color.black.opacity(0.55)))
            }.buttonStyle(.plain).help("Screenshot the current liveview frame → ~/Downloads")
        case .autoDownload:
            OverlayToggle(label, on: session.autoDownload) {
                session.autoDownload.toggle()
                session.append("overlay: auto-download → \(session.autoDownload ? "on (after each shutter)" : "off")")
            }
        }
    }

    /// Small capsule control used across the bottom bar. Every control
    /// carries a word rather than a bare arrow — the old bar had two
    /// identical red circles and unlabelled arrows.
    private func labelledButton(_ title: String, active: Bool, width: CGFloat,
                                action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .frame(width: width, height: 32)
                .background(Capsule().fill(active ? Color.yellow.opacity(0.9) : Color.black.opacity(0.55)))
                .foregroundStyle(active ? Color.black : Color.white)
        }
        .buttonStyle(.plain)
    }

    private var bottomButtons: some View {
        HStack(spacing: 18) {
            // MF near/far. 0xD171 is NOT in the camera's advertised
            // property set for this mode and its read-back is empty, so
            // whether these move the lens is unproven — each press logs
            // 0xD17C (which IS advertised and looks like lens/focus state)
            // before and after so the log answers it.
            // 0xD171 travel is ~22 000 pulses on a GFX body and the
            // smallest honoured step is about 3, so a "fine" nudge is tens
            // of pulses and a coarse one is hundreds. The coarse buttons
            // use the continuous-drive opcodes instead, which is what the
            // SDK itself uses for pulling focus.
            let fine: Int16 = 30

            labelledButton("AE-L", active: session.aeLocked, width: 44) { session.toggleAELock() }
                .help(UserCopy.helpAELock)
            labelledButton("AF-L", active: session.afLocked, width: 44) { session.toggleAFLock() }
                .help(UserCopy.helpAFLock)

            Divider().frame(height: 26).overlay(Color.white.opacity(0.2))

            let mfHelp = "Manual focus. 0xD171 is an absolute pulse position (read-add-write); the ◀◀/▶▶ buttons instead run the focus motor with 0xD1BA/0xD1BB, which is what Fujifilm's own SDK uses to pull focus. Each press logs the position before and after."
            Group {
                labelledButton("NEAR ◀◀", active: false, width: 62) { session.mfPulse(far: false) }
                labelledButton("◀", active: false, width: 34) { session.mfDrive(-fine) }
                labelledButton("▶", active: false, width: 34) { session.mfDrive(fine) }
                labelledButton("▶▶ FAR", active: false, width: 62) { session.mfPulse(far: true) }
            }
            .help(mfHelp)

            Divider().frame(height: 26).overlay(Color.white.opacity(0.2))

            // AF half-press — physical S1 over BLE, held until released.
            labelledButton(session.afHolding ? "AF ●" : "AF", active: session.afHolding, width: 46) {
                if session.afHolding { session.cancelHalfPress() } else { session.halfPressAF() }
            }
            .help("Half-press autofocus (BLE S1). Press again to release.")

            // STILLS — the big one, and the only round control.
            VStack(spacing: 2) {
                Button(action: { session.shutter() }) {
                    Circle()
                        .fill(session.isBusy ? Color.gray : Color.red)
                        .overlay(Circle().stroke(Color.white, lineWidth: 3))
                        .frame(width: 62, height: 62)
                        .shadow(radius: 4)
                }
                .buttonStyle(.plain).disabled(session.isBusy)
                .keyboardShortcut(.space, modifiers: [.command, .shift])
                Text("PHOTO")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.75))
            }
            .help("Take a still (⇧⌘Space) — BLE physical release")

            // MOVIE — square, different colour, always labelled, so it can
            // never be mistaken for the stills button again.
            VStack(spacing: 2) {
                Button(action: { session.toggleMovie() }) {
                    RoundedRectangle(cornerRadius: session.recordingMovie ? 4 : 10)
                        .fill(session.recordingMovie ? Color.red : Color(red: 0.35, green: 0.1, blue: 0.1))
                        .overlay(
                            RoundedRectangle(cornerRadius: session.recordingMovie ? 4 : 10)
                                .stroke(Color.white.opacity(0.9), lineWidth: 2))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain).disabled(session.isBusy)
                .keyboardShortcut("r", modifiers: [.command])
                Text(session.recordingMovie ? "STOP" : "MOVIE")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(session.recordingMovie ? .red : .white.opacity(0.75))
            }
            .help(UserCopy.helpMovie)

            // Burst / self-timer / interval / HDR / recipe menus.
            Menu {
                Section("Burst") {
                    Button("3 shots") { session.burst(count: 3) }
                    Button("5 shots") { session.burst(count: 5) }
                    Button("10 shots") { session.burst(count: 10) }
                }
                Section("Self-timer") {
                    Button("2 s") { session.selfTimer(seconds: 2) }
                    Button("5 s") { session.selfTimer(seconds: 5) }
                    Button("10 s") { session.selfTimer(seconds: 10) }
                }
                Section("Interval timer") {
                    if session.intervalActive {
                        Button("Stop interval (\(session.intervalShotsFired) fired)") {
                            session.stopInterval()
                        }
                    } else {
                        Button("Every 3 s × 20") { session.startInterval(everySeconds: 3, totalShots: 20) }
                        Button("Every 10 s × 60") { session.startInterval(everySeconds: 10, totalShots: 60) }
                        Button("Every 30 s × 120") { session.startInterval(everySeconds: 30, totalShots: 120) }
                        Button("Every 60 s × 60 (1 h)") { session.startInterval(everySeconds: 60, totalShots: 60) }
                    }
                }
                Section("HDR bracket") {
                    Button("±0.7 EV × 3") { session.hdrBracket(stops: 0.7) }
                    Button("±1.0 EV × 3") { session.hdrBracket(stops: 1.0) }
                    Button("±2.0 EV × 3") { session.hdrBracket(stops: 2.0) }
                }
                Section("Focus stack") {
                    Button("5 shots, step 20") { session.focusStack(count: 5, stepPerShot: 20) }
                    Button("9 shots, step 30") { session.focusStack(count: 9, stepPerShot: 30) }
                    Button("15 shots, step 50") { session.focusStack(count: 15, stepPerShot: 50) }
                }
                Section(UserCopy.bulbSectionTitle) {
                    Button("Bulb 5 s") { session.bulb(seconds: 5) }
                    Button("Bulb 15 s") { session.bulb(seconds: 15) }
                    Button("Bulb 30 s") { session.bulb(seconds: 30) }
                    Button("Bulb 60 s (1 m)") { session.bulb(seconds: 60) }
                    Button("Bulb 180 s (3 m)") { session.bulb(seconds: 180) }
                    Button("Bulb 600 s (10 m)") { session.bulb(seconds: 600) }
                }
                Section("Half-press S1") {
                    Button("AF trigger (hold)") { session.halfPressAF() }
                    Button("Cancel S1") { session.cancelHalfPress() }
                }
                Section("Continuous AF") {
                    Button("Start AF-C drive") { session.afDriveStart() }
                    Button("Stop AF-C drive") { session.afDriveStop() }
                    Button("Instant AF (MF-mode push)") { session.instantAF() }
                }
                Section("Screenshot") {
                    Button("Frame only (⌘S)") { session.screenshotLiveview() }
                        .keyboardShortcut("s", modifiers: [.command])
                    Button("Frame + burn-in settings (⌘⇧S)") { session.screenshotWithBurnIn() }
                        .keyboardShortcut("s", modifiers: [.command, .shift])
                }
                Section("Diagnostics") {
                    Button("Auto-test property writes") { session.autoTestWrites() }
                    Button("Dump 0x902B DeviceInfo") { session.dumpDeviceInfo() }
                    Button("PTP half-press probe (no picture)") { session.halfPressProbeRun() }
                    Button("AF point calibration (watch the camera)") { session.afPointCalibrate() }
                    Button("AF byte order: column high (default)") { session.afPointOrder = .colHigh }
                    Button("AF byte order: row high") { session.afPointOrder = .rowHigh }
                }
                Section("Recipes") {
                    ForEach(Session.recipes.keys.sorted(), id: \.self) { name in
                        Button(name) { session.applyRecipe(name) }
                    }
                }
            } label: {
                Text(session.intervalActive ? "INTVL •" : (session.selfTimerSeconds > 0 ? "\(session.selfTimerSeconds)s" : ToolbarLayout.label(.moreMenu)))
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(session.intervalActive || session.selfTimerSeconds > 0 ? .yellow : .white)
                    .frame(width: 56, height: 32)
                    .background(Capsule().fill(Color.black.opacity(0.55)))
            }.menuStyle(.borderlessButton).menuIndicator(.hidden)
            .help("Burst / self-timer / interval / HDR / recipes")

            // Manual sync — download pending shots now, regardless of
            // auto-download setting.
            Button(action: { session.syncNewShots() }) {
                Text(session.pendingShots > 0 ? "SYNC \(session.pendingShots)" : "SYNC")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(session.pendingShots > 0 ? .yellow : .white)
                    .frame(width: 68, height: 32)
                    .background(Capsule().fill(Color.black.opacity(0.55)))
            }.buttonStyle(.plain).help("Download every new SD-card object to ~/Downloads")

            // The auto-tester stays in MORE ▸ Diagnostics: it rewrites the
            // user's exposure and does not belong next to the shutter.
        }
    }
}

/// AF box overlay — draws a yellow rectangle at the current focus point
/// position. Fuji grid (h, v) ∈ -3..3 maps to a 7-wide × 7-tall coarse grid;
/// we project that back onto view space and pick a size proportional to
/// the `size` field (1..5).
struct AFBoxOverlay: View {
    /// 1-based (col, row) on a cols×rows point grid — the 0xD17C coordinates.
    let point: (col: Int, row: Int, cols: Int, rows: Int)
    let size: Int
    var color: Color = .yellow
    /// The aspect-fit rect of the displayed frame — NOT the whole view.
    /// Drawing against the whole view offset the box by the letterbox
    /// bar width ("yellow box lands nowhere near the click").
    let imageRect: CGRect
    var body: some View {
        let colWidth = imageRect.width / CGFloat(max(1, point.cols))
        let rowHeight = imageRect.height / CGFloat(max(1, point.rows))
        let cx = imageRect.minX + (CGFloat(point.col) - 0.5) * colWidth
        let cy = imageRect.minY + (CGFloat(point.row) - 0.5) * rowHeight
        // Box side scales with the image, not the window: size 1..5 →
        // roughly 1.5..4.5 grid cells.
        let side: CGFloat = colWidth * (0.75 + 0.75 * CGFloat(size))
        Rectangle()
            .stroke(color, lineWidth: 2)
            .frame(width: side, height: side)
            .position(x: cx, y: cy)
            .allowsHitTesting(false)
    }
}

/// Blinking red REC dot with "REC" text, top-center of the frame.
struct RecordingIndicator: View {
    @State private var blink = false
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(Color.red).frame(width: 10, height: 10)
                .opacity(blink ? 0.3 : 1.0)
                .animation(.easeInOut(duration: 0.5).repeatForever(), value: blink)
            Text("REC")
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(Capsule().fill(Color.black.opacity(0.65)))
        .onAppear { blink = true }
    }
}

/// 7×7 tap-zone grid overlay showing where a click will land in Fuji grid
/// coords. Cells are labeled with (h, v) so the user can predict what the
/// tap-focus will send. Non-interactive; the real tap goes to ProcessedLiveview.
struct AFGridOverlay: View {
    /// Aspect-fit rect of the displayed frame — grid lines cover the
    /// image, not the letterbox bars.
    let imageRect: CGRect
    var body: some View {
        let cellW = imageRect.width / 7, cellH = imageRect.height / 7
        Path { p in
            for i in 1...6 {
                let x = imageRect.minX + cellW * CGFloat(i)
                p.move(to: CGPoint(x: x, y: imageRect.minY))
                p.addLine(to: CGPoint(x: x, y: imageRect.maxY))
                let y = imageRect.minY + cellH * CGFloat(i)
                p.move(to: CGPoint(x: imageRect.minX, y: y))
                p.addLine(to: CGPoint(x: imageRect.maxX, y: y))
            }
        }
        .stroke(Color.white.opacity(0.15), lineWidth: 0.5)
        .allowsHitTesting(false)
    }
}

/// Waveform monitor — one vertical column per horizontal pixel bin, with
/// each pixel's luminance painted at its Y position in that column.
/// Downsamples the frame to 256 wide so the compute stays cheap.
struct WaveformOverlay: View {
    let image: NSImage?
    var body: some View {
        Canvas { ctx, size in
            guard let scan = Self.compute(image) else { return }
            ctx.fill(Path(CGRect(origin: .zero, size: size)),
                     with: .color(Color.black.opacity(0.55)))
            let cols = scan.count
            let colW = size.width / CGFloat(cols)
            for (x, column) in scan.enumerated() {
                let cx = CGFloat(x) * colW
                for (y, count) in column.enumerated() where count > 0 {
                    let cy = size.height - (CGFloat(y) / 256) * size.height
                    let intensity = min(1.0, Double(count) / 8.0)
                    var rect = Path()
                    rect.addRect(CGRect(x: cx, y: cy, width: colW, height: 1))
                    ctx.fill(rect, with: .color(Color.green.opacity(intensity)))
                }
            }
        }
        .cornerRadius(4)
    }
    /// For each column x, an array [256] of how many pixels at that column
    /// have luminance y. Downscale to 256×… before scanning.
    static func compute(_ nsimg: NSImage?) -> [[Int]]? {
        guard let nsimg,
              let src = nsimg.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let targetW = 256
        let targetH = max(1, Int(Double(src.height) * Double(targetW) / Double(src.width)))
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: targetW, height: targetH,
                                  bitsPerComponent: 8, bytesPerRow: targetW * 4,
                                  space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(src, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        guard let buf = ctx.data else { return nil }
        let ptr = buf.assumingMemoryBound(to: UInt8.self)
        var scan = [[Int]](repeating: [Int](repeating: 0, count: 256), count: targetW)
        for row in 0..<targetH {
            for col in 0..<targetW {
                let o = (row * targetW + col) * 4
                let y = (2126 * Int(ptr[o]) + 7152 * Int(ptr[o + 1]) + 722 * Int(ptr[o + 2])) / 10000
                scan[col][y] &+= 1
            }
        }
        return scan
    }
}

/// Bridges an AppKit scroll-wheel event into a SwiftUI callback. Used as a
/// background of the liveview so mouse-wheel scrolling drives MF focus.
/// Consumes the event only inside the liveview area; outside a normal
/// window scroll still works.
struct ScrollListener: NSViewRepresentable {
    let onScroll: (Double) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onScroll: onScroll) }
    func makeNSView(context: Context) -> NSView {
        let v = ScrollingView()
        v.coordinator = context.coordinator
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? ScrollingView)?.coordinator = context.coordinator
    }
    final class Coordinator {
        let onScroll: (Double) -> Void
        init(onScroll: @escaping (Double) -> Void) { self.onScroll = onScroll }
    }
    final class ScrollingView: NSView {
        weak var coordinator: Coordinator?
        override func scrollWheel(with event: NSEvent) {
            // Prefer scrollingDeltaY (which respects "natural scroll" +
            // trackpad momentum); fall back to deltaY for old mice.
            let dy = event.hasPreciseScrollingDeltas ? Double(event.scrollingDeltaY) : Double(event.deltaY)
            coordinator?.onScroll(dy)
        }
        override var acceptsFirstResponder: Bool { true }
    }
}

/// Vectorscope — U-V chroma scatter, standard broadcast-monitor layout.
/// Each pixel's Cb/Cr contributes a dot; density = green cloud. Center = grey.
/// Corners of the outer circle at ±0.5 are legal-broadcast targets.
struct VectorscopeOverlay: View {
    let image: NSImage?
    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(ellipseIn: CGRect(origin: .zero, size: size)),
                     with: .color(Color.black.opacity(0.65)))
            // Reference circle at 100% chroma.
            ctx.stroke(Path(ellipseIn: CGRect(x: size.width * 0.05,
                                              y: size.height * 0.05,
                                              width: size.width * 0.9,
                                              height: size.height * 0.9)),
                       with: .color(Color.white.opacity(0.25)),
                       lineWidth: 0.5)
            // Cross-hair.
            ctx.stroke(Path { p in
                p.move(to: CGPoint(x: size.width/2, y: 0))
                p.addLine(to: CGPoint(x: size.width/2, y: size.height))
                p.move(to: CGPoint(x: 0, y: size.height/2))
                p.addLine(to: CGPoint(x: size.width, y: size.height/2))
            }, with: .color(Color.white.opacity(0.15)), lineWidth: 0.5)
            guard let bins = Self.compute(image) else { return }
            let maxCount = bins.map { $0.max() ?? 1 }.max() ?? 1
            let cx = size.width / 2, cy = size.height / 2
            let radius = min(cx, cy) * 0.9
            for u in 0..<128 {
                for v in 0..<128 where bins[u][v] > 0 {
                    let fu = (Double(u) - 64) / 64.0     // -1..1
                    let fv = (Double(v) - 64) / 64.0
                    let x = cx + CGFloat(fu) * radius
                    let y = cy - CGFloat(fv) * radius
                    let intensity = min(1.0, Double(bins[u][v]) / (Double(maxCount) / 3))
                    var dot = Path()
                    dot.addRect(CGRect(x: x, y: y, width: 1.2, height: 1.2))
                    ctx.fill(dot, with: .color(Color.green.opacity(0.15 + intensity * 0.7)))
                }
            }
        }
        .clipShape(Circle())
    }
    /// 128×128 U-V bins from a downscaled frame.
    static func compute(_ nsimg: NSImage?) -> [[Int]]? {
        guard let nsimg,
              let src = nsimg.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let tw = 128
        let th = max(1, Int(Double(src.height) * Double(tw) / Double(src.width)))
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: tw, height: th,
                                  bitsPerComponent: 8, bytesPerRow: tw * 4,
                                  space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(src, in: CGRect(x: 0, y: 0, width: tw, height: th))
        guard let buf = ctx.data else { return nil }
        let ptr = buf.assumingMemoryBound(to: UInt8.self)
        var bins = [[Int]](repeating: [Int](repeating: 0, count: 128), count: 128)
        for row in 0..<th {
            for col in 0..<tw {
                let o = (row * tw + col) * 4
                let r = Double(ptr[o]) / 255, g = Double(ptr[o + 1]) / 255, b = Double(ptr[o + 2]) / 255
                // Rec.601 U-V.
                let u = (-0.147 * r - 0.289 * g + 0.436 * b + 0.5)
                let v = (0.615 * r - 0.515 * g - 0.100 * b + 0.5)
                let ui = max(0, min(127, Int(u * 128)))
                let vi = max(0, min(127, Int(v * 128)))
                bins[ui][vi] &+= 1
            }
        }
        return bins
    }
}

/// Command palette — ⌘K opens a Spotlight-style search over every session
/// action. Fuzzy-matches on the action label; enter fires the top match.
/// The action list is compiled here so a new function anywhere else in the
/// codebase can be surfaced with one line.
struct CommandPalette: View {
    @ObservedObject var session: Session
    @State private var query: String = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            TextField("Type a command…", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .padding(12)
                .focused($focused)
                .onSubmit { fireTop() }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(matches.prefix(12), id: \.title) { cmd in
                        Button {
                            session.append("palette: '\(cmd.title)'")
                            cmd.run()
                            session.commandPaletteOpen = false
                        } label: {
                            HStack {
                                Text(cmd.title)
                                Spacer()
                                Text(cmd.category).foregroundStyle(.secondary).font(.caption)
                            }
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if matches.isEmpty && !query.isEmpty {
                        Text("no matches").foregroundStyle(.secondary).padding(12)
                    }
                }
            }
            .frame(maxHeight: 340)
        }
        .frame(width: 440)
        .background(Color(nsColor: .windowBackgroundColor))
        .cornerRadius(10)
        .shadow(radius: 20)
        .onAppear { focused = true }
    }

    private struct Cmd { let title: String; let category: String; let run: () -> Void }
    private var commands: [Cmd] {
        var out: [Cmd] = [
            .init(title: "Shutter",  category: "Capture", run: { session.shutter() }),
            .init(title: "REC start/stop", category: "Capture", run: { session.toggleMovie() }),
            .init(title: "Burst 3",  category: "Capture", run: { session.burst(count: 3) }),
            .init(title: "Burst 5",  category: "Capture", run: { session.burst(count: 5) }),
            .init(title: "Burst 10", category: "Capture", run: { session.burst(count: 10) }),
            .init(title: "Self-timer 2s",  category: "Capture", run: { session.selfTimer(seconds: 2) }),
            .init(title: "Self-timer 5s",  category: "Capture", run: { session.selfTimer(seconds: 5) }),
            .init(title: "Self-timer 10s", category: "Capture", run: { session.selfTimer(seconds: 10) }),
            .init(title: "Bulb 5 s",  category: "Capture", run: { session.bulb(seconds: 5) }),
            .init(title: "Bulb 30 s", category: "Capture", run: { session.bulb(seconds: 30) }),
            .init(title: "Bulb 60 s", category: "Capture", run: { session.bulb(seconds: 60) }),
            .init(title: "Bulb 180 s (3 min)", category: "Capture", run: { session.bulb(seconds: 180) }),
            .init(title: "HDR bracket ±1.0 EV × 3", category: "Capture", run: { session.hdrBracket(stops: 1) }),
            .init(title: "HDR bracket ±2.0 EV × 3", category: "Capture", run: { session.hdrBracket(stops: 2) }),
            .init(title: "Focus stack 5 shots", category: "Capture", run: { session.focusStack(count: 5, stepPerShot: 20) }),
            .init(title: "Focus stack 9 shots", category: "Capture", run: { session.focusStack(count: 9, stepPerShot: 30) }),
            .init(title: "Interval 10 s × 60", category: "Capture", run: { session.startInterval(everySeconds: 10, totalShots: 60) }),
            .init(title: "Stop interval",     category: "Capture", run: { session.stopInterval() }),
            .init(title: "Sync new shots to Downloads", category: "Transfer", run: { session.syncNewShots() }),
            .init(title: "Screenshot liveview", category: "Transfer", run: { session.screenshotLiveview() }),
            .init(title: "Screenshot with settings burn-in", category: "Transfer", run: { session.screenshotWithBurnIn() }),
            .init(title: "Undo last property write", category: "Edit", run: { session.undoLastWrite() }),
            .init(title: "Save snapshot", category: "Edit", run: { session.saveSnapshot() }),
            .init(title: "Apply snapshot", category: "Edit", run: { session.applySnapshot() }),
            .init(title: "Export preset .json", category: "Edit", run: { session.exportPreset() }),
            .init(title: "Freeze frame (A/B)", category: "View", run: { session.toggleFreeze() }),
            .init(title: "Reset zoom pan", category: "View", run: { session.resetZoomPan() }),
            .init(title: "Dump 0x902B DeviceInfo", category: "Debug", run: { session.dumpDeviceInfo() }),
            .init(title: "Refresh camera capabilities (0x902B)", category: "Camera", run: { session.refreshCapabilities() }),
            .init(title: "Exposure program → 1 (put aperture on offer)", category: "Exposure", run: { session.setExposureProgram(1) }),
            .init(title: "Exposure program → 4 (put EV on offer)", category: "Exposure", run: { session.setExposureProgram(4) }),
            .init(title: "Instant AF (MF-mode push)", category: "Focus", run: { session.instantAF() }),
            .init(title: "Shutter via legacy D208 path (A/B vs bare)", category: "Debug", run: { session.shutterPTPProbe() }),
            .init(title: "Shutter via D208 S1→AF poll→shoot recipe (libgphoto2; unverified on RF)", category: "Debug", run: { session.shutterPTPProbe(recipe: .d208S1ThenShoot) }),
            .init(title: "Half-press over Wi-Fi (0x9026/0x9027, XApp path)", category: "Camera", run: { session.halfPressAFWiFi() }),
            .init(title: "Cancel capture (0x9030) — unwedge a stuck shutter", category: "Camera", run: { session.cancelCapture() }),
            .init(title: "EXP1: legacy DF01=5 remote fire", category: "Debug", run: { session.expLegacyRemoteFire() }),
            .init(title: "EXP2: 0x9026 S1-lock + bare 0x100E", category: "Debug", run: { session.expS1LockFire() }),
            .init(title: "EXP3: 0xD039 ReleaseEx arming path", category: "Debug", run: { session.expReleaseExFire() }),
            .init(title: "Shutter via BLE (alternative trigger)", category: "Capture", run: { session.shutterBLE() }),
            .init(title: "EXP7: write 0xD17C as AF point (col 7, row 5)", category: "Debug", run: { session.expWriteAFPoint(col: 7, row: 5) }),
            .init(title: "EXP7: write 0xD17C as AF point (col 3, row 3)", category: "Debug", run: { session.expWriteAFPoint(col: 3, row: 3) }),
            .init(title: "EXP5: release with camera priority (BLE)", category: "Debug", run: { session.expReleasePriorityTest() }),
            .init(title: "EXP6: watch D229 while YOU press the camera shutter", category: "Debug", run: { session.expPhysicalShutterWatch() }),
            .init(title: "Toggle PC-priority claim (0xD207)", category: "Debug", run: { session.claimOwnership.toggle() }),
            .init(title: "EXP4: Fuji's own shooting-capability test (0x1001)", category: "Debug", run: { session.expShootingCapabilityCheck() }),
            .init(title: "EV step ▲ (0x902E)", category: "Exposure", run: { session.evStep(up: true) }),
            .init(title: "EV step ▼ (0x902E)", category: "Exposure", run: { session.evStep(up: false) }),
            .init(title: "EXP: reconnect, WiFi selector 0x01", category: "Debug", run: { session.close(); session.connect(opcode: [0x01, 0x00]) }),
            .init(title: "EXP: reconnect, WiFi selector 0x02", category: "Debug", run: { session.close(); session.connect(opcode: [0x02, 0x00]) }),
            .init(title: "EXP: reconnect, WiFi selector 0x03", category: "Debug", run: { session.close(); session.connect(opcode: [0x03, 0x00]) }),
            .init(title: "EXP: reconnect, WiFi selector 0x05", category: "Debug", run: { session.close(); session.connect(opcode: [0x05, 0x00]) }),
            .init(title: "Auto-test property writes", category: "Debug", run: { session.autoTestWrites() }),
            .init(title: "Clear log", category: "Debug", run: { session.clearLog() }),
        ]
        // Toggles.
        for (name, get, set) in [
            ("Toggle FC / False color",  { session.falseColor }, { session.falseColor.toggle() }),
            ("Toggle PEAK / Focus peaking", { session.overlayPeaking }, { session.overlayPeaking.toggle() }),
            ("Toggle ZEBRA highlight", { session.overlayZebra }, { session.overlayZebra.toggle() }),
            ("Toggle SHDZ shadow zebra", { session.overlayShadowZebra }, { session.overlayShadowZebra.toggle() }),
            ("Toggle GRID rule of thirds", { session.overlayGrid }, { session.overlayGrid.toggle() }),
            ("Toggle HIST histogram", { session.overlayHist }, { session.overlayHist.toggle() }),
            ("Toggle WFM waveform", { session.overlayWaveform }, { session.overlayWaveform.toggle() }),
            ("Toggle VECT vectorscope", { session.overlayVectorscope }, { session.overlayVectorscope.toggle() }),
            ("Toggle AF GRID overlay", { session.overlayAFGrid }, { session.overlayAFGrid.toggle() }),
            ("Toggle ONION skin", { session.overlayOnionSkin }, { session.overlayOnionSkin.toggle() }),
            ("Toggle 2.5× zoom crop", { session.zoom100 }, { session.zoom100.toggle() }),
            ("Toggle auto-download on shutter", { session.autoDownload }, { session.autoDownload.toggle() }),
        ] {
            let (get, set) = (get, set)
            out.append(.init(title: name + (get() ? " (on)" : ""), category: "View", run: set))
        }
        // Recipes.
        for name in Session.recipes.keys.sorted() {
            out.append(.init(title: "Apply recipe: \(name)", category: "Recipe", run: { session.applyRecipe(name) }))
        }
        return out
    }

    private var matches: [Cmd] {
        guard !query.isEmpty else { return commands }
        let needle = query.lowercased()
        return commands.filter { $0.title.lowercased().contains(needle) || $0.category.lowercased().contains(needle) }
    }
    private func fireTop() {
        if let cmd = matches.first {
            session.append("palette: enter → '\(cmd.title)'")
            cmd.run()
            session.commandPaletteOpen = false
        }
    }
}
