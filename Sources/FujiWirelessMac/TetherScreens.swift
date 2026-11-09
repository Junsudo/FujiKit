import AppKit
import FujiPTP
import FujiXSDK
import SwiftUI

// The look of the tether window, in the manner of a tethering studio
// application: neutral graphite so colour judgement stays honest, the picture
// as the largest thing on screen, one accent colour, exposure as a readout.

enum TetherTheme {
    static let canvas = Color(red: 0.067, green: 0.067, blue: 0.075)
    static let panel = Color(red: 0.102, green: 0.102, blue: 0.114)
    static let raised = Color(red: 0.145, green: 0.145, blue: 0.161)
    static let control = Color(red: 0.188, green: 0.188, blue: 0.208)
    static let line = Color.white.opacity(0.07)
    static let text = Color(red: 0.925, green: 0.925, blue: 0.937)
    static let text2 = Color(red: 0.635, green: 0.635, blue: 0.667)
    static let text3 = Color(red: 0.42, green: 0.42, blue: 0.45)
    static let accent = Color(red: 1.0, green: 0.71, blue: 0.27)
    static let good = Color(red: 0.25, green: 0.82, blue: 0.5)
    static let bad = Color(red: 1.0, green: 0.3, blue: 0.26)

    static func caption(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .semibold))
            .tracking(0.9)
            .foregroundStyle(TetherTheme.text3)
    }
}

extension XSDKControl {
    /// Names for reading on a screen; `title` is the terse table form.
    /// Movie settings in words; the SDK's names run them together.
    static let movieNames: [String: String] = [
        "m.MovieAFCCustom": "AF-C custom", "m.MovieAFMode": "AF mode", "m.MovieEyeAFMode": "Eye AF",
        "m.MovieFaceDetectionMode": "Face detection", "m.MovieSubjectDetectionMode": "Subject detection",
        "m.MovieFocusCheckMode": "Focus check", "m.MovieFocusCheckLock": "Focus check lock",
        "m.MovieFullTimeManual": "Full time MF", "m.MovieMFAssistMode": "MF assist",
        "m.FlogRecording": "F-Log recording", "m.FlogDRangePriority": "F-Log D range priority",
        "m.MovieIsMode": "Stabilization", "m.MovieIsModeBoost": "Stabilization boost",
        "m.InterFrameNR": "Interframe NR", "m.MovieNoiseReduction": "Noise reduction",
        "m.MovieHighLightTone": "Highlights", "m.MovieShadowTone": "Shadows", "m.MovieColorMode": "Color",
        "m.MovieFilmSimulationMode": "Film simulation", "m.MoviePeripheralLightCorrection": "Vignetting correction",
        "m.MovieHighFrequencyFlickerlessMode": "Flickerless shutter", "m.MovieMediaRecord": "Card slots",
        "m.MovieMediaRecordProRes": "ProRes proxy", "m.MovieHDMIRecControl": "HDMI record control",
        "m.MovieHDMIOutputRAW": "HDMI RAW output", "m.MovieHDMIOutputRAWResolution": "HDMI RAW resolution",
        "m.MovieHDMIOutputRAWFrameRate": "HDMI RAW frame rate", "m.MovieHDMIOutputInfoDisplay": "HDMI info display",
        "m.ATOMOSAirGluConnection": "Atomos AirGlu", "m.HighSpeedRecPlayBackFrameRate": "High speed playback",
        "m.HighSpeedRecFrameRate": "High speed frame rate", "m.HighSpeedRecResolution": "High speed resolution",
        "m.HighSpeedRecMode": "High speed recording", "m.MovieDataLevelSetting": "Data levels",
        "m.MovieZebraSetting": "Zebra", "m.MovieZebraLevel": "Zebra level", "m.MovieTallyLight": "Tally light",
        "m.RecFrameIndicator": "Recording frame", "m.WaveFormVectorScope": "Waveform and vectorscope",
        "m.WaveFormSetting": "Waveform", "m.VectorScopeSetting": "Vectorscope", "m.ParadeSettingDisplay": "Parade",
        "m.ParadeSettingColor": "Parade color", "m.XLRAdapterMicSource": "XLR mic source",
        "m.XLRAdapterMoniteringSource": "XLR monitoring", "m.XLRAdapterHDMIOutputSource": "XLR HDMI source",
        "m.MovieRecVolume": "Recording beep", "m.HeadPhonesVolume": "Headphones", "m.LowCutFilter": "Low cut filter",
        "m.TimeCodeCountUp": "Count up", "m.TimeCodeDropFrame": "Drop frame", "m.TimeCodeHDMIOutput": "HDMI output",
        "m.TimeCodeDisplay": "Display", "m.MovieOptimizedControl": "Movie optimized control",
        "m.AnamorphicDesqueezeDisplay": "Anamorphic desqueeze", "m.AnamorphicMagnification": "Anamorphic ratio",
        "m.MovieImageFormat": "Image format", "m.MovieFileFormat": "File format",
        "m.MovieCropMagnification": "Crop", "m.MovieDigitalZoom": "Digital zoom", "m.MovieCaptureDelay": "Self timer",
    ]

    var displayName: String {
        switch id {
        case "ae": return "Exposure mode"
        case "shutter", "mshutter": return "Shutter speed"
        case "aperture", "maperture": return "Aperture"
        case "iso", "miso": return "ISO"
        case "ev", "mev": return "Exposure compensation"
        case "wb": return "White balance"
        case "dr": return "Dynamic range"
        case "focus": return "Focus mode"
        case "film": return "Film simulation"
        case "quality": return "Image quality"
        case "highlight": return "Highlights"
        case "shadow": return "Shadows"
        case "color": return "Color"
        case "sharpness": return "Sharpness"
        case "clarity": return "Clarity"
        case "nr": return "Noise reduction"
        case "grain": return "Grain"
        case "chrome": return "Color chrome"
        case "chromeblue": return "Chrome FX blue"
        case "skin": return "Smooth skin"
        case "afmode": return "AF mode"
        case "afpriority": return "AF priority"
        case "focuspoints": return "Focus points"
        case "focusspeed": return "Focus speed"
        case "face": return "Face detection"
        case "eyeaf": return "Eye AF"
        case "subject": return "Subject detection"
        case "livesize": return "Picture size"
        case "livequality": return "Picture quality"
        case "livezoom": return "Zoom"
        case "expreview": return "Exposure preview"
        case "delay": return "Self timer"
        case "imageformat": return "Image format"
        case "rawdepth": return "RAW bit depth"
        case "longnr": return "Long exposure NR"
        case "widedr": return "D range priority"
        case "liveratio": return "Picture ratio"
        case "frameguide": return "Frame guide"
        case "fulltimemf": return "Full time MF"
        case "performance": return "Performance"
        case "lockbutton": return "Lock button"
        case "framenumber": return "Frame number sequence"
        case "surround": return "Surround view"
        case "flicker": return "Flicker reduction"
        case "pixelshift": return "Pixel shift interval"
        case "interlock": return "AE/AF interlock"
        case "apertureunit": return "Aperture unit"
        case "metering": return "Metering"
        case "drive": return "Drive mode"
        case "kelvin": return "Color temperature"
        case "afilluminator": return "AF illuminator"
        case "preaf": return "Pre-AF"
        case "instantaf": return "Instant AF"
        case "focuslimiter": return "Focus limiter"
        case "mfassist": return "MF assist"
        case "focuscheck": return "Focus check"
        case "autopower": return "Auto power off"
        case "level": return "Electronic level"
        case "wbred": return "WB shift red"
        case "wbblue": return "WB shift blue"
        case "monowarm": return "Mono warm/cool"
        case "monogreen": return "Mono red/green"
        case "colorspace": return "Color space"
        case "imagesize": return "Image size"
        case "rawcomp": return "RAW compression"
        case "mwb": return "White balance"
        case "mkelvin": return "Color temperature"
        case "mdr": return "Dynamic range"
        case "mmetering": return "Metering"
        default:
            if let name = Self.movieNames[id] { return name }
            return title.capitalized
        }
    }
}

extension TetherOverlay {
    var symbol: String {
        switch self {
        case .histogram: return "chart.bar.xaxis"
        case .grid: return "squareshape.split.3x3"
        case .center: return "plus"
        case .peaking: return "scope"
        case .zebra: return "circle.lefthalf.striped.horizontal"
        case .shadowZebra: return "circle.lefthalf.striped.horizontal.inverse"
        }
    }
}

extension TetherSaveTarget {
    var shortLabel: String {
        switch self {
        case .mac: return "Mac"
        case .macAndCard: return "Mac + Card"
        case .jpegHere: return "JPEG only"
        case .card: return "Card"
        }
    }
    var symbol: String {
        switch self {
        case .mac: return "laptopcomputer"
        case .macAndCard: return "laptopcomputer.and.arrow.down"
        case .jpegHere: return "photo.on.rectangle"
        case .card: return "sdcard"
        }
    }
}

/// The title bar melts into the top bar, with the window buttons centred in
/// it. An empty NSToolbar would do the centring but paints over the top bar
/// and takes its clicks, so the buttons' own container is resized instead,
/// and again after anything that lays the title bar out.
struct TetherWindowChrome: NSViewRepresentable {
    static let barHeight: CGFloat = 52

    final class Coordinator {
        var tokens: [NSObjectProtocol] = []
        deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            Self.apply(to: window)
            let names: [Notification.Name] = [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                                              NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification]
            coordinator.tokens = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { _ in
                    MainActor.assumeIsolated { Self.placeButtons(in: window) }
                }
            }
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    static func apply(to window: NSWindow) {
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = NSColor(TetherTheme.panel)
        placeButtons(in: window)
    }

    private static func placeButtons(in window: NSWindow) {
        guard !window.styleMask.contains(.fullScreen),
              let close = window.standardWindowButton(.closeButton),
              let container = close.superview?.superview else { return }
        var frame = container.frame
        frame.size.height = barHeight
        frame.origin.y = window.frame.height - barHeight
        container.frame = frame
        close.superview?.frame = container.bounds
        let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        for (i, type) in buttons.enumerated() {
            guard let button = window.standardWindowButton(type) else { continue }
            button.setFrameOrigin(CGPoint(x: 18 + CGFloat(i) * (button.frame.width + 6),
                                          y: (barHeight - button.frame.height) / 2))
        }
    }
}

// MARK: - Root

struct TetherView: View {
    @ObservedObject var tether: TetherSession

    var body: some View {
        TetherRoot(tether: tether)
            // Closing the window ends the session; nothing keeps running behind it.
            .onDisappear { tether.disconnect() }
            // Nobody sees a hidden window's liveview: it stops, and starts on return.
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in
                tether.windowShown(NSApplication.shared.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) })
            }
    }
}

struct TetherRoot: View {
    @ObservedObject var tether: TetherSession

    var body: some View {
        ZStack(alignment: .top) {
            TetherTheme.canvas
            switch tether.phase {
            case .connected(let name):
                TetherShootingView(tether: tether, name: name)
                    .transition(.opacity)
            default:
                TetherConnectView(tether: tether)
                    .transition(.opacity)
            }
            if let banner = tether.banner {
                toast(banner).transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .ignoresSafeArea()
        .animation(.easeOut(duration: 0.22), value: isConnected)
        .animation(.easeOut(duration: 0.18), value: tether.banner)
        .background(TetherWindowChrome())
        .preferredColorScheme(.dark)
        // Night vision: everything in red, the picture and its whites too.
        .overlay {
            if tether.astro {
                Color(red: 1, green: 0.12, blue: 0.08).blendMode(.multiply).allowsHitTesting(false).ignoresSafeArea()
            }
        }
        .compositingGroup()
        .tint(TetherTheme.accent)
        .frame(minWidth: 1040, minHeight: 680)
    }

    private var isConnected: Bool {
        if case .connected = tether.phase { return true }
        return false
    }

    private func toast(_ banner: TetherSession.Banner) -> some View {
        HStack(spacing: 8) {
            Circle().fill(color(banner.tone)).frame(width: 7, height: 7)
            Text(banner.text).font(.system(size: 12, weight: .medium)).foregroundStyle(TetherTheme.text)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Capsule().fill(TetherTheme.raised))
        .overlay(Capsule().stroke(TetherTheme.line))
        .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
        .padding(.top, 60)
        .allowsHitTesting(false)
    }

    private func color(_ tone: NoticeTone) -> Color {
        switch tone {
        case .ok: return TetherTheme.good
        case .info: return TetherTheme.text2
        case .warn: return TetherTheme.accent
        case .error: return TetherTheme.bad
        }
    }
}

// MARK: - Connecting

private struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Color.black)
            .frame(maxWidth: .infinity).frame(height: 40)
            .background(RoundedRectangle(cornerRadius: 9).fill(TetherTheme.accent.opacity(configuration.isPressed ? 0.8 : 1)))
            .contentShape(Rectangle())
    }
}

private struct SearchPulse: View {
    @State private var on = false
    var body: some View {
        ZStack {
            ForEach(0..<3, id: \.self) { i in
                Circle()
                    .stroke(TetherTheme.accent.opacity(on ? 0 : 0.45), lineWidth: 1)
                    .scaleEffect(on ? 1 : 0.35)
                    .animation(.easeOut(duration: 2.1).repeatForever(autoreverses: false).delay(Double(i) * 0.7), value: on)
            }
            Image(systemName: "camera.aperture")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(TetherTheme.accent)
        }
        .frame(width: 92, height: 92)
        .onAppear { on = true }
    }
}

struct TetherConnectView: View {
    @ObservedObject var tether: TetherSession

    private var attempt: Int? {
        if case .searching(let n) = tether.phase { return n }
        return nil
    }

    var body: some View {
        ZStack {
            RadialGradient(colors: [TetherTheme.raised.opacity(0.75), TetherTheme.canvas],
                           center: .center, startRadius: 40, endRadius: 620)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                if attempt != nil { searching } else { setup }
            }
            .padding(30)
            .frame(width: 468)
            .background(RoundedRectangle(cornerRadius: 16).fill(TetherTheme.panel))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(TetherTheme.line))
            .shadow(color: .black.opacity(0.45), radius: 34, y: 14)
        }
    }

    private var setup: some View {
        Group {
            if tether.isUSB {
                TetherUSBCard(tether: tether)
            } else {
                TetherSetupCard(tether: tether, hotspot: tether.hotspot)
            }
        }
    }

    private var searching: some View {
        VStack(spacing: 16) {
            SearchPulse()
            VStack(spacing: 4) {
                Text("Looking for your camera")
                    .font(.system(size: 17, weight: .semibold)).foregroundStyle(TetherTheme.text)
                Text(tether.isUSB ? "Checking the USB cable" : "Searching this network").font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
            }
            if let attempt, attempt >= 3, !tether.isUSB {
                VStack(alignment: .leading, spacing: 10) {
                    hint(TetherTheme.bad, "Blinking red", "It can't find the network. Recheck the name and password. On an iPhone, keep the hotspot screen open.")
                    hint(TetherTheme.accent, "Blinking orange", "It is ready. The app is still trying to reach it.")
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(TetherTheme.raised.opacity(0.55)))
            }
            Button("Cancel") { tether.cancelSearch() }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TetherTheme.text2)
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
    }

    private func hint(_ color: Color, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Circle().fill(color).frame(width: 7, height: 7).padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(TetherTheme.text)
                Text(text).font(.system(size: 11)).foregroundStyle(TetherTheme.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }
}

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
                if showInspector {
                    HStack(spacing: 0) {
                        Rectangle().fill(TetherTheme.line).frame(width: 1)
                        TetherInspector(tether: tether, controls: others)
                            .frame(width: 292)
                    }
                    .transition(.move(edge: .trailing))
                }
            }
            .animation(.easeOut(duration: 0.2), value: showInspector)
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
private struct TetherHoldButton: View {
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
private struct TetherModeStrip: View {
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

private struct IconButton: View {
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

private struct TetherTopBar: View {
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
            if let b = tether.battery {
                status(batterySymbol, "\(b)%", tint: b <= 20 ? TetherTheme.accent : TetherTheme.text2)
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
            Button("Overlay from File…") { tether.chooseOverlayFile() }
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

struct TetherPreview: View {
    @ObservedObject var tether: TetherSession
    let histogramOnPicture: Bool
    @State private var blackout = 0.0

    private var afColor: Color {
        switch tether.afState {
        case .locked: return TetherTheme.good
        case .failed: return TetherTheme.bad
        default: return TetherTheme.accent
        }
    }

    var body: some View {
        GeometryReader { geo in
            let rect = tetherFit(tether.frameSize, in: geo.size)
            ZStack(alignment: .topLeading) {
                if tether.frameSize != nil {
                    // The loupe without camera zoom: the middle quarter, where stars are measured.
                    TetherLiveImage(live: tether.live, middleOnly: tether.loupe && !tether.cameraZoomed)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                } else {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Starting liveview").font(.system(size: 12)).foregroundStyle(TetherTheme.text3)
                    }
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                }
                if tether.frameSize != nil {
                    Group {
                        if let ghost = tether.overlayImage {
                            Image(nsImage: ghost).resizable().opacity(tether.ghostOpacity)
                        }
                        if let ratio = tether.cropMask.ratio { TetherCropOverlay(ratio: ratio, label: tether.cropMask.label) }
                        if tether.overlays.contains(.grid) { TetherGridOverlay(style: tether.grid, color: tether.gridColor) }
                        if tether.overlays.contains(.center) { CenterMarkerOverlay() }
                    }
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                    .allowsHitTesting(false)
                }
                if let box = tether.afBox, !tether.loupe {
                    let at = FujiAFGrid.point(h: box.h, v: box.v, aspect: tether.frameAspect)
                    AFMark(x: at.x, y: at.y, color: afColor, imageRect: rect)
                }
                ForEach(Array((tether.loupe ? [] : tether.faces).enumerated()), id: \.offset) { _, face in
                    FaceMark(face: face, imageRect: rect)
                }
                if tether.loupe, tether.frameSize != nil {
                    TetherStarMeter(tether: tether)
                        .position(x: rect.minX + 131, y: rect.minY + 66)
                }
                if histogramOnPicture, tether.overlays.contains(.histogram), tether.frameSize != nil {
                    TetherPulseHistogram(pulse: tether.pulse, onPicture: true)
                        .frame(width: 180, height: 90)
                        .position(x: rect.maxX - 100, y: rect.maxY - 55)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { point in
                guard rect.width > 0, rect.height > 0, rect.contains(point) else { return }
                tether.focus(atX: (point.x - rect.minX) / rect.width, y: (point.y - rect.minY) / rect.height)
            }
            .overlay(alignment: .bottom) { transferPill }
            .overlay(alignment: .bottom) {
                if tether.run != nil || tether.bulbEnds != nil || tether.making != nil {
                    if tether.transfer == nil { TetherRunPill(tether: tether).padding(.bottom, 26) }
                } else if tether.frameSize != nil, tether.transfer == nil {
                    TetherFocusPill(tether: tether).padding(.bottom, 26)
                }
            }
            .background(TetherFocusWheel(isActive: tether.frameSize != nil && tether.reviewShotID == nil) { tether.nudgeFocus(steps: $0) })
            .overlay { reconnectLayer }
            .overlay {
                // The camera's blackout: the shot is felt before it arrives.
                Color.black.opacity(blackout)
                    .frame(width: rect.width, height: rect.height)
                    .allowsHitTesting(false)
            }
            .overlay {
                if let id = tether.reviewShotID, let shot = tether.shots.first(where: { $0.id == id }) {
                    TetherReview(tether: tether, shot: shot)
                        .id(shot.id)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.14), value: tether.reviewShotID)
        }
        .background(TetherTheme.canvas)
        .onChange(of: tether.isShooting) { shooting in
            guard shooting else { return }
            blackout = 0.92
            withAnimation(.easeOut(duration: 0.22)) { blackout = 0 }
        }
    }

    /// A full-file read holds the SDK, so the picture really does stop.
    @ViewBuilder private var transferPill: some View {
        if let transfer = tether.transfer {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(transfer.label).font(.system(size: 12, weight: .medium)).foregroundStyle(TetherTheme.text)
                Text("Liveview resumes after transfer").font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
                Text(transfer.started, style: .timer).font(.system(size: 12)).monospacedDigit().foregroundStyle(TetherTheme.text2)
            }
            .padding(.horizontal, 14).frame(height: 34)
            .background(Capsule().fill(TetherTheme.panel.opacity(0.94)))
            .overlay(Capsule().stroke(TetherTheme.line))
            .padding(.bottom, 26)
        }
    }

    @ViewBuilder private var reconnectLayer: some View {
        if let attempt = tether.reconnectAttempt {
            ZStack {
                Color.black.opacity(0.55)
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reconnecting").font(.system(size: 15, weight: .semibold)).foregroundStyle(TetherTheme.text)
                    Text("Attempt \(attempt). " + (tether.isUSB ? "Check that the camera is on and the cable is in." : "Check that the camera is on and the hotspot is up."))
                        .font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
                    Button("Stop") { tether.cancelSearch() }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(TetherTheme.accent)
                        .padding(.top, 4)
                }
                .padding(.horizontal, 26).padding(.vertical, 20)
                .background(RoundedRectangle(cornerRadius: 12).fill(TetherTheme.panel))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(TetherTheme.line))
            }
        }
    }
}

/// A face or eye the camera found; the one it is focusing on is brighter.
private struct FaceMark: View {
    let face: XSDKCamera.Face
    let imageRect: CGRect

    var body: some View {
        RoundedRectangle(cornerRadius: 3)
            .stroke(face.isSelected ? TetherTheme.good : Color.white.opacity(0.65), lineWidth: 1.5)
            .frame(width: imageRect.width * face.width, height: imageRect.height * face.height)
            .position(x: imageRect.minX + imageRect.width * (face.x + face.width / 2),
                      y: imageRect.minY + imageRect.height * (face.y + face.height / 2))
            .allowsHitTesting(false)
    }
}

/// Manual focus, in place of the lens ring: arrows for coarse and fine, a
/// meter for where the lens sits between near and infinity.
private struct TetherFocusPill: View {
    @ObservedObject var tether: TetherSession
    @State private var dragging: Double?

    var body: some View {
        HStack(spacing: 2) {
            TetherHoldButton(symbol: "chevron.left.2", help: "Nearer, ten steps (⇧[); hold to drive fast",
                             tap: { tether.nudgeFocus(steps: 10) }, hold: { tether.startFocusDrive(nearer: true, fast: true) },
                             release: { tether.stopFocusDrive() })
            TetherHoldButton(symbol: "chevron.left", help: "Nearer, smallest step ([); hold to drive slowly",
                             tap: { tether.nudgeFocus(steps: 1) }, hold: { tether.startFocusDrive(nearer: true, fast: false) },
                             release: { tether.stopFocusDrive() })
            Text("MOD").font(.system(size: 9, weight: .semibold)).foregroundStyle(TetherTheme.text3)
            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(TetherTheme.control).frame(height: 3)
                    if let scale = tether.focusScale {
                        // What is sharp, then where focus sits.
                        Capsule().fill(TetherTheme.accent.opacity(0.4))
                            .frame(width: max(4, (scale.far - scale.near) * w), height: 7)
                            .offset(x: scale.near * w)
                    }
                    if let saved = tether.starScale {
                        Rectangle().fill(TetherTheme.text2).frame(width: 1.5, height: 11)
                            .offset(x: saved * (w - 2))
                            .help("Saved star focus")
                    }
                    if let at = dragging ?? tether.focusScale?.current {
                        Circle().fill(TetherTheme.accent).frame(width: 11, height: 11)
                            .offset(x: at * (w - 11))
                    }
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                // Drag anywhere along the scale: the lens goes there.
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let at = min(1, max(0, value.location.x / max(1, w)))
                        dragging = at
                        tether.setFocus(scale: at)
                    }
                    .onEnded { _ in dragging = nil })
            }
            .frame(width: 200)
            .padding(.horizontal, 4)
            Text("∞").font(.system(size: 12, weight: .semibold)).foregroundStyle(TetherTheme.text3)
            TetherHoldButton(symbol: "chevron.right", help: "Farther, smallest step (]); hold to drive slowly",
                             tap: { tether.nudgeFocus(steps: -1) }, hold: { tether.startFocusDrive(nearer: false, fast: false) },
                             release: { tether.stopFocusDrive() })
            TetherHoldButton(symbol: "chevron.right.2", help: "Farther, ten steps (⇧]); hold to drive fast",
                             tap: { tether.nudgeFocus(steps: -10) }, hold: { tether.startFocusDrive(nearer: false, fast: true) },
                             release: { tether.stopFocusDrive() })
            Rectangle().fill(TetherTheme.line).frame(width: 1, height: 18).padding(.horizontal, 4)
            IconButton(symbol: "plus.magnifyingglass", isOn: tether.loupe, help: "Magnify the middle and measure stars") { tether.toggleLoupe() }
            Menu {
                Button("Save Star Focus") { tether.saveStarFocus() }
                Button("Go to Star Focus") { tether.goToStarFocus() }.disabled(tether.starFocus == nil)
                Divider()
                Button("Find Star Focus") { tether.findStarFocus() }
                Divider()
                Button("AF Range: Near End Here") { tether.setLimiterEnd(nearEnd: true) }
                Button("AF Range: Far End Here") { tether.setLimiterEnd(nearEnd: false) }
            } label: {
                Image(systemName: "star").font(.system(size: 13))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .tint(tether.starFocus != nil ? TetherTheme.accent : TetherTheme.text2)
            .fixedSize()
            .frame(width: 30, height: 28)
            .help("Star focus")
        }
        .padding(.horizontal, 6).frame(height: 36)
        .background(Capsule().fill(TetherTheme.panel.opacity(0.94)))
        .overlay(Capsule().stroke(TetherTheme.line))
    }
}

/// Star size in the magnified patch, its recent history, and the scan.
private struct TetherStarMeter: View {
    @ObservedObject var tether: TetherSession

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(tether.star.map { String(format: "%.1f", $0.hfd) } ?? tether.sharpness.map { String(format: "%.0f", $0) } ?? "–")
                    .font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(TetherTheme.text)
                Text(tether.star != nil ? "px star size" : "sharpness").font(.system(size: 11)).foregroundStyle(TetherTheme.text2)
                Spacer(minLength: 0)
                if let n = tether.star?.stars {
                    Text("\(n) star\(n == 1 ? "" : "s")").font(.system(size: 11)).foregroundStyle(TetherTheme.text3)
                }
            }
            Canvas { ctx, size in
                let values = tether.star != nil ? tether.starHistory : tether.sharpHistory
                guard values.count > 1, let top = values.max(), let low = values.min() else { return }
                let span = max(0.5, top - low)
                var path = Path()
                for (i, v) in values.enumerated() {
                    let p = CGPoint(x: size.width * Double(i) / Double(values.count - 1),
                                    y: size.height * (1 - (top - v) / span) * 0.9 + 2)
                    if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
                ctx.stroke(path, with: .color(TetherTheme.accent), lineWidth: 1.5)
            }
            .frame(height: 34)
            HStack {
                if let text = tether.scanning {
                    ProgressView().controlSize(.mini)
                    Text(text).font(.system(size: 11)).foregroundStyle(TetherTheme.text2)
                    Spacer()
                    Button("Stop") { tether.stopStarFocus() }.buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(TetherTheme.accent)
                } else {
                    Button("Find Star Focus") { tether.findStarFocus() }.buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(TetherTheme.accent)
                    Spacer()
                    Text(tether.star != nil ? "lower is sharper" : "higher is sharper").font(.system(size: 10)).foregroundStyle(TetherTheme.text3)
                }
            }
        }
        .padding(12)
        .frame(width: 230)
        .background(RoundedRectangle(cornerRadius: 10).fill(TetherTheme.panel.opacity(0.92)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(TetherTheme.line))
    }
}

/// Focus point as four corner brackets, kept inside the picture.
private struct AFMark: View {
    let x: Double
    let y: Double
    let color: Color
    let imageRect: CGRect

    var body: some View {
        let side = max(44, imageRect.height * 0.13)
        let cx = min(max(imageRect.minX + imageRect.width * x, imageRect.minX + side / 2), imageRect.maxX - side / 2)
        let cy = min(max(imageRect.minY + imageRect.height * y, imageRect.minY + side / 2), imageRect.maxY - side / 2)
        Path { p in
            let a = side * 0.24
            for (sx, sy) in [(-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0)] {
                let cornerX = sx * side / 2, cornerY = sy * side / 2
                p.move(to: CGPoint(x: cornerX - sx * a, y: cornerY))
                p.addLine(to: CGPoint(x: cornerX, y: cornerY))
                p.addLine(to: CGPoint(x: cornerX, y: cornerY - sy * a))
            }
        }
        .offset(x: cx, y: cy)
        .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        .shadow(color: .black.opacity(0.5), radius: 2)
        .allowsHitTesting(false)
    }
}

/// Large look at a shot. A click goes to full pixels at that spot; with a
/// shot held for comparing, both sides move together.
private struct TetherReview: View {
    @ObservedObject var tether: TetherSession
    let shot: TetherShot
    /// Where full-pixel view is centred, as a fraction of the picture.
    @State private var zoom: CGPoint?
    @State private var summary: String?

    private var held: TetherShot? {
        guard let id = tether.compareShotID, id != shot.id else { return nil }
        return tether.shots.first { $0.id == id }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            TetherTheme.canvas
            HStack(spacing: 2) {
                if let held {
                    TetherReviewPane(tether: tether, shot: held, zoom: $zoom)
                }
                TetherReviewPane(tether: tether, shot: shot, zoom: $zoom)
            }
            bar
        }
        .task(id: shot.files.count) {
            guard let file = shot.files.first else { return }
            summary = await Task.detached { TetherImages.summary(file) }.value
        }
    }

    private var bar: some View {
        HStack(spacing: 2) {
            IconButton(symbol: "chevron.left", help: "Newer (←)") { tether.reviewStep(-1) }
            if shot.isStillArriving {
                ProgressView().controlSize(.small).padding(.horizontal, 6)
                Text(tether.saveTarget == .card ? "Preview" : "Full file arriving")
                    .font(.system(size: 11)).foregroundStyle(TetherTheme.text2).padding(.trailing, 6)
            }
            if let file = shot.files.first {
                Text(file.deletingPathExtension().lastPathComponent)
                    .font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .foregroundStyle(TetherTheme.text2).padding(.leading, 6)
            }
            if let summary {
                Text(summary).font(.system(size: 11)).monospacedDigit()
                    .foregroundStyle(TetherTheme.text3).padding(.horizontal, 8)
            }
            HStack(spacing: 0) {
                ForEach(1...5, id: \.self) { n in
                    Button { tether.keepReviewOpen(); tether.rate(shot.id, n) } label: {
                        Image(systemName: shot.rating >= n ? "star.fill" : "star")
                            .font(.system(size: 11))
                            .foregroundStyle(shot.rating >= n ? TetherTheme.accent : TetherTheme.text3)
                            .frame(width: 20, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("\(n) star\(n == 1 ? "" : "s") (\(n))")
                }
            }
            IconButton(symbol: "xmark.circle", isOn: shot.rating == -1, help: "Reject (X)") {
                tether.keepReviewOpen()
                tether.rate(shot.id, -1)
            }
            Rectangle().fill(TetherTheme.line).frame(width: 1, height: 18).padding(.horizontal, 4)
            IconButton(symbol: "rectangle.split.2x1", isOn: tether.compareShotID != nil, help: "Hold this shot to compare (C)") {
                tether.keepReviewOpen()
                tether.compareShotID = tether.compareShotID == nil ? shot.id : nil
            }
            IconButton(symbol: "square.2.layers.3d", isOn: tether.ghostShotID == shot.id, help: "Lay over the liveview") {
                tether.ghostShotID = tether.ghostShotID == shot.id ? nil : shot.id
                if tether.ghostShotID != nil { tether.reviewShotID = nil }
            }
            if let file = shot.files.first {
                IconButton(symbol: "folder", help: "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                IconButton(symbol: "trash", help: "Move to Trash (⌘⌫)") { tether.trash(shot.id) }
            }
            IconButton(symbol: "chevron.right", help: "Older (→)") { tether.reviewStep(1) }
            IconButton(symbol: "xmark", help: "Back to liveview (Esc)") {
                tether.reviewShotID = nil
                tether.compareShotID = nil
            }
        }
        .padding(3)
        .background(Capsule().fill(TetherTheme.panel.opacity(0.94)))
        .overlay(Capsule().stroke(TetherTheme.line))
        .padding(.bottom, 26)
    }
}

private struct TetherReviewPane: View {
    @ObservedObject var tether: TetherSession
    let shot: TetherShot
    @Binding var zoom: CGPoint?
    @State private var full: NSImage?
    @State private var clipped: NSImage?
    @State private var dragBase: CGPoint?

    private var image: NSImage? { full ?? shot.preview }
    private var showClipping: Bool { tether.overlays.contains(.zebra) }

    private var pixels: CGSize? {
        guard let rep = image?.representations.first, rep.pixelsWide > 0 else { return image?.size }
        return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
    }

    var body: some View {
        GeometryReader { geo in
            let rect = tetherFit(pixels, in: geo.size)
            ZStack {
                if let image, let pixels {
                    if let zoom {
                        let c = centred(zoom, pixels, geo.size)
                        Image(nsImage: image).resizable()
                            .frame(width: pixels.width, height: pixels.height)
                            .position(x: geo.size.width / 2 + (0.5 - c.x) * pixels.width,
                                      y: geo.size.height / 2 + (0.5 - c.y) * pixels.height)
                    } else {
                        Image(nsImage: clipped ?? image).resizable()
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                        if shot.rating == -1 { Color.black.opacity(0.45).frame(width: rect.width, height: rect.height).position(x: rect.midX, y: rect.midY) }
                    }
                } else {
                    Text("No preview for this shot").font(.system(size: 13)).foregroundStyle(TetherTheme.text3)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 4).onChanged { value in
                guard let z = zoom, let pixels else { return }
                let base = dragBase ?? z
                dragBase = base
                zoom = centred(CGPoint(x: base.x - value.translation.width / pixels.width,
                                       y: base.y - value.translation.height / pixels.height), pixels, geo.size)
            }.onEnded { _ in dragBase = nil })
            .onTapGesture { point in
                tether.keepReviewOpen()
                if zoom != nil {
                    zoom = nil
                } else if rect.width > 0, rect.contains(point) {
                    zoom = CGPoint(x: (point.x - rect.minX) / rect.width, y: (point.y - rect.minY) / rect.height)
                }
            }
        }
        .task(id: shot.files.count) {
            let files = shot.files
            guard !files.isEmpty else { return }
            full = await Task.detached { TetherImages.quickest(files) }.value
            if let sharper = await Task.detached(operation: { TetherImages.sharpest(files) }).value { full = sharper }
        }
        .task(id: "\(showClipping)\(shot.files.count)") {
            guard showClipping else { clipped = nil; return }
            let files = shot.files, preview = shot.preview
            clipped = await Task.detached { () -> NSImage? in
                guard let base = files.first.flatMap({ TetherImages.thumbnail($0, side: 2400) }) ?? preview else { return nil }
                return ProcessedLiveview.applyEffects(base, zebra: true, peaking: false)
            }.value
        }
    }

    /// Stops the picture's edge at the pane's edge.
    private func centred(_ point: CGPoint, _ pixels: CGSize, _ pane: CGSize) -> CGPoint {
        func clamp(_ v: CGFloat, _ whole: CGFloat, _ view: CGFloat) -> CGFloat {
            let half = min(0.5, view / whole / 2)
            return min(1 - half, max(half, v))
        }
        return CGPoint(x: clamp(point.x, pixels.width, pane.width), y: clamp(point.y, pixels.height, pane.height))
    }
}

struct TetherFilmstrip: View {
    @ObservedObject var tether: TetherSession

    /// Always the same height, so the picture does not jump on the first shot.
    var body: some View {
        Group {
            if tether.shots.isEmpty {
                Text("Your shots will appear here")
                    .font(.system(size: 12)).foregroundStyle(TetherTheme.text3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(tether.shots) { shot in
                            Button { tether.review(shot.id) } label: { thumb(shot) }
                                .buttonStyle(.plain)
                                .contextMenu { menu(shot) }
                                .onDrag { shot.files.last.flatMap { NSItemProvider(contentsOf: $0) } ?? NSItemProvider() }
                                .transition(.scale(scale: 0.85).combined(with: .opacity))
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .animation(.easeOut(duration: 0.2), value: tether.shots.map(\.id))
                }
            }
        }
        .frame(height: 76)
        .background(TetherTheme.canvas)
        .overlay(alignment: .top) { Rectangle().fill(TetherTheme.line).frame(height: 1) }
    }

    @ViewBuilder private func menu(_ shot: TetherShot) -> some View {
        if let file = shot.files.first {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(shot.files) }
            Button("Open") { NSWorkspace.shared.open(file) }
            Divider()
        }
        Button(tether.ghostShotID == shot.id ? "Remove Overlay" : "Lay Over Liveview") {
            tether.ghostShotID = tether.ghostShotID == shot.id ? nil : shot.id
        }
        if !shot.files.isEmpty {
            Button("Move to Trash") { tether.trash(shot.id) }
        }
    }

    private func badge(_ shot: TetherShot) -> String? {
        let kinds = shot.files.map { $0.pathExtension.uppercased() }
        return kinds.isEmpty ? nil : kinds.sorted().reversed().joined(separator: "+")
    }

    private func thumb(_ shot: TetherShot) -> some View {
        let picked = tether.reviewShotID == shot.id
        return ZStack {
            RoundedRectangle(cornerRadius: 3).fill(TetherTheme.raised)
            if let p = shot.preview {
                Image(nsImage: p).resizable().aspectRatio(contentMode: .fill)
                    .frame(width: 90, height: 60)
                    .opacity(shot.isStillArriving ? 0.5 : 1)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            } else {
                Text(shot.files.first?.pathExtension ?? "")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(TetherTheme.text3)
            }
            if shot.isStillArriving { ProgressView().controlSize(.small) }
            if shot.failed {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(TetherTheme.accent)
            }
            if let badge = badge(shot) {
                Text(badge)
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(TetherTheme.text)
                    .padding(.horizontal, 3).padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 2).fill(Color.black.opacity(0.6)))
                    .padding(3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
            if shot.rating > 0 {
                HStack(spacing: 1) {
                    Image(systemName: "star.fill").font(.system(size: 7))
                    Text("\(shot.rating)").font(.system(size: 8, weight: .semibold))
                }
                .foregroundStyle(TetherTheme.accent)
                .padding(.horizontal, 3).padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 2).fill(Color.black.opacity(0.6)))
                .padding(3)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            } else if shot.rating == -1 {
                Color.black.opacity(0.5).clipShape(RoundedRectangle(cornerRadius: 3))
                Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).foregroundStyle(TetherTheme.text2)
            }
        }
        .frame(width: 90, height: 60)
        .overlay(RoundedRectangle(cornerRadius: 3).stroke(picked ? TetherTheme.accent : .clear, lineWidth: 2))
    }
}

/// An exposure value in the manner of a viewfinder readout. Scroll over it,
/// click it for the full list, or select it and use the up and down keys.
private struct TetherDial: View {
    let control: XSDKControl
    let state: TetherSession.ControlState?
    let pending: Int?
    let isSelected: Bool
    let isBlocked: Bool
    let select: () -> Void
    let step: (Int) -> Void
    let pick: (Int) -> Void
    @State private var scrolled = 0.0
    @State private var hovering = false
    @State private var showList = false

    private var options: [Int] { state?.options ?? [] }
    private var canChange: Bool { options.count > 1 && !isBlocked }
    private var shown: Int? { pending ?? state?.value }
    private var isEV: Bool { control.id == "ev" }

    var body: some View {
        Button {
            select()
            if canChange { showList.toggle() }
        } label: { face }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .background(ScrollListener { delta in
                scrolled += delta
                if abs(scrolled) >= 12 {
                    step(scrolled > 0 ? 1 : -1)
                    scrolled = 0
                }
            })
            .popover(isPresented: $showList, arrowEdge: .top) { list }
            .help(help)
    }

    private var help: String {
        if state?.value == nil { return "Not available from this camera" }
        return options.count < 2 ? "Set on the camera" : "Scroll to change, or click for the list"
    }

    private var face: some View {
        VStack(spacing: 3) {
            TetherTheme.caption(control.title)
            Text(shown.map(control.label) ?? "–")
                .font(.system(size: 22, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1).minimumScaleFactor(0.6)
            if isEV { meter } else { underline }
        }
        .frame(width: 104, height: 66)
        .background(RoundedRectangle(cornerRadius: 8).fill(hovering && canChange ? TetherTheme.raised : .clear))
        .contentShape(Rectangle())
    }

    private var valueColor: Color {
        if pending != nil { return TetherTheme.text2 }
        if state?.value == nil || options.count < 2 { return TetherTheme.text3 }
        return TetherTheme.text
    }

    private var underline: some View {
        Capsule().fill(isSelected ? TetherTheme.accent : .clear).frame(width: 34, height: 2).frame(height: 7)
    }

    /// Where the value sits on the camera's own compensation range.
    private var meter: some View {
        let index = shown.flatMap { options.firstIndex(of: $0) }
        let fraction = index.map { options.count > 1 ? Double($0) / Double(options.count - 1) : 0.5 } ?? 0.5
        return Canvas { ctx, size in
            let ticks = 7
            for i in 0..<ticks {
                let x = size.width * Double(i) / Double(ticks - 1)
                var p = Path()
                p.move(to: CGPoint(x: x, y: i == ticks / 2 ? 0 : 2))
                p.addLine(to: CGPoint(x: x, y: size.height))
                ctx.stroke(p, with: .color(TetherTheme.text3), lineWidth: 1)
            }
            let x = size.width * fraction
            ctx.fill(Path(roundedRect: CGRect(x: x - 1.5, y: 0, width: 3, height: size.height), cornerRadius: 1),
                     with: .color(isSelected ? TetherTheme.accent : TetherTheme.text))
        }
        .frame(width: 72, height: 7)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(options, id: \.self) { value in
                        Button {
                            pick(value)
                            showList = false
                        } label: {
                            Text(control.label(value))
                                .font(.system(size: 13, weight: value == shown ? .semibold : .regular))
                                .monospacedDigit()
                                .foregroundStyle(value == shown ? TetherTheme.accent : TetherTheme.text)
                                .frame(maxWidth: .infinity).frame(height: 26)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(value)
                    }
                }
                .padding(.vertical, 6)
            }
            .frame(width: 112, height: min(280, CGFloat(options.count) * 26 + 12))
            .onAppear { if let shown { proxy.scrollTo(shown, anchor: .center) } }
        }
    }
}

// MARK: - Inspector

/// RGB curves that add up to white where channels agree, with thirds rules
/// and a lit corner when shadows or highlights clip.
/// Just the picture, so a new frame touches nothing else.
/// The liveview layer, shown as it is: a new frame touches nothing in SwiftUI.
private struct TetherLiveImage: NSViewRepresentable {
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

private struct TetherFPSLabel: View {
    @ObservedObject var pulse: TetherPulse

    var body: some View {
        if pulse.fps > 0 {
            Text(String(format: "%.0f fps", pulse.fps))
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(TetherTheme.text3)
        }
    }
}

/// Histogram or waveform, a click apart.
private struct TetherScopes: View {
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
private struct TetherMicMeter: View {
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

private struct TetherPulseHistogram: View {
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

private struct TetherHistogram: View {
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
private struct TetherToneRow: View {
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

private struct TetherMenuRow: View {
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
                        Text("Lock camera controls").font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
                        Spacer()
                        Toggle("", isOn: $tether.lockCamera)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                    }
                    .help("Dials and buttons on the camera stop working while this is on.")
                    rows(available(.camera))
                    if let count = tether.shutterCount { fact("Shutter count", count.formatted()) }
                    if let lens = tether.lensName { fact("Lens", lens) }
                    if let firmware = tether.firmware { fact("Firmware", firmware) }
                    field("Camera name", $tether.cameraName, submit: tether.applyCameraName)
                    HStack {
                        Text("Clock").font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
                        Spacer()
                        Button("Set from Mac") { tether.setClock() }
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(TetherTheme.accent)
                    }
                }
                divider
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
        VStack(spacing: 2) {
            ForEach(list) { control in
                let state = tether.controls[control.id]
                let shown = tether.pending[control.id] ?? state?.value
                Group {
                    if Self.sliders.contains(control.id) {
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

private struct TetherSection<Content: View>: View {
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

// MARK: - Render

/// Draws each state of the window to a PNG, without a camera and without
/// showing anything, so the design can be judged. `FUJI_TETHER_RENDER=<dir>`.
/// `FUJI_TETHER_CHROME=<png>` instead opens the real window for a moment and
/// clicks the top bar through AppKit, to prove the title bar does not eat it.
@MainActor
enum TetherRender {
    /// Set while drawing PNGs, where layers do not reach the bitmap.
    nonisolated(unsafe) static var active = false

    static func run(into folder: String) {
        active = true
        NSApplication.shared.setActivationPolicy(.prohibited)
        let dir = URL(fileURLWithPath: folder)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let photo = ProcessInfo.processInfo.environment["FUJI_TETHER_RENDER_PHOTO"].flatMap { NSImage(contentsOfFile: $0) }
        let height = ProcessInfo.processInfo.environment["FUJI_TETHER_RENDER_HEIGHT"].flatMap(Double.init) ?? 860
        let size = CGSize(width: 1360, height: height)
        if let shot = ProcessInfo.processInfo.environment["FUJI_TETHER_CHROME"] {
            active = false    // a real window: the liveview goes through its layer
            chrome(shot: shot, photo: photo, size: size)
            return
        }
        for scene in TetherDemoScene.allCases {
            let host = NSHostingView(rootView: TetherRoot(tether: .demo(scene, photo: photo)))
            let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -9000, y: -9000), size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            window.orderBack(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.8))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(scene.rawValue).png"))
            window.orderOut(nil)
        }
    }

    /// RunLoop alone would never deliver the activation that makes a window key.
    private static func pump(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let e = NSApplication.shared.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02),
                                                      inMode: .default, dequeue: true) {
                NSApplication.shared.sendEvent(e)
            }
        }
    }

    private static func chrome(shot: String, photo: NSImage?, size: CGSize) {
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.finishLaunching()
        let session = TetherSession.demo(.shooting, photo: photo)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: 120, y: 120), size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = NSHostingView(rootView: TetherRoot(tether: session))
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        pump(1.5)
        print("window is key:", window.isKeyWindow)
        click(window, at: CGPoint(x: 60, y: 88 + 76 / 2))
        pump(0.4)
        print("control: filmstrip click reached SwiftUI:", session.reviewShotID != nil)
        session.reviewShotID = nil
        pump(0.4)
        let spot = CGPoint(x: size.width - 10 - 30 - 30 - 13 - 15, y: window.frame.height - 26)
        print("hit view:", window.contentView?.superview?.hitTest(spot).map { String(describing: type(of: $0)) } ?? "none")
        let before = session.autoReview
        click(window, at: CGPoint(x: size.width - 10 - 30 - 30 - 13 - 15, y: window.frame.height - 26))
        pump(0.4)
        print("autoReview toggled by a click in the title bar:", session.autoReview != before)
        click(window, at: CGPoint(x: size.width - 10 - 30 - 30 - 13 - 15, y: window.frame.height - 26))
        // The window as shown, before the key checks open a review over it.
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", shot]
        try? task.run()
        task.waitUntilExit()
        keys(window, session)
        search(window, size: size, shot: shot)
        extras(session, shot: shot)
        TetherShortcuts.show()
        pump(0.5)
        if let sheet = NSApplication.shared.windows.first(where: { $0.title == "Keyboard Shortcuts" && $0.isVisible }) {
            let t = Process()
            t.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            t.arguments = ["-x", "-o", "-l", "\(sheet.windowNumber)", shot.replacingOccurrences(of: ".png", with: "-keys.png")]
            try? t.run()
            t.waitUntilExit()
            print("shortcut sheet shown:", true)
        } else {
            print("shortcut sheet shown:", false)
        }
        window.orderOut(nil)
    }

    /// The remote answers over HTTP, a QR card is read, the client view opens.
    private static func extras(_ session: TetherSession, shot: String) {
        if let qr = TetherRemote.qr("SKU-4421-B"), let read = TetherCodes.read(qr) {
            print("QR read back:", read)
        } else {
            print("QR read back: nothing")
        }
        var address: String?
        session.startRemote { address = $0 }
        let end = Date().addingTimeInterval(3)
        while address == nil, Date() < end { pump(0.1) }
        pump(0.6)
        if let address, let base = URL(string: address) {
            func get(_ path: String, from root: URL? = nil) -> Data? {
                var result: Data?
                let done = DispatchSemaphore(value: 0)
                let url = path.isEmpty ? (root ?? base) : (root ?? base).appendingPathComponent(path)
                URLSession.shared.dataTask(with: url) { d, r, e in
                    if d == nil { print("  fetch", url.path, "error", e?.localizedDescription ?? "-", (r as? HTTPURLResponse)?.statusCode ?? -1) }
                    result = d; done.signal()
                }.resume()
                let limit = Date().addingTimeInterval(3)
                while done.wait(timeout: .now()) == .timedOut, Date() < limit { pump(0.05) }
                return result
            }
            print("remote page bytes:", get("")?.count ?? -1, "live jpeg bytes:", get("live.jpg")?.count ?? -1,
                  "status:", get("status").flatMap { String(data: $0, encoding: .utf8) } ?? "-")
            var wrong = base
            wrong.deleteLastPathComponent()
            let refused = get("nope/live.jpg", from: wrong).flatMap { String(data: $0, encoding: .utf8) }
            print("wrong key refused:", refused ?? "-", "address:", address)
        } else {
            print("remote did not start")
        }
        session.stopRemote()
        TetherClientWindow.toggle(session)
        pump(1.2)
        if let w = NSApplication.shared.windows.first(where: { $0.title == "Client View" && $0.isVisible }) {
            let t = Process()
            t.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            t.arguments = ["-x", "-o", "-l", "\(w.windowNumber)", shot.replacingOccurrences(of: ".png", with: "-client.png")]
            try? t.run()
            t.waitUntilExit()
            print("client view shown:", true)
            w.close()
        }
    }

    /// Typing in the panel's search field leaves only matching settings.
    private static func search(_ window: NSWindow, size: CGSize, shot: String) {
        // The field sits under the histogram at the top of the panel.
        let point = CGPoint(x: size.width - 146, y: window.frame.height - 52 - 136 - 24)
        click(window, at: point)
        pump(0.3)
        for ch in "iso" {
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, characters: String(ch),
                                        charactersIgnoringModifiers: String(ch), isARepeat: false, keyCode: 0) {
                NSApplication.shared.postEvent(e, atStart: false)
            }
            pump(0.1)
        }
        pump(0.4)
        print("search field took the typing:", (window.firstResponder as? NSTextView)?.string ?? "-")
        let t = Process()
        t.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        t.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", shot.replacingOccurrences(of: ".png", with: "-search.png")]
        try? t.run()
        t.waitUntilExit()
    }

    /// Keys rate and step while reviewing, and leave a text field alone.
    private static func keys(_ window: NSWindow, _ session: TetherSession) {
        func press(_ text: String, code: UInt16) {
            guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: text,
                                           charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { return }
            NSApplication.shared.postEvent(e, atStart: false)
            pump(0.2)
        }
        let first = session.shots[0].id
        session.review(first)
        pump(0.3)
        print("before keys: key window", window.isKeyWindow, "responder", window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil",
              "app active", NSApplication.shared.isActive)
        press("4", code: 21)
        print("key 4 rated the shot:", session.shots[0].rating == 4)
        press("\u{F703}", code: 124)
        print("right arrow moved to the next shot:", session.reviewShotID == session.shots[1].id)
        session.reviewShotID = first
        pump(0.2)
        let count = session.shots.count
        press("\u{7F}", code: 51)
        print("a bare Delete kept the shot:", session.shots.count == count)
        press("\u{1B}", code: 53)
        print("escape closed review:", session.reviewShotID == nil)
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 80, height: 20))
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)
        pump(0.2)
        session.review(first)
        pump(0.2)
        let before = session.shots[0].rating
        window.makeFirstResponder(field)
        pump(0.2)
        press("2", code: 19)
        print("typing in a field left the rating alone:", session.shots[0].rating == before, "field:", field.stringValue)
        field.removeFromSuperview()
    }

    private static func click(_ window: NSWindow, at point: CGPoint) {
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        // The up goes in the queue first: the title bar may track the press.
        if let up = event(.leftMouseUp) { NSApplication.shared.postEvent(up, atStart: false) }
        if let down = event(.leftMouseDown) { NSApplication.shared.sendEvent(down) }
    }
}
