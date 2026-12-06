import AppKit
import CoreImage.CIFilterBuiltins
import FujiPTP
import FujiXSDK
import SwiftUI

// The inspector and the small views it is made of.

// MARK: - Inspector

/// RGB curves that add up to white where channels agree, with thirds rules
/// and a lit corner when shadows or highlights clip.
/// Just the picture, so a new frame touches nothing else.
/// The liveview layer, shown as it is: a new frame touches nothing in SwiftUI.
struct TetherLiveImage: NSViewRepresentable {
    let live: TetherLive
    var middleOnly = false

    final class Host: NSView {
        var middleOnly = false
        var live: TetherLive? {
            didSet {
                guard let layer = live?.layer, layer.superlayer !== self.layer else { return }
                self.layer?.addSublayer(layer)
                needsLayout = true
            }
        }
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            live?.layer.frame = bounds
            CATransaction.commit()
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        // Drawn into a bitmap for the render harness, which does not see layers.
        override func draw(_ dirtyRect: NSRect) {
            guard TetherRender.active, let image = live?.image, let ctx = NSGraphicsContext.current?.cgContext else { return }
            if middleOnly, let middle = image.cropping(to: CGRect(x: image.width * 3 / 8, y: image.height * 3 / 8,
                                                                  width: image.width / 4, height: image.height / 4)) {
                ctx.draw(middle, in: bounds)
            } else {
                ctx.draw(image, in: bounds)
            }
        }
    }

    func makeNSView(context: Context) -> Host {
        let host = Host()
        host.live = live
        return host
    }

    func updateNSView(_ host: Host, context: Context) {
        host.live = live
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        live.layer.contentsRect = middleOnly ? CGRect(x: 0.375, y: 0.375, width: 0.25, height: 0.25) : CGRect(x: 0, y: 0, width: 1, height: 1)
        CATransaction.commit()
        host.middleOnly = middleOnly
        if TetherRender.active { host.needsDisplay = true }
    }
}

struct TetherFPSLabel: View {
    @ObservedObject var pulse: TetherPulse

    var body: some View {
        if pulse.fps > 0 {
            Text(String(format: "%.0f fps", pulse.fps))
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(TetherTheme.text3)
        }
    }
}

/// Histogram or waveform, a click apart.
struct TetherScopes: View {
    @ObservedObject var pulse: TetherPulse
    @AppStorage("tether.waveform") private var waveform = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if waveform { TetherWaveform(image: pulse.slowFrame) } else { TetherHistogram(image: pulse.slowFrame) }
            Button(waveform ? "Waveform" : "Histogram") { waveform.toggle() }
                .buttonStyle(.plain)
                .font(.system(size: 9, weight: .semibold)).foregroundStyle(TetherTheme.text3)
                .padding(6)
        }
    }
}

/// Camera L and R as two short bars, the way the body shows them.
struct TetherMicMeter: View {
    let levels: [Int]

    var body: some View {
        VStack(spacing: 2) {
            bar(levels[0], hold: levels[1])
            bar(levels[2], hold: levels[3])
        }
        .frame(width: 70)
        .help("Audio level, L and R")
    }

    private func bar(_ peak: Int, hold: Int) -> some View {
        let warn1 = levels.count > 8 && levels[8] > 0 ? levels[8] : 16
        let warn2 = levels.count > 9 && levels[9] > 0 ? levels[9] : 19
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(TetherTheme.control)
                if peak >= 0 {
                    Capsule().fill(peak >= warn2 ? TetherTheme.bad : peak >= warn1 ? TetherTheme.accent : TetherTheme.good)
                        .frame(width: geo.size.width * Double(peak) / 20)
                }
                if hold > 0 {
                    Rectangle().fill(TetherTheme.text).frame(width: 2).offset(x: geo.size.width * Double(hold) / 20 - 1)
                }
            }
        }
        .frame(height: 4)
    }
}

struct TetherPulseHistogram: View {
    @ObservedObject var pulse: TetherPulse
    let onPicture: Bool

    var body: some View {
        if onPicture {
            HistogramOverlay(image: pulse.slowFrame)
        } else {
            TetherHistogram(image: pulse.slowFrame)
        }
    }
}

struct TetherHistogram: View {
    let image: NSImage?

    var body: some View {
        let bins = HistogramOverlay.compute(image)
        Canvas { ctx, size in
            for i in 1...3 {
                let x = size.width * Double(i) / 4
                var rule = Path()
                rule.move(to: CGPoint(x: x, y: 0))
                rule.addLine(to: CGPoint(x: x, y: size.height))
                ctx.stroke(rule, with: .color(.white.opacity(0.06)), lineWidth: 1)
            }
            guard let bins else { return }
            let peak = Double(([bins.r, bins.g, bins.b].flatMap { $0.dropFirst(2).dropLast(2) }.max() ?? 1))
            ctx.blendMode = .plusLighter
            for (channel, color) in [(bins.r, Color(red: 0.95, green: 0.25, blue: 0.25)),
                                     (bins.g, Color(red: 0.25, green: 0.85, blue: 0.4)),
                                     (bins.b, Color(red: 0.3, green: 0.45, blue: 1))] {
                let smooth = channel.indices.map { i -> Double in
                    let around = channel[max(0, i - 2)...min(channel.count - 1, i + 2)]
                    return Double(around.reduce(0, +)) / Double(around.count)
                }
                var curve = Path()
                curve.move(to: CGPoint(x: 0, y: size.height))
                for (i, v) in smooth.enumerated() {
                    let x = size.width * Double(i) / Double(smooth.count - 1)
                    let y = size.height * (1 - min(1, (v / max(peak, 1)).squareRoot()) * 0.94)
                    curve.addLine(to: CGPoint(x: x, y: y))
                }
                curve.addLine(to: CGPoint(x: size.width, y: size.height))
                curve.closeSubpath()
                ctx.fill(curve, with: .color(color.opacity(0.46)))
            }
        }
        .background(TetherTheme.canvas)
        .overlay(alignment: .topLeading) { clip(bins, low: true) }
        .overlay(alignment: .topTrailing) { clip(bins, low: false) }
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func clip(_ bins: (r: [Int], g: [Int], b: [Int])?, low: Bool) -> some View {
        let lit = bins.map { b -> Bool in
            let total = max(1, b.r.reduce(0, +))
            return [b.r, b.g, b.b].contains { c in Double((low ? c.first : c.last) ?? 0) / Double(total) > 0.01 }
        } ?? false
        return Image(systemName: low ? "arrowtriangle.left.fill" : "arrowtriangle.right.fill")
            .font(.system(size: 7))
            .foregroundStyle(lit ? TetherTheme.accent : Color.white.opacity(0.14))
            .padding(6)
    }
}

/// A value on a ladder that reads as a slider, the way a develop panel does.
struct TetherToneRow: View {
    let name: String
    let shown: String
    let options: [Int]
    let value: Int?
    let isBlocked: Bool
    let pick: (Int) -> Void
    @State private var hovering = false

    private var index: Int? { value.flatMap { options.firstIndex(of: $0) } }
    private var fraction: Double {
        guard let index, options.count > 1 else { return 0.5 }
        return Double(index) / Double(options.count - 1)
    }

    var body: some View {
        VStack(spacing: 5) {
            HStack {
                Text(name).font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
                Spacer()
                Text(shown).font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .foregroundStyle(options.count > 1 ? TetherTheme.text : TetherTheme.text3)
                    .padding(.trailing, 3)
            }
            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(TetherTheme.control).frame(height: 3)
                    Rectangle().fill(TetherTheme.text3).frame(width: 1, height: 7).offset(x: w / 2)
                    Rectangle().fill(TetherTheme.text2)
                        .frame(width: abs(fraction - 0.5) * w, height: 3)
                        .offset(x: min(fraction, 0.5) * w)
                    Circle().fill(TetherTheme.text)
                        .frame(width: hovering ? 12 : 10, height: hovering ? 12 : 10)
                        .offset(x: fraction * w - (hovering ? 6 : 5))
                }
                .frame(height: 14)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    guard options.count > 1, !isBlocked, w > 0 else { return }
                    let i = Int((min(1, max(0, drag.location.x / w)) * Double(options.count - 1)).rounded())
                    if options[i] != value { pick(options[i]) }
                })
                .onTapGesture(count: 2) { if options.count > 1, !isBlocked, let mid = middle { pick(mid) } }
            }
            .frame(height: 14)
        }
        .frame(height: 38)
        .onHover { hovering = $0 }
        .help("Drag to change. Double-click to reset.")
    }

    private var middle: Int? { options.indices.contains(options.count / 2) ? options[options.count / 2] : nil }
}

struct TetherMenuRow: View {
    let control: XSDKControl
    let options: [Int]
    let shown: Int?
    let isBlocked: Bool
    let pick: (Int) -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Text(control.displayName).font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
            Spacer(minLength: 8)
            if options.count > 1 {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(TetherTheme.text3)
                    .opacity(hovering ? 1 : 0)
                Menu {
                    ForEach(options, id: \.self) { value in
                        Button {
                            pick(value)
                        } label: {
                            if value == shown {
                                Label(control.label(value), systemImage: "checkmark")
                            } else {
                                Text(control.label(value))
                            }
                        }
                    }
                } label: {
                    Text(shown.map(control.label) ?? "–")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(TetherTheme.text)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(isBlocked)
            } else {
                Text(shown.map(control.label) ?? "–")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TetherTheme.text3)
                    .help("Set on the camera")
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 5).fill(hovering ? TetherTheme.raised : .clear))
        .padding(.horizontal, -6)
        .onHover { hovering = $0 }
    }
}

struct TetherInspector: View {
    @ObservedObject var tether: TetherSession
    let controls: [XSDKControl]
    @State private var query = ""

    /// Everything in this mode whose name holds what was typed.
    private var found: [XSDKControl] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        // The dials and modes count too, though they live in the bar below.
        return (tether.isMovie ? XSDKControl.movieAll : XSDKControl.all).filter { control in
            guard let state = tether.controls[control.id], state.value != nil, !state.options.isEmpty else { return false }
            return control.displayName.lowercased().contains(q) || control.title.lowercased().contains(q)
        }
    }

    private var search: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(TetherTheme.text3)
            TextField("Search settings", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 12)).foregroundStyle(TetherTheme.text)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(TetherTheme.text3)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10).frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 7).fill(TetherTheme.canvas))
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if tether.overlays.contains(.histogram), tether.frameSize != nil {
                    TetherScopes(pulse: tether.pulse)
                        .frame(height: 112)
                        .padding(12)
                    divider
                }
                search
                divider
                if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                    let results = found
                    if results.isEmpty {
                        Text("No setting called that").font(.system(size: 12)).foregroundStyle(TetherTheme.text3)
                            .padding(14)
                    } else {
                        section("Results") { rows(results) }
                    }
                } else {
                let pinned = tether.pinned.compactMap { id in controls.first { $0.id == id } }
                    .filter { tether.controls[$0.id]?.value != nil }
                if !pinned.isEmpty {
                    section("Pinned") { rows(pinned) }
                    divider
                }
                if tether.isMovie {
                    movieSections
                } else {
                    stillSections
                }
                }
            }
        }
        .scrollIndicators(.never)
        .background(TetherTheme.panel)
    }

    /// What a shoot is set up by comes first; the rest keeps table order.
    private static let recordingOrder = ["m.MovieResolution", "m.MovieFrameRate", "m.MovieFileFormat", "m.MovieBitRate",
                                         "m.FlogRecording", "m.MovieImageFormat", "m.MovieMediaRecord", "m.MovieIsMode",
                                         "m.MovieIsModeBoost", "m.HighSpeedRecMode"]

    private static func recordingFirst(_ list: [XSDKControl]) -> [XSDKControl] {
        list.sorted { a, b in
            let i = recordingOrder.firstIndex(of: a.id) ?? Int.max, j = recordingOrder.firstIndex(of: b.id) ?? Int.max
            return i != j ? i < j : a.displayName < b.displayName
        }
    }

    /// Movie files stay on the card; there is nothing to save to here.
    @ViewBuilder private var movieSections: some View {
        ForEach([("Recording", XSDKControl.Group.recording), ("Exposure", .exposure), ("Focus", .focus), ("Picture", .look),
                 ("Audio", .audio), ("Monitoring", .monitor), ("Output", .output), ("Timecode", .timecode)], id: \.0) { title, group in
            let list = group == .recording ? Self.recordingFirst(available(group)) : available(group)
            if !list.isEmpty {
                section(title) { rows(list) }
                divider
            }
        }
        section("Camera") {
            fact("Movies", "Recorded to the card in the camera")
            if let count = tether.shutterCount { fact("Shutter count", count.formatted()) }
        }
    }

    @ViewBuilder private var stillSections: some View {
                section("Save to") { destination }
                let view = available(.view)
                if !view.isEmpty {
                    divider
                    section("Liveview") { rows(view) }
                }
                let focus = available(.focus)
                if !focus.isEmpty {
                    divider
                    section("Focus") { rows(focus) }
                }
                let exposure = available(.exposure) + available(.shooting)
                if !exposure.isEmpty {
                    divider
                    section("Shooting") {
                        rows(exposure)
                        lockChips
                    }
                }
                if tether.controls["shutter"]?.value == -1 {
                    divider
                    section("Long exposure") {
                        TetherStepperRow(name: "Time", shown: "\(tether.bulbSeconds / 60)' \(tether.bulbSeconds % 60)\"",
                                         down: { tether.bulbSeconds = max(1, tether.bulbSeconds - (tether.bulbSeconds > 60 ? 30 : 5)) },
                                         up: { tether.bulbSeconds = min(3600, tether.bulbSeconds + (tether.bulbSeconds >= 60 ? 30 : 5)) })
                        wideButton(tether.bulbEnds == nil ? "Expose" : "Stop") {
                            if tether.bulbEnds == nil { tether.startBulb() } else { tether.stopBulb() }
                        }
                    }
                }
                divider
                section("Sequence") { TetherSequencePanel(tether: tether) }
                divider
                section("Presets") { TetherPresetsPanel(tether: tether) }
                let look = available(.look)
                if !look.isEmpty {
                    divider
                    section("Picture") { rows(look) }
                }
                divider
                section("Camera") {
                    HStack {
                        Text("Mac sets the camera").font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
                        Spacer()
                        Toggle("", isOn: $tether.lockCamera)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                    }
                    .help("On: PC priority. Settings here win over the camera's dials; drive is Single only and movie is out of reach. Off: camera priority. The dials lead; every drive mode and movie open.")
                    rows(available(.camera))
                    if tether.lockOptions.contains(where: { !$0.isEmpty }) {
                        HStack {
                            Text("Locked controls").font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
                            Spacer()
                            Menu {
                                ForEach(0..<3, id: \.self) { c in
                                    ForEach(tether.lockOptions[c], id: \.self) { bit in
                                        Toggle(XSDKValues.lockItemLabel(category: c + 1, bit: bit), isOn: Binding(
                                            get: { tether.lockedItems[c] & bit != 0 },
                                            set: { _ in tether.toggleLockItem(category: c + 1, bit: bit) }))
                                    }
                                    if c < 2, !tether.lockOptions[c].isEmpty { Divider() }
                                }
                            } label: {
                                let n = (0..<3).reduce(0) { sum, c in sum + tether.lockOptions[c].filter { tether.lockedItems[c] & $0 != 0 }.count }
                                Text(n == 0 ? "None" : "\(n) selected").font(.system(size: 12, weight: .medium))
                            }
                            .menuStyle(.borderlessButton).fixedSize()
                        }
                        .help("LOCK > FUNCTION SELECTION: what BODY LOCK locks when it is set to Selected.")
                    }
                    if let count = tether.shutterCount { fact("Shutter count", count.formatted()) }
                    if let lens = tether.lensName { fact("Lens", lens) }
                    if let firmware = tether.firmware { fact("Firmware", firmware) }
                    field("Camera name", $tether.cameraName, submit: tether.applyCameraName)
                    HStack {
                        Text("Clock").font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
                        Spacer()
                        Button("Set from Mac") { tether.syncCameraClock() }
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(TetherTheme.accent)
                    }
                }
                divider
                if !tether.isoAutos.isEmpty {
                    section("ISO auto") {
                        ForEach(Array(tether.isoAutos.enumerated()), id: \.offset) { i, auto in
                            HStack(spacing: 6) {
                                Text("AUTO\(i + 1)").font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
                                Spacer(minLength: 4)
                                autoMenu(i + 1, 0, auto[0], "iso")
                                Text("to").font(.system(size: 11)).foregroundStyle(TetherTheme.text3)
                                autoMenu(i + 1, 1, auto[1], "iso")
                                autoMenu(i + 1, 2, auto[2], "shutter")
                            }
                            .frame(height: 24)
                        }
                    }
                    divider
                }
                if !tether.customNames.isEmpty {
                    section("Custom banks") {
                        ForEach(Array(tether.customNames.enumerated()), id: \.offset) { i, _ in
                            field("C\(i + 1)", Binding(get: { tether.customNames.indices.contains(i) ? tether.customNames[i] : "" },
                                                        set: { if tether.customNames.indices.contains(i) { tether.customNames[i] = $0 } }),
                                  submit: { tether.renameCustom(i + 1, to: tether.customNames[i]) })
                        }
                    }
                    divider
                }
                section("File info") {
                    field("Artist", $tether.artist, submit: tether.applyArtist)
                    field("Copyright", $tether.copyright, submit: tether.applyCopyright)
                    field("Name prefix", $tether.filenamePrefix, submit: tether.applyFilenamePrefix)
                    field("Comment", $tether.comment, submit: tether.applyComment)
                    field("Keywords", $tether.keywords, submit: {})
                    field("Caption", $tether.caption, submit: {})
                    Text("Saved in every picture the camera takes, tethered or not. Return to send.")
                        .font(.system(size: 10)).foregroundStyle(TetherTheme.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
    }

    private func fact(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name).font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
            Spacer(minLength: 8)
            Text(value).font(.system(size: 12, weight: .medium)).monospacedDigit()
                .foregroundStyle(TetherTheme.text).lineLimit(1).truncationMode(.middle)
        }
    }

    private func wideButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(TetherTheme.text)
                .frame(maxWidth: .infinity).frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 6).fill(TetherTheme.control))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// The body's AE-L, AF-L and WB lock.
    private var lockChips: some View {
        HStack(spacing: 4) {
            chip("AE-L", tether.locks?.exposure == true) { tether.toggle(.exposure) }
            chip("AF-L", tether.locks?.focus == true) { tether.toggle(.focus) }
            chip("WB-L", tether.locks?.whiteBalance == true) { tether.toggle(.whiteBalance) }
        }
        .padding(.top, 6)
    }

    private func chip(_ title: String, _ on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: .semibold))
                .foregroundStyle(on ? Color.black : TetherTheme.text2)
                .frame(maxWidth: .infinity).frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 5).fill(on ? TetherTheme.accent : TetherTheme.control))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(tether.isBlocked)
    }

    /// One value of an ISO AUTO set, picked from what the ISO or shutter dial offers.
    private func autoMenu(_ n: Int, _ fieldIndex: Int, _ value: Int, _ source: String) -> some View {
        let control = XSDKControl.all.first { $0.id == source }
        let options = (tether.controls[source]?.options ?? []).filter { $0 > 0 }
        return Menu {
            ForEach(options, id: \.self) { v in
                Button(control?.label(v) ?? "\(v)") { tether.setISOAuto(n, field: fieldIndex, to: v) }
            }
        } label: {
            Text(control?.label(value) ?? "\(value)").font(.system(size: 12, weight: .medium)).monospacedDigit()
        }
        .menuStyle(.borderlessButton).fixedSize()
    }

    private func field(_ name: String, _ text: Binding<String>, submit: @escaping () -> Void) -> some View {
        HStack {
            Text(name).font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
            Spacer(minLength: 8)
            TextField("", text: text)
                .textFieldStyle(.plain)
                .multilineTextAlignment(.trailing)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TetherTheme.text)
                .onSubmit(submit)
        }
        .frame(height: 24)
    }

    private var divider: some View { Rectangle().fill(TetherTheme.line).frame(height: 1) }

    private var destination: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 2) {
                ForEach(TetherSaveTarget.allCases) { target in
                    let on = tether.saveTarget == target
                    Button { tether.choose(target) } label: {
                        VStack(spacing: 3) {
                            Image(systemName: target.symbol).font(.system(size: 13))
                            Text(target.shortLabel).font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(on ? TetherTheme.text : TetherTheme.text3)
                        .frame(maxWidth: .infinity).frame(height: 44)
                        .background(RoundedRectangle(cornerRadius: 6).fill(on ? TetherTheme.control : .clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(target.help)
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 8).fill(TetherTheme.canvas))
            if tether.saveTarget != .card {
                HStack(spacing: 6) {
                    Image(systemName: "folder").font(.system(size: 11)).foregroundStyle(TetherTheme.text3)
                    Button(tether.saveFolder.lastPathComponent) { NSWorkspace.shared.open(tether.saveFolder) }
                        .buttonStyle(.plain)
                        .font(.system(size: 12)).foregroundStyle(TetherTheme.text2).lineLimit(1)
                        .help(tether.saveFolder.path)
                    if let free = tether.macSpace {
                        Text(free).font(.system(size: 11)).monospacedDigit().foregroundStyle(TetherTheme.text3)
                    }
                    Spacer()
                    Button("Change") { tether.chooseFolder() }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(TetherTheme.accent)
                }
            }
            HStack(spacing: 6) {
                Text("Names").font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
                Spacer()
                Picker("", selection: $tether.naming) {
                    Text("Date and time").tag(TetherSession.Naming.time)
                    Text("Session + number").tag(TetherSession.Naming.session)
                    Text("Scanned code + number").tag(TetherSession.Naming.code)
                }
                .labelsHidden()
                .fixedSize()
            }
            HStack {
                Text("Next: \(tether.nextName)").font(.system(size: 10)).monospacedDigit().foregroundStyle(TetherTheme.text3)
                Spacer()
                // A product's barcode or a QR card held up to the lens names what follows.
                Button(tether.scanCodes ? "Scanning…" : "Scan Code") { tether.scanCodes.toggle() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(tether.scanCodes ? TetherTheme.accent : TetherTheme.text2)
            }
            HStack(spacing: 6) {
                Image(systemName: "externaldrive").font(.system(size: 11))
                    .foregroundStyle(tether.backupProblem == nil ? TetherTheme.text3 : TetherTheme.bad)
                Text(tether.backupFolder?.lastPathComponent ?? "No backup copy")
                    .font(.system(size: 12)).foregroundStyle(tether.backupFolder == nil ? TetherTheme.text3 : TetherTheme.text2)
                    .lineLimit(1)
                    .help(tether.backupFolder?.path ?? "Every file can also be copied to a second folder")
                Spacer()
                if tether.backupFolder != nil {
                    Button("Off") { tether.setBackup(nil) }.buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(TetherTheme.text3)
                }
                Button(tether.backupFolder == nil ? "Choose" : "Change") { tether.chooseBackupFolder() }.buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(TetherTheme.accent)
            }
        }
    }

    /// Settings the camera does not answer for are left out rather than
    /// shown as dead rows.
    private func available(_ group: XSDKControl.Group) -> [XSDKControl] {
        controls.filter { control in
            // No options at all means it does not apply right now, like
            // color temperature outside Kelvin white balance.
            guard control.group == group, let state = tether.controls[control.id], state.value != nil else { return false }
            // With RAW alone these two read a fixed L 4:3 and JPEG that say
            // nothing. With a JPEG or HEIF they open up and mean what they say.
            if ["imagesize", "imageformat"].contains(control.id), state.options.count < 2 { return false }
            return !state.options.isEmpty
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        TetherSection(title: title, content: content())
    }

    private static let sliders: Set<String> = ["highlight", "shadow", "color", "sharpness", "clarity",
                                               "wbred", "wbblue", "monowarm", "monogreen"]

    private func rows(_ list: [XSDKControl]) -> some View {
        // Red and blue shift are one control: a grid, like the camera's own.
        let hasGrid = list.contains { $0.id == "wbred" } && list.contains { $0.id == "wbblue" }
        return VStack(spacing: 2) {
            ForEach(list.filter { !(hasGrid && $0.id == "wbblue") }) { control in
                let state = tether.controls[control.id]
                let shown = tether.pending[control.id] ?? state?.value
                Group {
                    if hasGrid, control.id == "wbred",
                       let blue = XSDKControl.all.first(where: { $0.id == "wbblue" }) {
                        let blueState = tether.controls["wbblue"]
                        TetherWBShiftGrid(reds: state?.options ?? [], blues: blueState?.options ?? [],
                                          red: shown, blue: tether.pending["wbblue"] ?? blueState?.value,
                                          isBlocked: tether.isBlocked,
                                          pick: { r, b in
                                              if r != shown { tether.set(control, to: r) }
                                              if b != (tether.pending["wbblue"] ?? blueState?.value) { tether.set(blue, to: b) }
                                          })
                    } else if Self.sliders.contains(control.id) {
                        TetherToneRow(name: control.displayName,
                                      shown: shown.map(control.label) ?? "–",
                                      options: state?.options ?? [],
                                      value: shown,
                                      isBlocked: tether.isBlocked,
                                      pick: { tether.set(control, to: $0) })
                    } else {
                        TetherMenuRow(control: control,
                                      options: state?.options ?? [],
                                      shown: shown,
                                      isBlocked: tether.isBlocked,
                                      pick: { tether.set(control, to: $0) })
                    }
                }
                .contextMenu {
                    let pinned = tether.pinned.contains(control.id)
                    Button(pinned ? "Unpin" : "Pin to Top") { tether.togglePin(control.id) }
                }
            }
        }
    }
}

struct TetherSection<Content: View>: View {
    let title: String
    let content: Content
    @AppStorage private var collapsed: Bool
    @State private var hovering = false

    init(title: String, content: Content) {
        self.title = title
        self.content = content
        _collapsed = AppStorage(wrappedValue: false, "tether.collapsed.\(title)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) { collapsed.toggle() }
            } label: {
                HStack {
                    TetherTheme.caption(title)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(TetherTheme.text3)
                        .rotationEffect(.degrees(collapsed ? -90 : 0))
                        .opacity(hovering || collapsed ? 1 : 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            if !collapsed { content }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .clipped()
    }
}


/// White balance shift as a grid, red across (right is warmer) and blue up,
/// each dot tinted by the shift it stands for, the current one ringed. Click or
/// drag to a dot; both shifts are written.
struct TetherWBShiftGrid: View {
    let reds: [Int]
    let blues: [Int]
    let red: Int?
    let blue: Int?
    let isBlocked: Bool
    let pick: (Int, Int) -> Void
    @State private var hover: (Int, Int)?

    private var xs: [Int] { reds.sorted() }
    private var ys: [Int] { blues.sorted(by: >) }   // top row is the most blue
    private let pitch: CGFloat = 8, dot: CGFloat = 6

    private func tint(_ r: Int, _ b: Int) -> Color {
        let rr = Double(r) / Double(max(1, xs.map(abs).max() ?? 9))
        let bb = Double(b) / Double(max(1, ys.map(abs).max() ?? 9))
        return Color(red: 0.55 + 0.35 * rr, green: 0.58 - 0.08 * (rr + bb), blue: 0.55 + 0.35 * bb)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            let w = CGFloat(xs.count) * pitch, h = CGFloat(ys.count) * pitch
            Canvas { ctx, _ in
                for (j, b) in ys.enumerated() {
                    for (i, r) in xs.enumerated() {
                        let c = CGPoint(x: CGFloat(i) * pitch + pitch / 2, y: CGFloat(j) * pitch + pitch / 2)
                        ctx.fill(Path(ellipseIn: CGRect(x: c.x - dot / 2, y: c.y - dot / 2, width: dot, height: dot)), with: .color(tint(r, b)))
                        if r == red && b == blue {
                            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - 6, y: c.y - 6, width: 12, height: 12)), with: .color(.white), lineWidth: 1.5)
                            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - 7.5, y: c.y - 7.5, width: 15, height: 15)), with: .color(TetherTheme.accent), lineWidth: 1.5)
                        } else if let hv = hover, hv.0 == r, hv.1 == b {
                            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - 5.5, y: c.y - 5.5, width: 11, height: 11)), with: .color(.white.opacity(0.7)), lineWidth: 1)
                        }
                    }
                }
                // The zero cross, faintly.
                if let zi = xs.firstIndex(of: 0), let zj = ys.firstIndex(of: 0) {
                    let x = CGFloat(zi) * pitch + pitch / 2, y = CGFloat(zj) * pitch + pitch / 2
                    ctx.stroke(Path { p in p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: h)) }, with: .color(.white.opacity(0.12)), lineWidth: 1)
                    ctx.stroke(Path { p in p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: w, y: y)) }, with: .color(.white.opacity(0.12)), lineWidth: 1)
                }
            }
            .frame(width: w, height: h)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onEnded { v in
                guard !isBlocked, let at = cell(v.location) else { return }
                pick(at.0, at.1)
            })
            .onContinuousHover { phase in
                if case .active(let p) = phase { hover = cell(p) } else { hover = nil }
            }
            .opacity(isBlocked ? 0.5 : 1)
            .help("White balance shift: red across, blue up. Click a dot.")
            VStack(alignment: .leading, spacing: 8) {
                let r = hover?.0 ?? red, b = hover?.1 ?? blue
                HStack { Text("Red").foregroundStyle(TetherTheme.text2); Spacer(); Text(r.map(XSDKValues.signedLabel) ?? "–").foregroundStyle(Color(red: 0.92, green: 0.38, blue: 0.36)) }
                HStack { Text("Blue").foregroundStyle(TetherTheme.text2); Spacer(); Text(b.map(XSDKValues.signedLabel) ?? "–").foregroundStyle(Color(red: 0.42, green: 0.58, blue: 0.98)) }
                if hover != nil { Text("Click to set").font(.system(size: 10)).foregroundStyle(TetherTheme.text3) }
                Button("Reset") { pick(0, 0) }.buttonStyle(.plain).font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TetherTheme.accent).disabled(isBlocked || (red == 0 && blue == 0))
            }
            .font(.system(size: 12, weight: .medium)).monospacedDigit()
            .frame(maxWidth: .infinity)
        }
        .padding(.vertical, 6)
    }

    private func cell(_ p: CGPoint) -> (Int, Int)? {
        let i = Int(p.x / pitch), j = Int(p.y / pitch)
        guard xs.indices.contains(i), ys.indices.contains(j) else { return nil }
        return (xs[i], ys[j])
    }
}
