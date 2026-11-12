import AppKit
import CoreImage
import FujiPTP
import ImageIO
import FujiXSDK
import FujiMake
import SwiftUI
import UserNotifications

// Finding the camera, opening and closing the session, where shots go.
extension TetherSession {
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

    /// The camera took an address from the Mac: it is here, whatever came before.
    func cameraJoined() {
        userStopped = false
        searchInBackground()
    }

    func startSearch(reconnecting: Bool, quiet: Bool) {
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
    nonisolated static func reportControls(_ cam: XSDKCamera) {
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
    func sendCameraSetup(_ cam: XSDKCamera, media: Int?) {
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

    func open() async -> Bool {
        let cam = XSDKCamera()
        let priority = lockCamera ? 2 : 1
        cam.preferredPriority = priority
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
                await self?.loadLockItems()
                if let note = Self.syncClock(cam, always: false) { await self?.show(note, .info) }
            }
            return true
        }
    }

    func setLensName(_ name: String?) { lensName = name }

    /// Idle sleep would take the network and the camera with it, in the middle
    /// of a sequence as easily as anywhere.
    func stayAwake(_ on: Bool) {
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

    func setFocusRange(_ range: (infinity: Int, near: Int, step: Int)?) { focusRange = range }

    /// The folder's last shots, so the filmstrip carries on from the last session.
    func loadEarlierShots() {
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

    func restore(_ earlier: [TetherShot]) {
        shots += earlier.prefix(max(0, 60 - shots.count))
    }

    nonisolated static func thumbnail(_ url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 360,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }

    func connectionLost() {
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
    nonisolated static func holdCameraAwake(_ cam: XSDKCamera) {
        guard let original = cam.holdAwake() else { return }
        if TetherLink.current == .usb {
            UserDefaults.standard.removeObject(forKey: "tether.autoPowerOriginal")
            return
        }
        let d = UserDefaults.standard
        if d.object(forKey: "tether.autoPowerOriginal") == nil { d.set(original, forKey: "tether.autoPowerOriginal") }
    }

    nonisolated static func releaseCamera(_ cam: XSDKCamera) {
        guard TetherLink.current != .usb else { return }
        let d = UserDefaults.standard
        guard let original = d.object(forKey: "tether.autoPowerOriginal") as? Int else { return }
        // Only forgotten once the camera has it; otherwise the next session retries.
        if (try? cam.restoreAutoPowerOff(original)) != nil { d.removeObject(forKey: "tether.autoPowerOriginal") }
    }

    func applyPriority() {
        guard let cam = camera else { return }
        let on = lockCamera
        cam.preferredPriority = on ? 2 : 1
        shared.optionsStale = true
        Task.detached { [weak self] in
            let failure = Self.attempt { try cam.whenReady { try cam.setPriority(on ? 2 : 1) } }
            await self?.show(failure.map { "Priority: \($0)" }
                             ?? (on ? "This Mac sets the camera (PC priority)" : "The camera's dials lead (camera priority)"),
                             failure == nil ? .ok : .warn)
        }
    }

    nonisolated static func attempt(_ body: () throws -> Void) -> String? {
        do { try body(); return nil } catch { return error.localizedDescription }
    }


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

    func destinationResult(_ target: TetherSaveTarget, previous: TetherSaveTarget, failure: String?) {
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
}
