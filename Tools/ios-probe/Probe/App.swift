import SwiftUI
import UIKit

@main
struct ProbeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var t = TetherTest()
    var body: some Scene {
        WindowGroup {
            TetherScreen(t: t)
                .task {
                    let args = ProcessInfo.processInfo.arguments
                    if args.contains("--autotest") { t.autotest() }
                    if args.contains("--render") { await Render.run(t) }
                }
        }
    }
}

/// --render: the screens with demo values, as the phone draws them, saved to
/// Documents/render/ to be pulled over the cable and looked at.
@MainActor
enum Render {
    static func run(_ t: TetherTest) async {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let out = docs.appendingPathComponent("render", isDirectory: true)
        try? FileManager.default.removeItem(at: out)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        func shot(_ name: String) async {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if let png = TetherTest.snapshotWindow() { try? png.write(to: out.appendingPathComponent(name + ".png")) }
        }
        func turn(_ o: UIInterfaceOrientationMask) async {
            scene?.requestGeometryUpdate(.iOS(interfaceOrientations: o)) { _ in }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        await turn(.landscapeRight)
        await shot("landscape-connect")
        t.link = .hotspot
        t.problem = TetherTest.Problem(title: "Personal Hotspot is off", steps: [
            "Settings › Personal Hotspot › Allow Others to Join: on",
            "On the camera, join the phone's hotspot (its name and password are on that settings page)",
            "Start wireless tethering on the camera, then tap Connect"])
        await shot("landscape-connect-hotspot")
        t.problem = nil
        t.loadDemo()
        await shot("landscape-live")
        t.renderEditing = .aperture
        await shot("landscape-wheel")
        t.renderEditing = .ae
        await shot("landscape-segments")
        t.renderEditing = nil
        t.display = 2
        await shot("landscape-clean")
        t.display = 0
        t.exposure.ae = 3
        await shot("landscape-live-aperture-priority")
        t.exposure.focus = 1
        await shot("landscape-manual-focus")
        await turn(.portrait)
        await shot("portrait-live")
        t.connected = false; t.link = .usb
        await shot("portrait-connect")
        // The demo with the aids on, drawn by the real pipeline.
        let savedTools = t.tools, savedGuides = t.guides
        t.stopDemo(); t.connected = false
        await turn(.landscapeRight)
        t.startDemo(); t.live = true
        t.tools.peaking = true; t.tools.zebra = true; t.tools.zebraLevel = 0.85
        t.guides.grid = .thirds; t.guides.frame = .scope
        await shot("demo-aids")
        t.showMonitorSettings = true
        await shot("demo-panel")
        t.showMonitorSettings = false
        t.tools = savedTools; t.guides = savedGuides
        t.showHistogram = true
        await shot("demo-histogram")
        t.showHistogram = false
        t.tools = savedTools; t.tools.falseColor = true
        await shot("demo-falsecolor")
        t.tools = savedTools; t.guides = savedGuides
        t.stopDemo()
        try? "done".write(to: out.appendingPathComponent("done.txt"), atomically: true, encoding: .utf8)
    }
}

struct ProbeView: View {
    @State private var text = "Tap Detect to run."
    @State private var headline = "ready"
    @State private var saved = ""
    @State private var running = false
    @State private var watching = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(headline).font(.system(size: 30, weight: .bold))
                    .foregroundStyle(headline.hasPrefix("CAMERA") ? .green : .primary)
                Spacer()
                Button("Network") {
                    text = String(cString: net_probe(Bundle.main.bundlePath + "/sdk-ios"))
                    headline = "network"
                    if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                        try? text.write(to: docs.appendingPathComponent("network.txt"), atomically: true, encoding: .utf8)
                    }
                }
                .buttonStyle(.bordered).disabled(running)
                Button(watching ? "Stop" : "Watch") { watching ? (watching = false) : watch() }
                    .buttonStyle(.bordered).disabled(running)
                Button("Reset auth") { resetAuth() }
                    .buttonStyle(.bordered).disabled(running)
                Button(running ? "…" : "Detect") { run() }
                    .buttonStyle(.borderedProminent).disabled(running)
            }
            HStack {
                if !saved.isEmpty { Text(saved).font(.system(size: 11)).foregroundStyle(.secondary) }
                Spacer()
                Button("Copy log") { UIPasteboard.general.string = (saved.isEmpty ? "" : saved + "\n\n") + text }
                    .font(.system(size: 13, weight: .medium))
            }
            ScrollView {
                Text(text).font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding()
    }

    /// Clears the ImageCaptureCore authorization. Detect is left to the button.
    func resetAuth() {
        ic_reset()
        headline = "reset…"
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            saved = String(cString: ic_reset_result())
            headline = "reset done, tap Detect"
        }
    }

    /// Every 0.5 s: USB devices in the IORegistry and devices ImageCaptureCore
    /// holds. Logs each change with the time, so plugging and unplugging shows
    /// whether iOS ever brings the camera up.
    func watch() {
        watching = true
        headline = "watching"
        let t0 = Date()
        var lines: [String] = []
        func add(_ s: String) {
            lines.append(String(format: "[%6.1fs] ", Date().timeIntervalSince(t0)) + s)
            text = lines.reversed().joined(separator: "\n")
            if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                try? lines.joined(separator: "\n").write(to: docs.appendingPathComponent("watch.txt"), atomically: true, encoding: .utf8)
            }
        }
        ic_start()
        add("watch started: plug and unplug the cable now")
        Task {
            var lastIO = -2, lastIC = -2
            while watching {
                let io = await Task.detached { Int(io_count()) }.value
                let ic = Int(ic_count())
                if io != lastIO || ic != lastIC {
                    add("USB devices \(io), ImageCaptureCore devices \(ic)")
                    lastIO = io; lastIC = ic
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            add("watch stopped")
            headline = "ready"
        }
    }

    func run() {
        guard !running else { return }
        running = true
        headline = "running…"
        text = "Running…"
        Task {
            let dir = Bundle.main.bundlePath + "/sdk-ios"
            // Off the main thread: the SDK's USB list fills on the main run loop.
            // Authorization first: it is per app, so the SDK's own browser
            // inherits it when Detect runs afterwards.
            let io = await Task.detached { String(cString: io_probe()) }.value
            // ImageCaptureCore on the main thread, run loop left free for 20 s.
            ic_start()
            // Go on as soon as the camera is listed (it usually is within a second).
            for _ in 0..<80 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if ic_found() != 0 { break }
            }
            let ic = String(cString: ic_report())
            let sdk = await Task.detached { String(cString: fx_probe(dir)) }.value
            let result = "=== USB bus (IORegistry) ===\n" + io + "\n\n=== ICDeviceBrowser (main thread) ===\n" + ic + "\n\n=== Fuji SDK ===\n" + sdk
            var count = 0
            for line in result.split(separator: "\n") where line.contains("count") {
                if let n = line.split(separator: " ").last.flatMap({ Int($0) }) { count = max(count, n) }
            }
            text = result
            headline = count > 0 ? "CAMERA SEEN (\(count))" : "no camera (count 0)"
            if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                try? result.write(to: docs.appendingPathComponent("probe.txt"), atomically: true, encoding: .utf8)
                saved = "saved to Documents/probe.txt"
            }
            running = false
        }
    }
}
