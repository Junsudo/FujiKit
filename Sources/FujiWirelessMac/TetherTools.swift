import AppKit
import FujiPTP
import FujiXSDK
import ImageIO
import SwiftUI

// The parts of the window that work on what the camera already sent or will
// send: keys, the scroll wheel, crops, sequences, presets, and the review
// loader.

/// How this copy of the app reaches the camera. One binary, two bundles: the
/// USB one must not touch the Mac's network at all.
enum TetherLink {
    case wireless, usb

    static let current: TetherLink = {
        let chosen = ProcessInfo.processInfo.environment["FUJI_LINK"]
            ?? Bundle.main.object(forInfoDictionaryKey: "FujiLink") as? String
        return chosen == "usb" ? .usb : .wireless
    }()

    var appName: String { self == .usb ? "Fuji USB" : "Fuji Wireless" }
}

/// Keys go through a monitor and not through hidden buttons with shortcuts:
/// those fire while a text field is being typed in, so an arrow in the Artist
/// field would change the camera's shutter speed.
struct TetherKeys: NSViewRepresentable {
    let handle: (NSEvent) -> Bool

    final class Coordinator {
        var handle: (NSEvent) -> Bool
        var monitor: Any?
        init(handle: @escaping (NSEvent) -> Bool) { self.handle = handle }
    }

    func makeCoordinator() -> Coordinator { Coordinator(handle: handle) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view] event in
            guard let window = view?.window, event.window === window, window.isKeyWindow,
                  !(window.firstResponder is NSText),
                  event.modifierFlags.intersection([.control]).isEmpty,
                  // ⌘ belongs to the menus, except ⌘⌫, which the menus do not have.
                  !event.modifierFlags.contains(.command) || [51, 117].contains(event.keyCode) else { return event }
            return coordinator.handle(event) ? nil : event
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) { context.coordinator.handle = handle }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }
}

/// The scroll wheel over the picture turns the focus ring.
struct TetherFocusWheel: NSViewRepresentable {
    let isActive: Bool
    let turn: (Int) -> Void

    final class Coordinator {
        var isActive = true
        var turn: (Int) -> Void
        var monitor: Any?
        var travel = 0.0
        init(turn: @escaping (Int) -> Void) { self.turn = turn }
    }

    final class PassThrough: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeCoordinator() -> Coordinator { Coordinator(turn: turn) }

    func makeNSView(context: Context) -> NSView {
        let view = PassThrough()
        let coordinator = context.coordinator
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak view] event in
            guard let view, event.window === view.window, coordinator.isActive,
                  view.bounds.contains(view.convert(event.locationInWindow, from: nil)) else { return event }
            // A wheel notch is a step; a trackpad gets there over a few points.
            coordinator.travel += event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 8 : event.scrollingDeltaY
            let steps = Int(coordinator.travel)
            if steps != 0 {
                coordinator.travel -= Double(steps)
                coordinator.turn(-steps)
            }
            return nil
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.isActive = isActive
        context.coordinator.turn = turn
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }
}

func tetherFit(_ size: CGSize?, in box: CGSize, inset: CGFloat = 16) -> CGRect {
    guard let size, size.width > 0, size.height > 0 else { return .zero }
    let scale = min((box.width - inset * 2) / size.width, (box.height - inset * 2) / size.height)
    let w = size.width * scale, h = size.height * scale
    return CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
}

/// Darkens what a crop would cut off.
struct TetherCropOverlay: View {
    let ratio: CGFloat
    let label: String

    var body: some View {
        GeometryReader { geo in
            let inner = tetherFit(CGSize(width: ratio, height: 1), in: geo.size, inset: 0)
            ZStack(alignment: .topLeading) {
                Path { p in
                    p.addRect(CGRect(origin: .zero, size: geo.size))
                    p.addRect(inner)
                }
                .fill(Color.black.opacity(0.62), style: FillStyle(eoFill: true))
                Rectangle().stroke(Color.white.opacity(0.5), lineWidth: 0.5)
                    .frame(width: inner.width, height: inner.height)
                    .offset(x: inner.minX, y: inner.minY)
                Text(label)
                    .font(.system(size: 10, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(Color.white.opacity(0.75))
                    .offset(x: inner.minX + 7, y: inner.minY + 5)
            }
        }
        .allowsHitTesting(false)
    }
}

/// What a running sequence or long exposure is doing, in place of the focus control.
struct TetherRunPill: View {
    @ObservedObject var tether: TetherSession

    private func title(_ run: TetherRun) -> String {
        switch run.plan.kind {
        case .interval: return "Interval"
        case .exposure: return "Exposure bracket"
        case .focus: return "Focus stack"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            if let run = tether.run {
                Text(title(run)).font(.system(size: 12, weight: .semibold)).foregroundStyle(TetherTheme.text)
                ProgressView(value: Double(run.done), total: Double(max(1, run.total)))
                    .progressViewStyle(.linear).tint(TetherTheme.accent).frame(width: 120)
                Text("\(run.done) / \(run.total)").font(.system(size: 12)).monospacedDigit().foregroundStyle(TetherTheme.text2)
                if let end = tether.sequenceBulbEnds {
                    Image(systemName: "timer").font(.system(size: 11)).foregroundStyle(TetherTheme.accent)
                    Text(timerInterval: Date()...max(Date(), end), countsDown: true)
                        .font(.system(size: 12)).monospacedDigit().foregroundStyle(TetherTheme.text2)
                }
                stop { tether.stopSequence() }
            } else if let end = tether.bulbEnds {
                Image(systemName: "timer").font(.system(size: 12)).foregroundStyle(TetherTheme.accent)
                Text("Exposing").font(.system(size: 12, weight: .semibold)).foregroundStyle(TetherTheme.text)
                Text(timerInterval: Date()...max(Date(), end), countsDown: true)
                    .font(.system(size: 12)).monospacedDigit().foregroundStyle(TetherTheme.text2)
                stop { tether.stopBulb() }
            }
        }
        .padding(.horizontal, 14).frame(height: 36)
        .background(Capsule().fill(TetherTheme.panel.opacity(0.94)))
        .overlay(Capsule().stroke(TetherTheme.line))
    }

    private func stop(_ action: @escaping () -> Void) -> some View {
        Button("Stop", action: action)
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .semibold)).foregroundStyle(TetherTheme.accent)
    }
}

/// A number with a minus and a plus, in the inspector's row form.
struct TetherStepperRow: View {
    let name: String
    let shown: String
    let down: () -> Void
    let up: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text(name).font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
            Spacer(minLength: 8)
            button("minus", down)
            Text(shown).font(.system(size: 12, weight: .medium)).monospacedDigit()
                .foregroundStyle(TetherTheme.text).frame(minWidth: 56)
            button("plus", up)
        }
        .frame(height: 26)
    }

    private func button(_ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 9, weight: .bold))
                .foregroundStyle(TetherTheme.text2)
                .frame(width: 22, height: 20)
                .background(RoundedRectangle(cornerRadius: 5).fill(TetherTheme.control))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct TetherSequencePanel: View {
    @ObservedObject var tether: TetherSession

    private func name(_ kind: FujiSequencePlan.Kind) -> String {
        switch kind {
        case .interval: return "Interval"
        case .exposure: return "Bracket"
        case .focus: return "Stack"
        }
    }

    private var duration: String? {
        guard tether.plan.kind == .interval else { return nil }
        let total = (tether.plan.frames - 1) * tether.plan.period + tether.plan.bulbSeconds
            + tether.plan.darkFrames * (tether.plan.bulbSeconds + 3)
        return "About \(total / 3600 > 0 ? "\(total / 3600) h " : "")\(total % 3600 / 60) min \(total % 60) s"
    }

    /// 0 (off), then 5 s steps to a minute, 15 s to five, a minute after that.
    static func bulbStep(_ now: Int, _ direction: Int) -> Int {
        let ladder = [0] + Array(stride(from: 5, through: 60, by: 5)) + Array(stride(from: 75, through: 300, by: 15))
            + Array(stride(from: 360, through: 1800, by: 60))
        let i = ladder.firstIndex { $0 >= now } ?? ladder.count - 1
        return ladder[min(ladder.count - 1, max(0, i + direction))]
    }

    private func clock(_ s: Int) -> String { s < 60 ? "\(s) s" : "\(s / 60) min\(s % 60 == 0 ? "" : " \(s % 60) s")" }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 2) {
                ForEach(FujiSequencePlan.Kind.allCases, id: \.self) { kind in
                    let on = tether.plan.kind == kind
                    Button { tether.plan.kind = kind } label: {
                        Text(name(kind)).font(.system(size: 11, weight: .medium))
                            .foregroundStyle(on ? TetherTheme.text : TetherTheme.text3)
                            .frame(maxWidth: .infinity).frame(height: 24)
                            .background(RoundedRectangle(cornerRadius: 5).fill(on ? TetherTheme.control : .clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 7).fill(TetherTheme.canvas))
            .padding(.bottom, 4)
            TetherStepperRow(name: "Frames", shown: "\(tether.plan.frames)",
                             down: { tether.plan.frames = max(tether.plan.kind == .exposure ? 3 : 2, tether.plan.frames - (tether.plan.kind == .exposure ? 2 : 1)) },
                             up: { tether.plan.frames = min(999, tether.plan.frames + (tether.plan.kind == .exposure ? 2 : 1)) })
            switch tether.plan.kind {
            case .interval:
                TetherStepperRow(name: "Every", shown: clock(tether.plan.seconds),
                                 down: { tether.plan.seconds = max(2, tether.plan.seconds - (tether.plan.seconds > 60 ? 30 : tether.plan.seconds > 10 ? 5 : 1)) },
                                 up: { tether.plan.seconds = min(3600, tether.plan.seconds + (tether.plan.seconds >= 60 ? 30 : tether.plan.seconds >= 10 ? 5 : 1)) })
                // Long exposures for the night sky, held open by the app.
                TetherStepperRow(name: "Bulb", shown: tether.plan.bulbSeconds == 0 ? "Off" : clock(tether.plan.bulbSeconds),
                                 down: { tether.plan.bulbSeconds = Self.bulbStep(tether.plan.bulbSeconds, -1) },
                                 up: { tether.plan.bulbSeconds = Self.bulbStep(tether.plan.bulbSeconds, 1) })
                TetherStepperRow(name: "Dark frames", shown: tether.plan.darkFrames == 0 ? "Off" : "\(tether.plan.darkFrames)",
                                 down: { tether.plan.darkFrames = max(0, tether.plan.darkFrames - 1) },
                                 up: { tether.plan.darkFrames = min(50, tether.plan.darkFrames + 1) })
            case .exposure:
                TetherStepperRow(name: "Step", shown: XSDKValues.evLabel(tether.plan.evThirds * 10) + " EV",
                                 down: { tether.plan.evThirds = max(1, tether.plan.evThirds - 1) },
                                 up: { tether.plan.evThirds = min(9, tether.plan.evThirds + 1) })
            case .focus:
                TetherStepperRow(name: "Step", shown: "\(abs(tether.plan.focusStep))",
                                 down: { tether.plan.focusStep = max(1, tether.plan.focusStep - 1) },
                                 up: { tether.plan.focusStep = min(100, tether.plan.focusStep + 1) })
            }
            if let duration {
                Text(duration).font(.system(size: 10)).foregroundStyle(TetherTheme.text3)
            } else if tether.plan.kind == .focus {
                Text("Focus on the nearest point first. Each frame moves further away.")
                    .font(.system(size: 10)).foregroundStyle(TetherTheme.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                if tether.run == nil { tether.startSequence() } else { tether.stopSequence() }
            } label: {
                Text(tether.run == nil ? "Start" : "Stop")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tether.run == nil ? Color.black : TetherTheme.text)
                    .frame(maxWidth: .infinity).frame(height: 28)
                    .background(RoundedRectangle(cornerRadius: 6).fill(tether.run == nil ? TetherTheme.accent : TetherTheme.control))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(tether.run == nil && (tether.isBlocked || tether.isShooting))
            .padding(.top, 6)
        }
    }
}

struct TetherPresetsPanel: View {
    @ObservedObject var tether: TetherSession
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(tether.presets) { preset in
                HStack {
                    Button(preset.name) { tether.apply(preset: preset) }
                        .buttonStyle(.plain)
                        .font(.system(size: 12)).foregroundStyle(TetherTheme.text)
                        .disabled(tether.isBlocked)
                    Spacer()
                    Button { tether.deletePreset(preset) } label: {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(TetherTheme.text3)
                    }
                    .buttonStyle(.plain)
                }
                .frame(height: 24)
            }
            HStack(spacing: 6) {
                TextField("Save current settings as", text: $name)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12)).foregroundStyle(TetherTheme.text)
                    .onSubmit {
                        tether.savePreset(named: name)
                        name = ""
                    }
            }
            .frame(height: 24)
        }
    }
}

/// Everything about a file that comes from the file.
enum TetherImages {
    /// At once: the 4000 pixel JPEG inside a RAF. Developing all 100 MP takes
    /// seconds, so that follows behind it.
    static func quickest(_ files: [URL]) -> NSImage? {
        guard let file = files.first,
              let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                  kCGImageSourceThumbnailMaxPixelSize: 4000,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }

    static func sharpest(_ files: [URL]) -> NSImage? {
        if let ready = files.first(where: { ["JPG", "HEIC"].contains($0.pathExtension.uppercased()) }) {
            return NSImage(contentsOf: ready)
        }
        return files.first.flatMap { thumbnail($0, side: 12000) }
    }

    static func thumbnail(_ url: URL, side: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: side,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }

    /// Shutter, aperture, ISO, as the file records them.
    static func summary(_ url: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let all = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let exif = all[kCGImagePropertyExifDictionary] as? [CFString: Any] else { return nil }
        var parts: [String] = []
        if let t = exif[kCGImagePropertyExifExposureTime] as? Double, t > 0 {
            parts.append(t >= 1 ? String(format: "%.0f s", t) : "1/\(Int((1 / t).rounded()))")
        }
        if let f = exif[kCGImagePropertyExifFNumber] as? Double { parts.append(String(format: f.truncatingRemainder(dividingBy: 1) == 0 ? "f/%.0f" : "f/%.1f", f)) }
        if let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first { parts.append("ISO \(iso)") }
        return parts.isEmpty ? nil : parts.joined(separator: "  ")
    }
}

/// Runs the session's own actions from a file, so a change can be proved on
/// a plugged-in camera without anyone clicking. `FUJI_TETHER_DRIVE=<file>`.
@MainActor
enum TetherDrive {
    static func run(_ tether: TetherSession, path: String) {
        Task {
            let log = path + ".log"
            var text = ""
            func say(_ line: String) {
                text += line + "\n"
                try? text.write(toFile: log, atomically: true, encoding: .utf8)
            }
            func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }
            while true {
                if case .connected = tether.phase { break }
                await wait(0.2)
            }
            say("connected")
            for line in ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n") {
                let w = line.split(separator: " ", maxSplits: 2).map(String.init)
                guard !w.isEmpty, !w[0].hasPrefix("#") else { continue }
                let control = w.count > 1 ? XSDKControl.all.first { $0.id == w[1] } : nil
                switch w[0] {
                case "wait": await wait(Double(w[1]) ?? 1)
                case "shoot": tether.shoot()
                case "nudge": tether.nudgeFocus(steps: Int(w[1]) ?? 1)
                case "af": tether.autofocus()
                case "tap": tether.focus(atX: Double(w[1]) ?? 0.5, y: Double(w[2]) ?? 0.5)
                case "lock": tether.toggle(w[1] == "ae" ? .exposure : w[1] == "af" ? .focus : .whiteBalance)
                case "set":
                    guard let control, let state = tether.controls[control.id],
                          let value = state.options.first(where: { control.label($0) == w[2] }) else { say("no option: \(line)"); continue }
                    tether.set(control, to: value)
                case "plan":
                    tether.plan.kind = FujiSequencePlan.Kind(rawValue: w[1]) ?? .interval
                    tether.plan.frames = Int(w[2]) ?? 3
                case "interval": tether.plan.seconds = Int(w[1]) ?? 3
                case "focusstep": tether.plan.focusStep = Int(w[1]) ?? 4
                case "start": tether.startSequence()
                case "bulb": tether.bulbSeconds = Int(w[1]) ?? 2; tether.startBulb()
                case "target": tether.choose(w[1] == "mac" ? .mac : w[1] == "card" ? .card : .macAndCard)
                case "show":
                    if let control, let v = tether.controls[control.id]?.value { say("show \(control.id) = \(control.label(v)) of \(tether.controls[control.id]?.options.map(control.label) ?? [])") }
                case "preset": tether.savePreset(named: w[1])
                case "apply": if let p = tether.presets.first(where: { $0.name == w[1] }) { tether.apply(preset: p) }
                case "rate": if let id = tether.shots.first?.id { tether.rate(id, Int(w[1]) ?? 3) }
                case "until-idle":
                    while tether.run != nil || tether.transfer != nil { await wait(0.1) }
                case "state":
                    let c = tether.controls
                    say("state frame \(tether.frameSize.map { "\(Int($0.width))x\(Int($0.height))" } ?? "-") afBox \(tether.afBox.map { "\($0.h),\($0.v)" } ?? "-") phase \(tether.phase) fps \(Int(tether.fps)) battery \(tether.battery ?? -1) card \(tether.cardSpace ?? "-") mac \(tether.macSpace ?? "-") shutter \(c["shutter"]?.value ?? 0) ae \(c["ae"]?.value ?? 0) ap \(c["aperture"]?.value ?? 0) ev \(c["ev"]?.value ?? 0) focusmode \(c["focus"]?.value ?? 0) pos \(tether.focusPosition ?? -1) scale \(tether.focusScale?.current ?? -1) locks \(String(describing: tether.locks)) shots \(tether.shots.count) files \(tether.shots.first?.files.map(\.lastPathComponent) ?? []) preview \(tether.shots.first?.preview != nil) banner \(tether.banner?.text ?? "-")")
                case "snap":
                    let task = Process()
                    task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    task.arguments = ["-x", "-o", "-l", "\(NSApplication.shared.windows.first { $0.isVisible }?.windowNumber ?? 0)", w[1]]
                    try? task.run()
                    task.waitUntilExit()
                case "click":
                    // Window coordinates from the bottom left, through the event system.
                    guard let window = NSApplication.shared.windows.first(where: { $0.isVisible }) else { continue }
                    let point = CGPoint(x: Double(w[1]) ?? 0, y: Double(w[2]) ?? 0)
                    func event(_ type: NSEvent.EventType) -> NSEvent? {
                        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                    }
                    if let up = event(.leftMouseUp) { NSApplication.shared.postEvent(up, atStart: false) }
                    if let down = event(.leftMouseDown) { NSApplication.shared.sendEvent(down) }
                case "quit":
                    say("quit")
                    NSApplication.shared.terminate(nil)
                default: say("unknown \(line)")
                }
                say("did \(line)")
            }
        }
    }
}
