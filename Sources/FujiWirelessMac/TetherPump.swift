import AppKit
import CoreImage
import FujiPTP
import ImageIO
import FujiXSDK
import FujiMake
import SwiftUI
import UserNotifications

// The pump thread: liveview frames, polling, arriving files, and writing settings.
extension TetherSession {
    struct Snapshot: Sendable {
        var items: [(id: String, value: Int?, options: [Int]?)] = []
        var battery: Int??
        var batteryPower: String??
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

    func startPump(_ cam: XSDKCamera) {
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
                                let (picture, source) = Self.decode(data, effects: effects)
                                DispatchQueue.main.async {
                                    MainActor.assumeIsolated {
                                        self?.live.source = source
                                        self?.frame = picture
                                    }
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
    nonisolated static func read(_ cam: XSDKCamera, due: FujiPollSchedule.Due, hurry: Bool, movie known: Bool,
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
            s.batteryPower = .some(cam.batteryLevel().flatMap(XSDKValues.batteryPowerLabel))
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

    nonisolated static func freeSpace(at folder: URL) -> Int64? {
        // The folder may not exist yet; its volume is what counts.
        var url = folder
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url.deleteLastPathComponent() }
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    /// A full disk loses pictures: before that happens they stay on the card.
    func checkDisk(_ free: Int64) {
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

    func merge(_ s: Snapshot) {
        // A pass takes seconds, so one begun before a write still holds the old
        // value: its values are dropped, or the dial would jump back.
        let stale = s.started < lastWrite
        for item in s.items {
            let value = stale ? controls[item.id]?.value ?? item.value : item.value
            controls[item.id] = ControlState(value: value, options: item.options ?? controls[item.id]?.options ?? [])
        }
        if let b = s.battery { battery = b }
        if let p = s.batteryPower { batteryPower = p }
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
    func startMetrics(_ cam: XSDKCamera) {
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
    nonisolated static func decode(_ data: Data, effects: TetherEffects) -> (NSImage?, CGImage?) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              var image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return (nil, nil) }
        if effects.turns % 4 != 0, let turned = ProcessedLiveview.turned(image, quarters: effects.turns) { image = turned }
        let plain = image
        if effects.peaking || effects.zebra || effects.shadow || effects.falseColor || effects.mono || effects.gain != nil,
           let worked = ProcessedLiveview.applyEffects(image, zebra: effects.zebra, shadowZebra: effects.shadow, peaking: effects.peaking,
                                                       peakColor: effects.peakColor, peakHigh: effects.peakHigh, falseColor: effects.falseColor,
                                                       mono: effects.mono, gain: effects.gain) {
            image = worked
        }
        return (NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)), plain)
    }


    nonisolated static func write(_ data: Data, stem: String, ext: String, folder: URL) -> URL? {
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

    func shotBegan(_ id: UUID, _ preview: NSImage?) {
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

    func shotFinished(_ id: UUID, _ url: URL?, _ full: NSImage?, failed: Bool) {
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
            if astroCollecting, run != nil {
                if shared.naming.dark { if !astroDarks.contains(id) { astroDarks.append(id) } }
                else if !astroLights.contains(id) { astroLights.append(id) }
            }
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


    /// An interval leaves the settings open between frames; a bracket does not,
    /// because a value changed by hand would land in the middle of it.
    var isBlocked: Bool {
        transfer != nil || reconnectAttempt != nil || bulbEnds != nil || (run != nil && run?.plan.kind != .interval)
    }

    /// One step along what the camera allows. Rapid steps coalesce: only the
    /// latest target goes out.
    func step(_ control: XSDKControl, by delta: Int) {
        if TetherRender.tracing { TetherRender.stepped.append((control.id, delta)) }
        guard let state = controls[control.id], state.options.count > 1, !isBlocked else { return }
        let base = pending[control.id] ?? state.value
        guard let base, let i = state.options.firstIndex(of: base) else { return }
        let next = i + delta
        guard state.options.indices.contains(next) else { return }
        set(control, to: state.options[next])
    }

    func set(_ control: XSDKControl, to value: Int) {
        // The demo has no camera: the value is simply taken, and the picture
        // follows it (startDemoLive).
        if camera == nil, hotspot.isDemo {
            controls[control.id, default: ControlState(value: nil, options: [])].value = value
            if control.id == "ae" || control.id == "focus" { refreshEffects() }
            return
        }
        guard let cam = camera, !isBlocked else { return }
        pending[control.id] = value
        guard !writers.contains(control.id) else { return }
        writers.insert(control.id)
        Task { await self.writeLoop(control, cam) }
    }

    func writeLoop(_ control: XSDKControl, _ cam: XSDKCamera) async {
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
                if result.0 != wanted {
                    // In camera priority a dial owns its setting; PC priority is the user's switch.
                    show("\(control.title): the camera kept \(result.0.map(control.label) ?? "its value")"
                         + (lockCamera ? ". Check its dial." : ": its dial leads in camera priority."), .warn)
                }
            }
        }
    }

    /// XSDK AE modes: 1 M, 3 A, 4 S, 6 P. Nil when this setting is already free.
    nonisolated static func modeAllowing(_ id: String, in mode: Int) -> Int? {
        switch (id, mode) {
        case ("aperture", 4): return 1
        case ("aperture", 6): return 3
        case ("shutter", 3): return 1
        case ("shutter", 6): return 4
        default: return nil
        }
    }

    func modeFollowed(_ mode: Int, _ ae: XSDKControl) {
        controls["ae"]?.value = mode
        show("Mode changed to \(ae.label(mode))", .info)
    }

    /// A slow link is answered with a smaller stream: quality first, then size.
    func adaptLiveView() {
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
}


// MARK: - Demo liveview (FujiDemo)

extension TetherSession {
    /// A liveview without a camera: the demo picture, exposed by the settings on
    /// screen and run through the same aids as the camera's frames, 15 times a
    /// second. In M shutter, aperture and ISO move the exposure from what the
    /// demo started with; in A, S and P only compensation does, as the camera's
    /// meter would hold the rest.
    func startDemoLive(_ photo: NSImage?) {
        demoSource = photo?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        for id in ["ae", "shutter", "aperture", "iso", "ev"] { demoBase[id] = controls[id]?.value }
        demoTimer?.invalidate()
        demoTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.demoFrame() }
        }
    }

    var demoStops: Double {
        func v(_ id: String) -> Double? { controls[id]?.value.map(Double.init) }
        func b(_ id: String) -> Double? { demoBase[id].map(Double.init) }
        let ev = ((v("ev") ?? 0) - (b("ev") ?? 0)) / 30
        guard controls["ae"]?.value == 1 else { return ev }
        var stops = 0.0
        if let s = v("shutter"), let s0 = b("shutter"), s > 0, s0 > 0 { stops += log2(s / s0) }
        if let a = v("aperture"), let a0 = b("aperture"), a > 0, a0 > 0 { stops += 2 * log2(a0 / a) }
        if let i = v("iso"), let i0 = b("iso"), i != 0, i0 != 0 { stops += log2(abs(i) / abs(i0)) }
        return stops
    }

    private func demoFrame() {
        guard let source = demoSource else { return }
        let stops = demoStops, effects = shared.effects
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var ci = CIImage(cgImage: source)
            if abs(stops) > 0.01 { ci = ci.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: stops]) }
            guard let exposed = TetherSession.demoContext.createCGImage(ci, from: ci.extent) else { return }
            var shown = exposed
            if effects.peaking || effects.zebra || effects.shadow || effects.falseColor || effects.mono,
               let worked = ProcessedLiveview.applyEffects(exposed, zebra: effects.zebra, shadowZebra: effects.shadow, peaking: effects.peaking,
                                                           peakColor: effects.peakColor, peakHigh: effects.peakHigh, falseColor: effects.falseColor,
                                                           mono: effects.mono) {
                shown = worked
            }
            let picture = NSImage(cgImage: shown, size: NSSize(width: shown.width, height: shown.height))
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.live.source = exposed
                    self?.frame = picture
                }
            }
        }
    }

    nonisolated static let demoContext = CIContext(options: [.cacheIntermediates: false])
}
