import FujiXSDK
import SwiftUI
import UIKit

/// The macOS app's own SDK layer (FujiXSDK + CFujiXSDK), running on the phone:
/// connect over USB, liveview frames, one shot received. Every SDK call runs on
/// one background queue; the main run loop stays free for ImageCaptureCore.
@MainActor
final class TetherTest: ObservableObject {
    @Published var status = "Not connected"
    @Published var frame: UIImage?
    @Published var fps = 0.0
    @Published var shot: UIImage?
    @Published var shotInfo = ""
    @Published var log: [String] = []
    @Published var connected = false
    @Published var live = false

    private let queue = DispatchQueue(label: "probe.sdk")
    private var camera: XSDKCamera?
    private var running = false

    private func say(_ s: String) { log.insert(s, at: 0); if log.count > 60 { log.removeLast() } }

    func connect() {
        status = "Connecting…"
        queue.async {
            let result: (XSDKCamera?, String) = {
                do {
                    let dir = try FujiXSDK.load(dir: Bundle.main.bundlePath + "/sdk-ios")
                    var count = 0
                    for _ in 0..<8 {
                        count = (try? FujiXSDK.detect(.usb)) ?? 0
                        if count > 0 { break }
                        Thread.sleep(forTimeInterval: 1)
                    }
                    guard count > 0 else { return (nil, "No camera found (loaded from \(dir))") }
                    let cam = XSDKCamera()
                    let info = try cam.open()
                    return (cam, "Connected: \(info)")
                } catch { return (nil, "Connect failed: \(error.localizedDescription)") }
            }()
            Task { @MainActor in
                self.camera = result.0
                self.connected = result.0 != nil
                self.status = result.1
                self.say(result.1)
            }
        }
    }

    func toggleLive() { live ? stopLive() : startLive() }

    func startLive() {
        guard let cam = camera, !running else { return }
        running = true; live = true
        say("Liveview start")
        queue.async {
            do { try cam.startLiveView() } catch {
                Task { @MainActor in self.say("startLiveView: \(error.localizedDescription)"); self.live = false; self.running = false }
                return
            }
            var frames = 0
            var t0 = Date()
            while true {
                let keepGoing = DispatchQueue.main.sync { self.running }
                guard keepGoing else { break }
                if let img = try? cam.nextImage() {
                    if img.kind == .live, let ui = UIImage(data: img.data) {
                        frames += 1
                        let elapsed = Date().timeIntervalSince(t0)
                        let rate = elapsed > 1 ? Double(frames) / elapsed : 0
                        if elapsed > 2 { frames = 0; t0 = Date() }
                        Task { @MainActor in self.frame = ui; if rate > 0 { self.fps = rate } }
                    } else if img.kind != .live {
                        self.deliver(img)
                    }
                } else {
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
            try? cam.stopLiveView()
            Task { @MainActor in self.say("Liveview stopped") }
        }
    }

    func stopLive() { running = false; live = false }

    func shoot() {
        guard let cam = camera else { return }
        say("Shutter")
        let wasLive = live
        if wasLive { stopLive() }
        queue.async {
            do {
                let af = try cam.release()
                Task { @MainActor in self.say("Released (AF status \(af)), waiting for the image") }
                let deadline = Date().addingTimeInterval(20)
                var got = false
                while Date() < deadline && !got {
                    if let img = try? cam.nextImage(), img.kind != .live {
                        self.deliver(img); got = true
                    } else { Thread.sleep(forTimeInterval: 0.2) }
                }
                if !got { Task { @MainActor in self.say("No image arrived in 20 s") } }
            } catch {
                Task { @MainActor in self.say("Release: \(error.localizedDescription)") }
            }
            if wasLive { Task { @MainActor in self.startLive() } }
        }
    }

    nonisolated private func deliver(_ img: (kind: XSDKCamera.ImageKind, name: String, data: Data)) {
        let mb = Double(img.data.count) / 1_048_576
        let ui = UIImage(data: img.data)
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? img.data.write(to: docs.appendingPathComponent(img.name.isEmpty ? "shot.bin" : img.name))
        }
        Task { @MainActor in
            if let ui { self.shot = ui }
            self.shotInfo = String(format: "%@ %@ %.1f MB", "\(img.kind)", img.name, mb)
            self.say("Received " + self.shotInfo)
        }
    }

    func disconnect() {
        stopLive()
        queue.async {
            self.camera?.close()
            Task { @MainActor in self.camera = nil; self.connected = false; self.status = "Disconnected"; self.say("Closed") }
        }
    }
}

struct TetherTestView: View {
    @StateObject private var t = TetherTest()
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(t.status).font(.system(size: 13, weight: .semibold)).lineLimit(2)
            ZStack(alignment: .topTrailing) {
                Rectangle().fill(Color.black)
                if let f = t.frame { Image(uiImage: f).resizable().scaledToFit() }
                if t.live { Text(String(format: "%.1f fps", t.fps)).font(.system(size: 11, weight: .bold)).padding(4).background(.black.opacity(0.6)).foregroundStyle(.white) }
            }
            .aspectRatio(4.0 / 3.0, contentMode: .fit)
            HStack {
                Button(t.connected ? "Disconnect" : "Connect") { t.connected ? t.disconnect() : t.connect() }
                    .buttonStyle(.borderedProminent)
                Button(t.live ? "Stop live" : "Liveview") { t.toggleLive() }.buttonStyle(.bordered).disabled(!t.connected)
                Button("Shoot") { t.shoot() }.buttonStyle(.bordered).disabled(!t.connected)
            }
            if let s = t.shot {
                HStack(alignment: .top) {
                    Image(uiImage: s).resizable().scaledToFit().frame(height: 90)
                    Text(t.shotInfo).font(.system(size: 11, design: .monospaced))
                }
            }
            ScrollView { VStack(alignment: .leading) { ForEach(Array(t.log.enumerated()), id: \.offset) { Text($0.element).font(.system(size: 11, design: .monospaced)) } } }
        }
        .padding()
    }
}
