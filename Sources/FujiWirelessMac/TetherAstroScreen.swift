import AppKit
import FujiMake
import FujiPTP
import FujiXSDK
import SwiftUI

/// The Astro tab's panel, in the order a night goes: what to shoot, focus on a
/// star, how long and how many, what that buys and costs, shoot, make.
struct TetherAstroPanel: View {
    @ObservedObject var tether: TetherSession

    private var plan: FujiAstroPlan { tether.astroPlan }
    private var aperture: Double { tether.astroAperture }
    private var limit: Int { FujiAstroPlan.limit(aperture: aperture, sharpness: plan.sharpness) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                target
                divider
                focus
                divider
                exposure
                divider
                outcome
                divider
                shoot
                divider
                make
            }
            .padding(.bottom, 24)
        }
        .background(TetherTheme.panel)
    }

    // MARK: Sections

    private var target: some View {
        block("Target") {
            Picker("", selection: Binding(get: { plan.target }, set: { tether.setAstroTarget($0) })) {
                ForEach(FujiAstroPlan.Target.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            Text(targetNote).font(.system(size: 11)).foregroundStyle(TetherTheme.text2).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var targetNote: String {
        switch plan.target {
        case .deepSky: return "Many short frames, lined up on their stars and averaged: faint nebulae and galaxies out of the noise."
        case .milkyWay: return "A handful of frames at the longest exposure the stars allow, averaged to clean the sky."
        case .trails: return "Frames back to back for an hour or more; each pixel keeps its brightest value, so stars draw arcs."
        }
    }

    private var focus: some View {
        block("Focus") {
            row("Astro mode") {
                Toggle("", isOn: Binding(get: { tether.astro }, set: { tether.setAstro($0) })).labelsHidden().toggleStyle(.switch).controlSize(.mini)
            }
            note("MF, AF lamp off and the magnified middle, where stars are measured.")
            if let star = tether.star {
                row("Star size (HFD)") { value(String(format: "%.1f px, %d stars", star.hfd, star.stars)) }
            }
            HStack(spacing: 8) {
                small("Find Star Focus") { tether.findStarFocus() }
                small("Save") { tether.saveStarFocus() }
                small("Go to Saved") { tether.goToStarFocus() }.disabled(tether.starFocus == nil)
            }
        }
    }

    private var exposure: some View {
        block("Each frame") {
            row("Exposure") {
                stepper(plan.subSeconds, "s", in: 1...900) { tether.astroPlan.subSeconds = $0 }
            }
            if plan.target != .trails {
                row("Star tracker") {
                    Toggle("", isOn: Binding(get: { plan.tracked }, set: { tether.astroPlan.tracked = $0 })).labelsHidden().toggleStyle(.switch).controlSize(.mini)
                }
                if !plan.tracked {
                    row("Stars") {
                        Picker("", selection: Binding(get: { plan.sharpness }, set: { tether.astroPlan.sharpness = $0 })) {
                            ForEach(FujiAstroPlan.Sharpness.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        .labelsHidden().fixedSize()
                    }
                    let warn = plan.trailsInFrame(aperture: aperture)
                    HStack(spacing: 6) {
                        Image(systemName: warn ? "exclamationmark.triangle.fill" : "checkmark.circle")
                            .foregroundStyle(warn ? TetherTheme.accent : TetherTheme.good)
                        Text(warn ? "Stars trail past \(limit) s at f/\(trim(aperture)) on a tripod"
                                  : "Points up to \(limit) s at f/\(trim(aperture)) (NPF rule)")
                            .font(.system(size: 11)).foregroundStyle(warn ? TetherTheme.accent : TetherTheme.text2)
                        Spacer()
                        if plan.subSeconds != limit {
                            small("Use \(limit) s") { tether.astroPlan.subSeconds = limit }
                        }
                    }
                }
            }
            row("Aperture") { value("f/\(trim(aperture))") }
            if let iso = tether.controls["iso"]?.value {
                row("ISO") { value("\(iso)") }
            }
        }
    }

    private var outcome: some View {
        block(plan.target == .trails ? "The run" : "The stack") {
            row(plan.target == .trails ? "Run length" : "Total exposure") {
                stepper(plan.totalMinutes, "min", in: 1...600, step: plan.totalMinutes >= 60 ? 10 : 5) { tether.astroPlan.totalMinutes = $0 }
            }
            row("Frames") {
                stepper(plan.frames, "", in: 1...5000) { n in
                    tether.astroPlan.totalMinutes = max(1, Int((Double(n * plan.subSeconds) / 60).rounded(.up)))
                }
            }
            if plan.target != .trails {
                row("Darks") { stepper(plan.darks, "", in: 0...60) { tether.astroPlan.darks = $0 } }
                fact("Noise", String(format: "%.1f× lower (%.1f stops)", plan.noiseDivisor, plan.stopsGained))
                fact("Half again", "\(plan.framesToHalveAgain) frames")
                if !plan.tracked {
                    fact("Sky drift", String(format: "%.0f px, %.0f%% of the frame kept", plan.driftPixels, plan.overlap * 100))
                }
            } else {
                fact("Trail length", String(format: "%.0f° of arc", plan.trailDegrees))
            }
            fact("Takes", FujiAstroPlan.duration(plan.wallSeconds) + ", ends " + endTime)
            let bytes = plan.bytes(perFrame: tether.astroFrameBytes)
            let free = FujiAstro.freeBytes(at: tether.saveFolder)
            fact("Disk", ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) + " of "
                 + ByteCountFormatter.string(fromByteCount: free, countStyle: .file) + " free",
                 warn: bytes > free)
            if bytes > free {
                let fit = max(0, Int(free / max(1, tether.astroFrameBytes)) - plan.darks)
                warning("Room for \(fit) frames on \(volumeName(tether.saveFolder)). Choose a save folder on a bigger drive.")
            }
        }
    }

    private var endTime: String {
        let end = Date().addingTimeInterval(Double(plan.wallSeconds))
        return end.formatted(date: .omitted, time: .shortened)
    }

    private var shoot: some View {
        block("Shoot") {
            if let run = tether.run, tether.astroCollecting {
                fact("Frames", "\(run.done) of \(run.total)")
                Button("Stop") { tether.stopSequence() }.buttonStyle(PrimaryButtonStyle())
            } else {
                Button("Start \(plan.frames) Frames\(plan.target != .trails && plan.darks > 0 ? " + \(plan.darks) Darks" : "")") {
                    tether.startAstroRun()
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(tether.camera == nil)
                note("Bulb in M and MF: the app sets both. Darks follow with the lens covered; the app asks first.")
            }
        }
    }

    private var make: some View {
        block("Make") {
            if !tether.astroLights.isEmpty {
                fact("This run", "\(tether.astroLights.count) lights, \(tether.astroDarks.count) darks")
            }
            if plan.target == .trails {
                HStack(spacing: 8) {
                    Button("Make Trails") { tether.makeTrails() }.buttonStyle(PrimaryButtonStyle())
                    small("Choose Frames…") { tether.makeTrails(choose: true) }
                }
            } else {
                row("Resolution") {
                    Picker("", selection: $tether.stackHalf) {
                        Text("Full, 102 MP").tag(false)
                        Text("Half, 25 MP").tag(true)
                    }
                    .labelsHidden().fixedSize()
                }
                let s = tether.scratchPlan()
                fact("Scratch", ByteCountFormatter.string(fromByteCount: s.needs, countStyle: .file), warn: s.free < s.needs)
                fact("On", volumeName(s.folder) + ", " + ByteCountFormatter.string(fromByteCount: s.free, countStyle: .file) + " free",
                     warn: s.free < s.needs)
                if s.free < s.needs {
                    warning(tether.stackHalf ? "Not enough room for scratch. Plug in a drive or choose a folder on one."
                                             : "Not enough room for scratch. Half resolution needs a quarter of it.")
                }
                HStack(spacing: 8) {
                    small(tether.scratchFolder == nil ? "Choose Scratch Folder…" : "Change…") { tether.chooseScratchFolder() }
                    if tether.scratchFolder != nil { small("Automatic") { tether.scratchFolder = nil } }
                }
                note("Automatic uses the external drive with the most room, else the save folder's disk. Scratch files go when the stack is done.")
                HStack(spacing: 8) {
                    Button("Stack") { tether.stackAstro() }.buttonStyle(PrimaryButtonStyle())
                    small("Choose Frames…") { tether.stackAstro(choose: true) }
                }
                note("Out: a 16-bit linear TIFF to edit, and a stretched JPEG in the filmstrip.")
            }
            if let making = tether.making {
                HStack {
                    ProgressView(value: making.done).progressViewStyle(.linear)
                    Text("\(Int(making.done * 100))%").font(.system(size: 11)).monospacedDigit().foregroundStyle(TetherTheme.text2)
                }
            }
        }
    }

    // MARK: Pieces

    private func volumeName(_ url: URL) -> String {
        (try? url.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? url.lastPathComponent
    }

    private func trim(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v) }

    private var divider: some View { Rectangle().fill(TetherTheme.line).frame(height: 1) }

    private func block<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            TetherTheme.caption(title)
            content()
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }

    private func row<Content: View>(_ name: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack {
            Text(name).font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
            Spacer(minLength: 8)
            content()
        }
        .frame(minHeight: 22)
    }

    private func fact(_ name: String, _ text: String, warn: Bool = false) -> some View {
        row(name) {
            Text(text).font(.system(size: 12, weight: .medium)).monospacedDigit()
                .foregroundStyle(warn ? TetherTheme.accent : TetherTheme.text)
                .lineLimit(1).truncationMode(.middle)
        }
    }

    private func value(_ text: String) -> some View {
        Text(text).font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(TetherTheme.text)
    }

    private func warning(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(TetherTheme.accent)
            Text(text).font(.system(size: 11)).foregroundStyle(TetherTheme.accent).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(TetherTheme.text3).fixedSize(horizontal: false, vertical: true)
    }

    private func small(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium)).foregroundStyle(TetherTheme.accent)
    }

    private func stepper(_ v: Int, _ unit: String, in range: ClosedRange<Int>, step: Int = 1, set: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 6) {
            Button { set(max(range.lowerBound, v - step)) } label: { Image(systemName: "minus") }
                .buttonStyle(.plain).foregroundStyle(TetherTheme.text2).frame(width: 20, height: 20)
                .background(TetherTheme.control, in: RoundedRectangle(cornerRadius: 5))
            Text(unit.isEmpty ? "\(v)" : "\(v) \(unit)").font(.system(size: 12, weight: .semibold)).monospacedDigit()
                .foregroundStyle(TetherTheme.text).frame(minWidth: 52)
            Button { set(min(range.upperBound, v + step)) } label: { Image(systemName: "plus") }
                .buttonStyle(.plain).foregroundStyle(TetherTheme.text2).frame(width: 20, height: 20)
                .background(TetherTheme.control, in: RoundedRectangle(cornerRadius: 5))
        }
    }
}
