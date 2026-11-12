import AppKit
import FujiMake
import FujiPTP
import FujiXSDK
import Foundation

// The Astro tab: a night planned (how long a frame, how many, what it buys,
// how long, how much disk), shot as one run of lights and darks in MF, and
// made into one picture: aligned and averaged for deep sky and the Milky Way,
// brightest-of for star trails. Stacking keeps its scratch on an external
// drive when there is one with room.
extension TetherSession {
    /// The aperture now, for the star-trail limit; f/4 when not known.
    var astroAperture: Double {
        guard let v = controls["aperture"]?.value, v > 0 else { return 4 }
        return Double(v) / 100
    }

    /// What a frame weighs: the run's last RAW, any recent RAW, or 150 MB.
    var astroFrameBytes: Int64 {
        let files = (astroLights + shots.map(\.id)).lazy
            .compactMap { id in self.shots.first { $0.id == id }?.files.first { $0.pathExtension.uppercased() == "RAF" } }
        if let url = files.first, let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize { return Int64(size) }
        return 150_000_000
    }

    func setAstroTarget(_ target: FujiAstroPlan.Target) {
        var next = FujiAstroPlan.suggested(target, aperture: astroAperture)
        next.tracked = astroPlan.tracked
        astroPlan = next
    }

    /// The plan as a run: MF, AF lamp off and star focus (astro mode), then
    /// the sequence. Lights and darks are kept apart for the stack.
    func startAstroRun() {
        guard camera != nil, run == nil else { return }
        if !astro { setAstro(true) }
        astroLights = []
        astroDarks = []
        astroCollecting = true
        plan = astroPlan.sequence
        checkRoom(for: plan)
        startSequence()
    }

    /// Called when a run ends: collection stops, the stack can be made.
    func astroRunEnded() {
        guard astroCollecting else { return }
        astroCollecting = false
        if !astroLights.isEmpty { show("\(astroLights.count) lights, \(astroDarks.count) darks ready to make", .ok) }
    }

    /// One file per shot: the RAW where there is one (deep sky wants the
    /// sensor's data), the camera's picture otherwise.
    func astroFiles(_ ids: [UUID], raw: Bool) -> [URL] {
        ids.compactMap { id in
            guard let files = shots.first(where: { $0.id == id })?.files, !files.isEmpty else { return nil }
            let rafs = files.filter { $0.pathExtension.uppercased() == "RAF" }
            let others = files.filter { $0.pathExtension.uppercased() != "RAF" }
            return raw ? (rafs.first ?? others.first) : (others.first ?? rafs.first)
        }
    }

    /// Where scratch would go now, and what a stack of the run would need there.
    func scratchPlan(lights: [URL]? = nil) -> (folder: URL, needs: Int64, free: Int64) {
        let scale = stackHalf ? 0.5 : 1
        let w = Int(11648 * scale), h = Int(8736 * scale)
        let needs = FujiAstro.scratchBytes(width: w, height: h, darks: !astroDarks.isEmpty || astroPlan.darks > 0)
        let folder = FujiAstro.scratchParent(preferred: scratchFolder, beside: saveFolder, needs: needs)
        let free = FujiAstro.freeBytes(at: folder)
        return (folder, needs, free)
    }

    func chooseScratchFolder() {
        let panel = NSOpenPanel()
        panel.message = "Where stacking keeps its scratch files: an external drive saves the Mac's disk"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        scratchFolder = url
    }

    /// Lights (and darks) aligned on their stars and averaged.
    func stackAstro(choose: Bool = false) {
        guard making == nil else { return }
        var lights = astroFiles(astroLights, raw: true), darks = astroFiles(astroDarks, raw: true)
        if choose || lights.count < 2 {
            guard let picked = choosePictures("The light frames to stack (RAF)"), picked.count > 1 else { return }
            lights = picked
            darks = choosePictures("Dark frames, taken with the lens covered (Cancel for none)") ?? []
        }
        let scale = stackHalf ? 0.5 : 1
        let scratch = scratchPlan().folder
        let stamp = Self.madeStamp()
        let tiff = saveFolder.appendingPathComponent("Stack \(stamp).tif"), jpeg = saveFolder.appendingPathComponent("Stack \(stamp).jpg")
        let darkFiles = darks
        make("Stacking \(lights.count) frames", lights) { files, progress in
            let result = try FujiAstro.stack(lights: files, darks: darkFiles, scale: scale, scratchParent: scratch,
                                             tiff: tiff, preview: jpeg, progress: progress)
            let skipped = result.skipped.isEmpty ? "" : ", \(result.skipped.count) left out"
            Task { @MainActor [weak self] in self?.show("Stacked \(result.used) of \(files.count)\(skipped); linear TIFF beside it", .ok) }
            return jpeg
        } done: { [weak self] url in
            guard let self else { return }
            self.shots.insert(TetherShot(id: UUID(), preview: TetherImages.thumbnail(url, side: 1600), files: [url, tiff]), at: 0)
            self.review(self.shots[0].id)
        }
    }

    /// The frames' brightest values: the stars' arcs over the ground.
    func makeTrails(choose: Bool = false) {
        guard making == nil else { return }
        var files = astroFiles(astroLights, raw: false)
        if choose || files.count < 2 {
            guard let picked = choosePictures("The frames for star trails"), picked.count > 1 else { return }
            files = picked
        }
        let out = saveFolder.appendingPathComponent("Trails \(Self.madeStamp()).jpg")
        make("Trails from \(files.count) frames", files) { files, progress in
            try FujiMake.write(try FujiAstro.trails(files, progress: progress), to: out)
            return out
        } done: { [weak self] url in
            guard let self else { return }
            self.shots.insert(TetherShot(id: UUID(), preview: TetherImages.thumbnail(url, side: 1600), files: [url]), at: 0)
            self.review(self.shots[0].id)
            self.show("Star trails from \(files.count) frames", .ok)
        }
    }
}
