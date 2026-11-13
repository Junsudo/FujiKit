import SwiftUI

@main
struct ProbeApp: App {
    var body: some Scene {
        WindowGroup {
            TabView {
                TetherTestView().tabItem { Label("Tether", systemImage: "camera") }
                ProbeView().tabItem { Label("Probe", systemImage: "stethoscope") }
            }
        }
    }
}

struct ProbeView: View {
    @State private var text = "Tap Detect to run."
    @State private var headline = "ready"
    @State private var saved = ""
    @State private var running = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(headline).font(.system(size: 30, weight: .bold))
                    .foregroundStyle(headline.hasPrefix("CAMERA") ? .green : .primary)
                Spacer()
                Button(running ? "…" : "Detect") { run() }
                    .buttonStyle(.borderedProminent).disabled(running)
            }
            if !saved.isEmpty { Text(saved).font(.system(size: 11)).foregroundStyle(.secondary) }
            ScrollView {
                Text(text).font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding()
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
            try? await Task.sleep(nanoseconds: 20_000_000_000)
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
