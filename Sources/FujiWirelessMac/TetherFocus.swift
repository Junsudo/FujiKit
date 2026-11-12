import AppKit
import CoreImage
import FujiPTP
import ImageIO
import FujiXSDK
import FujiMake
import SwiftUI
import UserNotifications

// Focus: the lens, star focus, the AF range, and what the camera draws on its own screen.
extension TetherSession {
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
    func moveFocus(_ cam: XSDKCamera, by steps: Int) async -> String? {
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

    func setFocusScale(_ scale: XSDKCamera.FocusScale) { focusScale = scale }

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

    func apply(_ done: String, _ body: @escaping @Sendable (XSDKCamera) throws -> Void) {
        guard let cam = camera, !isBlocked else { return }
        Task.detached { [weak self] in
            let failure = Self.attempt { try body(cam) }
            await self?.show(failure ?? done, failure == nil ? .ok : .warn)
        }
    }

    /// Erasing and resetting cannot be undone, so these ask first.
    func confirmed(_ title: String, _ detail: String, _ action: String) -> Bool {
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


    /// Remembers which lens position gave which place on the scale, since the
    /// scale is far from linear and the slider is drawn on it.
    func learn(_ position: Int, _ scale: Double) {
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

    func moveFocus(_ cam: XSDKCamera, to target: Int) async -> String? {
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
    func startMeter() {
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

    func loupeOpened(zoom: Int?, before: (Int?, Int?)) {
        beforeLoupe = before
        if let zoom { controls["livezoom"]?.value = zoom }
        controls["afmode"]?.value = 0x8001
        lastWrite = Date()
        shared.optionsStale = true
        show(cameraZoomed ? "Camera zoom \(XSDKValues.liveZoomLabel(zoom ?? 1))" : "The camera would not zoom: enlarging here", cameraZoomed ? .ok : .info)
    }

    func loupeClosed(zoom: Int?, mode: Int?) {
        if let zoom { controls["livezoom"]?.value = zoom }
        if let mode { controls["afmode"]?.value = mode }
        lastWrite = Date()
        shared.optionsStale = true
        beforeLoupe = (nil, nil)
    }

    /// The middle quarter of the frame, which is what the loupe shows.
    nonisolated static func measureContrast(_ image: NSImage, part: Double) -> Double? {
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

    nonisolated static func measureStars(_ image: NSImage, part: Double = 0.25) -> FujiStarFocus.Reading? {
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

    func limiterSet(_ failure: String?, nearEnd: Bool) {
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

    /// Stops from middle grey where the liveview was option-clicked, from the
    /// frame as the camera sent it. A second option-click there clears it.
    func meterSpot(x: Double, y: Double) {
        if let s = spotReading, abs(s.x - x) < 0.02, abs(s.y - y) < 0.02 { spotReading = nil; return }
        guard let image = live.source ?? live.image, let stops = TetherFalseColor.stops(in: image, x: x, y: y) else { return }
        spotReading = (x, y, stops)
    }

    /// Reads which controls the body lets SELECTED FUNCTION lock, and which it does.
    func loadLockItems() {
        guard let cam = camera else { return }
        Task {
            let (options, locked) = await Task.detached { (cam.lockCategoryOptions(), (try? cam.lockCategories()) ?? [0, 0, 0]) }.value
            self.lockOptions = options
            self.lockedItems = locked
            let (names, autos) = await Task.detached { () -> ([String], [[Int]]) in
                let names = (1...7).map { cam.customName($0) }
                let autos = (1...3).map { cam.isoAuto($0) }
                return (names.contains(where: { $0 == nil }) ? [] : names.compactMap { $0 },
                        autos.contains(where: { $0 == nil }) ? [] : autos.compactMap { $0.map { [$0.base, $0.max, $0.minShutter] } })
            }.value
            self.customNames = names
            self.isoAutos = autos
        }
    }

    /// One control in or out of the SELECTED FUNCTION list; the body's own
    /// LOCK SETTING decides whether the list is in force.
    func toggleLockItem(category: Int, bit: Int) {
        guard let cam = camera, (1...3).contains(category) else { return }
        var next = lockedItems
        next[category - 1] ^= bit
        lockedItems = next
        Task {
            let result = await Task.detached { () -> ([Int]?, String?) in
                do { try cam.setLockCategories(next); return (try? cam.lockCategories(), nil) }
                catch { return (try? cam.lockCategories(), error.localizedDescription) }
            }.value
            if let now = result.0 { self.lockedItems = now }
            if let failure = result.1 { self.show("Lock: \(failure)", .warn) }
        }
    }

    /// A neutral for the liveview alone: the spot clicked becomes grey on the
    /// screen. The camera's white balance and the files are not touched.
    func pickLiveWB(x: Double, y: Double) {
        guard let image = live.source ?? live.image, let p = TetherFalseColor.patch(in: image, x: x, y: y),
              p.r > 0.002, p.g > 0.002, p.b > 0.002 else { show("Too dark there to take a neutral from", .info); return }
        liveWB = (min(4, max(0.25, p.g / p.r)), min(4, max(0.25, p.g / p.b)))
        show("Liveview neutral set here: the camera's white balance is unchanged", .info)
    }

    func renameCustom(_ slot: Int, to name: String) {
        guard let cam = camera, customNames.indices.contains(slot - 1) else { return }
        customNames[slot - 1] = name
        Task {
            let result = await Task.detached { () -> (String?, String?) in
                do { try cam.setCustomName(slot, name); return (cam.customName(slot), nil) }
                catch { return (cam.customName(slot), error.localizedDescription) }
            }.value
            if let now = result.0, self.customNames.indices.contains(slot - 1) { self.customNames[slot - 1] = now }
            self.show(result.1.map { "Custom \(slot): \($0)" } ?? "Custom \(slot) named \(name)", result.1 == nil ? .ok : .warn)
        }
    }

    /// One field of ISO AUTO n: 0 base sensitivity, 1 ceiling, 2 slowest shutter.
    func setISOAuto(_ n: Int, field: Int, to value: Int) {
        guard let cam = camera, isoAutos.indices.contains(n - 1), (0...2).contains(field) else { return }
        var next = isoAutos[n - 1]
        next[field] = value
        isoAutos[n - 1] = next
        Task {
            let result = await Task.detached { () -> ([Int]?, String?) in
                let read = { cam.isoAuto(n).map { [$0.base, $0.max, $0.minShutter] } }
                do { try cam.setISOAuto(n, base: next[0], max: next[1], minShutter: next[2]); return (read(), nil) }
                catch { return (read(), error.localizedDescription) }
            }.value
            if let now = result.0, self.isoAutos.indices.contains(n - 1) { self.isoAutos[n - 1] = now }
            if let failure = result.1 { self.show("ISO AUTO \(n): \(failure)", .warn) }
        }
    }
}
