import AppKit
import CoreImage.CIFilterBuiltins
import FujiPTP
import FujiXSDK
import SwiftUI

// The shooting screen: the frame around the picture, the top bar, mode strips and the focus control.

// MARK: - Shooting

struct TetherShootingView: View {
    @ObservedObject var tether: TetherSession
    let name: String
    @State private var selectedDial = 0
    @State private var showInspector = true

    private static let dialIDs = ["shutter", "aperture", "iso", "ev"]
    private static let movieDialIDs = ["mshutter", "maperture", "miso", "mev"]
    private static let everything = XSDKControl.all + XSDKControl.movieAll
    private var dials: [XSDKControl] {
        (tether.isMovie ? Self.movieDialIDs : Self.dialIDs).compactMap { id in Self.everything.first { $0.id == id } }
    }
    /// The panel shows the settings of the mode the camera is in.
    private var others: [XSDKControl] {
        let skip = Set(Self.dialIDs + Self.movieDialIDs + ["ae", "focus"])
        return Self.everything.filter { $0.movie == tether.isMovie && !skip.contains($0.id) }
    }

    var body: some View {
        VStack(spacing: 0) {
            TetherTopBar(tether: tether, name: name, showInspector: $showInspector)
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    TetherPreview(tether: tether, histogramOnPicture: !showInspector)
                    TetherFilmstrip(tether: tether)
                    captureBar
                }
                if tether.tab == .astro {
                    HStack(spacing: 0) {
                        Rectangle().fill(TetherTheme.line).frame(width: 1)
                        TetherAstroPanel(tether: tether).frame(width: 320)
                    }
                    .transition(.move(edge: .trailing))
                } else if showInspector {
                    HStack(spacing: 0) {
                        Rectangle().fill(TetherTheme.line).frame(width: 1)
                        TetherInspector(tether: tether, controls: others)
                            .frame(width: 292)
                    }
                    .transition(.move(edge: .trailing))
                }
            }
            .animation(.easeOut(duration: 0.2), value: showInspector)
            .animation(.easeOut(duration: 0.2), value: tether.tab)
        }
        .background(TetherKeys(handle: press))
    }

    private var captureBar: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            modeStrips.padding(.trailing, 14)
            HStack(spacing: 2) {
                ForEach(Array(dials.enumerated()), id: \.element.id) { index, control in
                    TetherDial(control: control,
                               state: tether.controls[control.id],
                               pending: tether.pending[control.id],
                               isSelected: selectedDial == index,
                               isBlocked: tether.isBlocked,
                               select: { selectedDial = index },
                               step: { tether.step(control, by: $0) },
                               pick: { tether.set(control, to: $0) })
                }
            }
            Spacer(minLength: 16)
            afButton.padding(.trailing, 14)
            shutterButton
        }
        .padding(.horizontal, 18)
        .frame(height: 88)
        .background(TetherTheme.panel)
        .overlay(alignment: .top) { Rectangle().fill(TetherTheme.line).frame(height: 1) }
    }

    /// Exposure and focus mode, one click each, beside what they govern.
    private var modeStrips: some View {
        VStack(spacing: 5) {
            if !tether.isMovie { strip("ae", order: [1, 3, 4, 6]) }
            strip("focus", order: [0x8001, 0x8002, 1])
        }
        .frame(width: 128)
    }

    private func strip(_ id: String, order: [Int]) -> some View {
        let control = XSDKControl.all.first { $0.id == id }
        let state = tether.controls[id]
        let offered = order.filter { state?.options.contains($0) ?? false }
        return TetherModeStrip(values: offered.isEmpty ? order : offered,
                               shown: tether.pending[id] ?? state?.value,
                               isBlocked: tether.isBlocked || offered.isEmpty,
                               label: { control?.label($0) ?? "" },
                               pick: { value in if let control { tether.set(control, to: value) } })
    }

    private var afButton: some View {
        let lit = tether.isFocusing
        return Button { tether.autofocus() } label: {
            Text("AF")
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(lit ? Color.black : TetherTheme.text)
                .frame(width: 46, height: 46)
                .background(Circle().fill(lit ? TetherTheme.accent : TetherTheme.control))
        }
        .buttonStyle(PressStyle())
        .disabled(tether.isFocusing || tether.isBlocked)
        .help("Focus (⌘⇧K). Click the picture to focus there.")
    }

    @ViewBuilder private var shutterButton: some View {
        if tether.isMovie { recordButton } else { stillButton }
    }

    /// Red, and square while recording, the way every camera draws it.
    private var recordButton: some View {
        let on = tether.recording == .recording
        let enabled = !tether.isBlocked && tether.recording != .unavailable && tether.recording != .storing
        return Button { tether.toggleRecording() } label: {
            ZStack {
                Circle().stroke(enabled ? TetherTheme.text : TetherTheme.text3, lineWidth: 2.5)
                RoundedRectangle(cornerRadius: on ? 5 : 25)
                    .fill(enabled ? TetherTheme.bad : TetherTheme.control)
                    .frame(width: on ? 24 : 46, height: on ? 24 : 46)
                    .animation(.easeOut(duration: 0.15), value: on)
            }
            .frame(width: 60, height: 60)
            .contentShape(Circle())
        }
        .buttonStyle(PressStyle())
        .disabled(!enabled)
        .help(on ? "Stop recording (⌘K)" : "Record (⌘K)")
    }

    private var stillButton: some View {
        let enabled = !tether.isShooting && !tether.isBlocked
        return Button { tether.shoot() } label: {
            ZStack {
                Circle().stroke(enabled ? TetherTheme.text : TetherTheme.text3, lineWidth: 2.5)
                Circle()
                    .fill(enabled ? TetherTheme.text : TetherTheme.control)
                    .padding(tether.isShooting ? 11 : 5)
                    .animation(.easeOut(duration: 0.12), value: tether.isShooting)
            }
            .frame(width: 60, height: 60)
            .contentShape(Circle())
        }
        .buttonStyle(PressStyle())
        .disabled(!enabled)
        .help("Take a picture (⌘K)")
    }

    /// Capture One's layout: ⌘K takes the picture, arrows browse, digits rate.
    /// Shooting and erasing need ⌘ so that a stray key press does neither.
    private func press(_ event: NSEvent) -> Bool {
        let reviewing = tether.reviewShotID != nil
        switch event.keyCode {
        // As in Capture One: arrows browse the shots; the dials move with ⌥.
        // A where clause only guards the last pattern of a list, hence the range.
        case 123...126 where event.modifierFlags.contains(.option):
            switch event.keyCode {
            case 123: selectedDial = (selectedDial + 3) % 4
            case 124: selectedDial = (selectedDial + 1) % 4
            case 126: tether.step(dials[selectedDial], by: 1)
            default: tether.step(dials[selectedDial], by: -1)
            }
        case 123:
            guard reviewing else { return false }
            tether.reviewStep(-1)
        case 124:
            if reviewing { tether.reviewStep(1) } else if let newest = tether.shots.first { tether.review(newest.id) } else { return false }
        case 33, 30:
            // [ and ]: the smallest focus step, ten with shift.
            guard !reviewing else { return false }
            let steps = event.modifierFlags.contains(.shift) ? 10 : 1
            tether.nudgeFocus(steps: event.keyCode == 33 ? steps : -steps)
        case 53:
            guard reviewing else { return false }
            tether.reviewShotID = nil
            tether.compareShotID = nil
        case 51, 117:
            // ⌘⌫ only: a bare Delete must never throw a picture away.
            guard event.modifierFlags.contains(.command), let id = tether.reviewShotID else { return false }
            tether.trash(id)
        default:
            guard reviewing, let id = tether.reviewShotID, let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
            tether.keepReviewOpen()
            switch key {
            case "0": tether.rate(id, 0)
            case "1", "2", "3", "4", "5": tether.rate(id, Int(key)!)
            case "x": tether.rate(id, -1)
            case "c": tether.compareShotID = tether.compareShotID == nil ? id : nil
            default: return false
            }
        }
        return true
    }
}

/// Tap for a step; hold and the lens keeps moving until let go.
struct TetherHoldButton: View {
    let symbol: String
    let help: String
    let tap: () -> Void
    let hold: () -> Void
    let release: () -> Void
    @State private var pressedAt: Date?
    @State private var holding = false
    @State private var timer: Task<Void, Never>?

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 13))
            .foregroundStyle(holding ? TetherTheme.accent : TetherTheme.text2)
            .frame(width: 30, height: 28)
            .background(RoundedRectangle(cornerRadius: 6).fill(pressedAt != nil ? TetherTheme.control : .clear))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard pressedAt == nil else { return }
                    pressedAt = Date()
                    timer = Task {
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        guard !Task.isCancelled else { return }
                        holding = true
                        hold()
                    }
                }
                .onEnded { _ in
                    timer?.cancel()
                    if holding { release() } else { tap() }
                    holding = false
                    pressedAt = nil
                })
            .help(help)
    }
}

/// A row of choices where the current one is always in view.
struct TetherModeStrip: View {
    let values: [Int]
    let shown: Int?
    let isBlocked: Bool
    let label: (Int) -> String
    let pick: (Int) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(values, id: \.self) { value in
                let on = shown == value
                Button { if !on { pick(value) } } label: {
                    Text(label(value))
                        .font(.system(size: 11, weight: on ? .bold : .medium, design: .rounded))
                        .foregroundStyle(on ? Color.black : TetherTheme.text2)
                        .frame(maxWidth: .infinity).frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 5).fill(on ? TetherTheme.text : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isBlocked)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7).fill(TetherTheme.control))
        .opacity(isBlocked ? 0.55 : 1)
    }
}

struct IconButton: View {
    let symbol: String
    var isOn = false
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(isOn ? TetherTheme.accent : (hovering ? TetherTheme.text : TetherTheme.text2))
                .frame(width: 30, height: 28)
                .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? TetherTheme.control : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

struct TetherTopBar: View {
    @ObservedObject var tether: TetherSession
    let name: String
    @Binding var showInspector: Bool

    private var batterySymbol: String {
        switch tether.battery ?? 0 {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    var body: some View {
        HStack(spacing: 18) {
            HStack(spacing: 8) {
                Circle().fill(tether.reconnectAttempt == nil ? TetherTheme.good : TetherTheme.accent).frame(width: 7, height: 7)
                Text(name).font(.system(size: 13, weight: .semibold)).foregroundStyle(TetherTheme.text)
            }
            Picker("", selection: $tether.tab) {
                Text("Shoot").tag(TetherTab.shoot)
                Text("Astro").tag(TetherTab.astro)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .help("Astro: plan, shoot and stack a night's sky")
            if let b = tether.battery {
                let power = tether.batteryPower
                status(power == "charging" ? "battery.100percent.bolt" : batterySymbol,
                       power.map { "\(b)% \($0)" } ?? "\(b)%",
                       tint: power == "charging error" || (b <= 20 && power == nil) ? TetherTheme.accent : TetherTheme.text2)
            }
            if let problem = tether.cardProblem {
                status("sdcard", problem, tint: TetherTheme.accent)
            } else if let space = tether.cardSpace {
                status("sdcard", space, tint: TetherTheme.text2)
            }
            if tether.buffered > 0 { status("square.stack.3d.down.right", "\(tether.buffered)", tint: TetherTheme.accent) }
            if tether.isMovie, let left = tether.remainingSeconds {
                status("film", Self.clock(left), tint: TetherTheme.text2)
            }
            if tether.isMovie, let tc = tether.timecode {
                Text(tc).font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(TetherTheme.text2)
            }
            if tether.isMovie, let levels = tether.micLevels { TetherMicMeter(levels: levels) }
            if let heat = tether.heatWarning, heat >= 2 {
                status("thermometer.high", heat == 3 ? "Hot" : "Warm", tint: heat == 3 ? TetherTheme.bad : TetherTheme.accent)
            }
            if tether.recording == .recording {
                HStack(spacing: 6) {
                    Circle().fill(TetherTheme.bad).frame(width: 8, height: 8)
                    Text("REC " + Self.clock(tether.recordSeconds ?? 0))
                        .font(.system(size: 12, weight: .semibold)).monospacedDigit().foregroundStyle(TetherTheme.bad)
                }
            }
            TetherFPSLabel(pulse: tether.pulse)
            Spacer()
            HStack(spacing: 2) {
                stillMovie
                ForEach(TetherOverlay.allCases.filter { $0 != .histogram }) { overlay in
                    IconButton(symbol: overlay.symbol, isOn: tether.overlays.contains(overlay), help: overlay.label) {
                        if tether.overlays.contains(overlay) { tether.overlays.remove(overlay) } else { tether.overlays.insert(overlay) }
                    }
                }
                frameMenu
                IconButton(symbol: "moon.stars", isOn: tether.astro, help: "Astro mode: star focus, red screen") { tether.toggleAstro() }
                IconButton(symbol: "photo.on.rectangle", isOn: tether.autoReview, help: "Show each shot after taking it") {
                    tether.autoReview.toggle()
                }
                Rectangle().fill(TetherTheme.line).frame(width: 1, height: 18).padding(.horizontal, 6)
                IconButton(symbol: "sidebar.right", help: "Settings panel") { showInspector.toggle() }
                IconButton(symbol: "power", help: "Disconnect") { tether.disconnect() }
            }
        }
        .padding(.leading, 92).padding(.trailing, 10)
        .frame(height: 52)
        .background(TetherTheme.panel)
        .overlay(alignment: .bottom) { Rectangle().fill(TetherTheme.line).frame(height: 1) }
    }

    /// Crops and the lined-up overlay are one question: what frames this shot.
    private var frameMenu: some View {
        Menu {
            Picker("Crop", selection: $tether.cropMask) {
                ForEach(TetherCropMask.allCases.filter { $0 != .custom }) { Text($0.label).tag($0) }
                if tether.cropMask == .custom { Text(TetherCropMask.custom.label).tag(TetherCropMask.custom) }
            }
            .pickerStyle(.inline)
            Button("Custom…") { tether.chooseCustomCrop() }
            Divider()
            Picker("Grid", selection: $tether.grid) {
                ForEach(TetherGrid.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
            Picker("Grid colour", selection: $tether.gridColor) {
                ForEach(TetherGridColor.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
            Button("Show This Grid on the Camera") { tether.sendGridToCamera() }
            Divider()
            Picker("Rotate liveview", selection: $tether.liveTurns) {
                Text("0°").tag(0); Text("90°").tag(1); Text("180°").tag(2); Text("270°").tag(3)
            }
            if tether.liveWB != nil { Button("Reset Liveview Neutral") { tether.liveWB = nil } }
            Divider()
            Button("Overlay from File…") { tether.chooseOverlayFile() }
            Button("Overlay the Latest Shot") { tether.overlayLatestShot() }
            if tether.overlayImage != nil {
                Divider()
                Picker("Overlay", selection: $tether.ghostOpacity) {
                    ForEach([0.2, 0.4, 0.6, 0.8], id: \.self) { Text("\(Int($0 * 100))%").tag($0) }
                }
                .pickerStyle(.inline)
                Button("Remove Overlay") { tether.clearOverlay() }
            }
        } label: {
            Image(systemName: "crop")
                .font(.system(size: 13))
                .foregroundStyle(tether.cropMask != .off || tether.overlayImage != nil ? TetherTheme.accent : TetherTheme.text2)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .tint(tether.cropMask != .off || tether.overlayImage != nil ? TetherTheme.accent : TetherTheme.text2)
        .fixedSize()
        .frame(width: 30, height: 28)
        .help("Crop and overlay")
    }

    static func clock(_ seconds: Int) -> String {
        String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    /// Still or movie, beside the other ways of looking.
    private var stillMovie: some View {
        HStack(spacing: 0) {
            ForEach([false, true], id: \.self) { movie in
                let on = tether.isMovie == movie
                Button { tether.setMovie(movie) } label: {
                    Image(systemName: movie ? "video" : "camera")
                        .font(.system(size: 11))
                        .foregroundStyle(on ? Color.black : TetherTheme.text2)
                        .frame(width: 30, height: 22)
                        .background(RoundedRectangle(cornerRadius: 5).fill(on ? TetherTheme.text : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(movie ? "Movie" : "Still")
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7).fill(TetherTheme.control))
        .padding(.trailing, 6)
    }

    private func status(_ symbol: String, _ value: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 12))
            Text(value).font(.system(size: 12, weight: .medium)).monospacedDigit()
        }
        .foregroundStyle(tint)
    }
}
