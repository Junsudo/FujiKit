import AppKit
import CoreImage
import FujiPTP
import ImageIO
import FujiXSDK
import FujiMake
import SwiftUI
import UserNotifications

// After the shot: presets, the shot library, things made from many shots, session metadata.
extension TetherSession {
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

    var phaseName: String {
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

    func presetDone(_ preset: FujiPreset, _ now: [(String, Int)], refused: Int, of total: Int) {
        for (id, value) in now { controls[id]?.value = value }
        lastWrite = Date()
        shared.optionsStale = true
        show(refused == 0 ? "\(preset.name) applied" : "\(preset.name): camera refused \(refused) of \(total)", refused == 0 ? .ok : .warn)
    }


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

    func useFolder(_ url: URL) {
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

    func make(_ title: String, _ files: [URL], work: @escaping @Sendable ([URL], (Double) -> Void) throws -> URL,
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

    func choosePictures(_ prompt: String) -> [URL]? {
        let panel = NSOpenPanel()
        panel.message = prompt
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = saveFolder
        guard panel.runModal() == .OK, panel.urls.count > 1 else { return nil }
        return panel.urls.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func madeStamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f.string(from: Date())
    }


    /// Keywords, caption and copyright beside every new picture, where
    /// Lightroom and Capture One pick them up on import.
    func writeSessionMetadata(for url: URL) {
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
        ghostFollowsLatest = false
        if ghostOpacity < 0.3 { ghostOpacity = 0.6 }
    }

    func clearOverlay() {
        overlayFile = nil
        ghostShotID = nil
        ghostFollowsLatest = false
    }

    func overlayLatestShot() {
        overlayFile = nil
        ghostShotID = nil
        ghostFollowsLatest = true
        if ghostOpacity < 0.3 { ghostOpacity = 0.4 }
    }

    /// The picture laid over the liveview, from a file or from a shot.
    var overlayImage: NSImage? {
        if let overlayFile { return overlayFile }
        if ghostFollowsLatest { return shots.first { $0.preview != nil && !$0.isStillArriving }?.preview }
        return ghostShotID.flatMap { id in shots.first { $0.id == id }?.preview }
    }

    func codeRead(_ payload: String) {
        let clean = FujiShotFiles.sessionFolderName(payload).replacingOccurrences(of: " ", with: "_")
        guard !clean.isEmpty, clean != code else { return }
        code = clean
        if naming != .code { naming = .code } else { applyNaming() }
        NSSound(named: "Tink")?.play()
        show("Code \(clean): next shots are named for it", .ok)
    }

    /// Product keeps the newest shot over the liveview to line the next one up;
    /// astro and movie switch the camera too, and leaving them switches back.
    func chooseWorkMode(_ mode: TetherWorkMode) {
        let previous = workMode
        workMode = mode
        overlays = mode.overlays
        autoReview = mode.reviewsShots
        if mode == .product { overlayLatestShot() } else if previous == .product, ghostFollowsLatest { clearOverlay() }
        if mode == .astro { setAstro(true) } else if astro { setAstro(false) }
        if mode == .movie { setMovie(true) } else if previous == .movie, isMovie { setMovie(false) }
        show("\(mode.label) mode", .info)
    }
}
