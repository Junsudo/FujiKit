import AppKit
import CoreImage
import FujiPTP
import ImageIO
import FujiXSDK
import FujiMake
import SwiftUI
import UserNotifications

// Taking pictures: the shutter, bulb, locks, sequences and movie.
extension TetherSession {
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

    func lockDone(_ now: XSDKCamera.Locks?, _ failure: String?) {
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

    func bulbDone(_ failure: String?, focus: Int? = nil) {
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
        checkRoom(for: plan)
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

    /// Before a run: if the Mac or the card cannot take all of it, the run
    /// goes where it fits, rather than stopping at the frame that does not.
    func checkRoom(for plan: FujiSequencePlan) {
        let frames = plan.shots.count + (plan.darks?.shots.count ?? 0)
        let target = saveTarget
        let toMac = target != .card
        let toCard = target != .mac
        // What reaches the Mac per frame: the last shot's files, only its JPEG
        // or HEIF when the RAW stays on the card.
        let bytes = shots.first.map { shot in
            shot.files.filter { target != .jpegHere || $0.pathExtension.uppercased() != "RAF" }
                .compactMap { (try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize }
                .reduce(Int64(0)) { $0 + Int64($1) }
        }.flatMap { $0 > 0 ? $0 : nil }
        let short = FujiSequenceRoom.check(frames: frames, bytesPerFrame: bytes, macFree: Self.freeSpace(at: saveFolder),
                                           cardShots: FujiSequenceRoom.shots(in: cardSpace), toMac: toMac, toCard: toCard)
        let macShort = short.contains { if case .mac = $0 { return true } else { return false } }
        let cardFits = short.compactMap { if case .card(let n) = $0 { return n } else { return nil } }.first
        if macShort, target == .mac, cardFits == nil {
            choose(.macAndCard)
            show("This Mac has room for part of the run: the card takes it too", .info)
        } else if let n = cardFits, !macShort, target == .macAndCard {
            choose(.mac)
            show("The card holds \(n) of \(frames) frames: this run goes to the Mac", .info)
        } else if macShort || cardFits != nil {
            show("Neither the Mac nor the card holds all \(frames) frames", .warn)
        }
    }

    func askToCoverLens(_ frames: Int) -> Bool {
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
    func exposureBase() -> (control: XSDKControl, value: Int, options: [Int])? {
        let id = controls["ae"]?.value == 1 ? "shutter" : "ev"
        guard let control = XSDKControl.all.first(where: { $0.id == id }),
              let state = controls[id], let value = state.value, !state.options.isEmpty else { return nil }
        return (control, value, state.options)
    }

    /// The camera as it is now: after a reconnection it is a new session, and a
    /// run that kept the old one would talk to nothing.
    func liveCamera() throws -> XSDKCamera {
        guard let cam = camera else { throw TetherRunError(text: "Camera connection lost") }
        return cam
    }

    func runner(_ start: XSDKCamera, base: (control: XSDKControl, value: Int, options: [Int])?, bulb: Int = 0) -> FujiSequenceRunner {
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

    func markRelease() {
        shared.addRelease()
        arrivalsAtRelease = completedShots
    }

    func setRunProgress(_ done: Int) { run?.done = done }

    /// A loose cable in the middle of the night should not end the night: the
    /// run waits up to a minute for the camera to come back, then carries on.
    func reasonToStop() async -> String? {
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
    func waitForArrival() async -> Bool {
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
    func notify(_ title: String, _ body: String) {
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

    func sequenceEnded(_ outcome: FujiSequenceRunner.Outcome) {
        run = nil
        runTask = nil
        astroRunEnded()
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


    var namingName: String {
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

    func backupFailed(_ file: String) {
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
        e.falseColor = overlays.contains(.falseColor)
        e.mono = overlays.contains(.mono)
        e.turns = liveTurns
        e.gain = liveWB
        if let camera {
            e.peakColor = [CIColor(red: 1, green: 1, blue: 1), CIColor(red: 1, green: 0.15, blue: 0.1),
                           CIColor(red: 0.2, green: 0.45, blue: 1), CIColor(red: 1, green: 0.9, blue: 0.1)][camera.color]
            e.peakHigh = camera.high
        }
        shared.effects = e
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

    func modeSet(_ mode: Int?, _ failure: String?, movie: Bool) {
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

    func recordingChanged(_ now: XSDKCamera.Recording?, _ failure: String?, start: Bool) {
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

    func shootDone(_ failure: String?) {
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

    func focusDone(_ status: Int, _ failure: String?) {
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
        // The click is on the picture as shown; the AF grid is the sensor's.
        let turn = FujiTurn(liveTurns)
        let s = turn.toSensor(x: x, y: y)
        let (h, v) = FujiAFGrid.cell(x: s.x, y: s.y, aspect: turn.sensorAspect(display: frameAspect),
                                     h: areaLimits?.h ?? -6...6, v: areaLimits?.v ?? -4...4)
        afBox = (h, v)
        Task.detached { [weak self] in
            let size = cam.focusAreaWithSize()?.size ?? 3
            let failure = Self.attempt { try cam.whenReady { try cam.setFocusArea(h: h, v: v, size: size) } }
            await self?.areaDone(failure)
        }
    }

    func areaDone(_ failure: String?) {
        // In manual focus a click only moves the frame and the zoom with it:
        // the body's instant AF would otherwise refocus a carefully set lens.
        if let failure { show("AF frame: \(failure)", .warn) } else if !isManualFocus { autofocus() }
    }

    /// False color reads the liveview's brightness, which follows the exposure
    /// only with EXPOSURE PREVIEW on: switched on with it where the camera
    /// offers it.
    func exposurePreviewForFalseColor() {
        guard let control = XSDKControl.all.first(where: { $0.id == "expreview" }), let state = controls["expreview"],
              state.value != 1, state.options.contains(1) else { return }
        set(control, to: 1)
    }
}
