import AppKit
import CoreImage.CIFilterBuiltins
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
        case .falseColor: return "paintpalette"
        case .mono: return "circle.lefthalf.filled"
        case .meter: return "gauge.with.dots.needle.33percent"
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

struct PressStyle: ButtonStyle {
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

struct SearchPulse: View {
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
