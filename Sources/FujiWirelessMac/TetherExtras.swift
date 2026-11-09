import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import FujiPTP
import FujiXSDK
import Network
import SwiftUI
import Vision

// Things around the shoot rather than in it: codes read through the lens, a
// phone as a remote, a screen for the client, a waveform.

/// Barcodes and QR codes in a liveview frame.
enum TetherCodes {
    static func read(_ image: NSImage) -> String? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let request = VNDetectBarcodesRequest()
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
        return (request.results ?? []).compactMap(\.payloadStringValue).first { !$0.isEmpty }
    }
}

/// A web page on the local network: liveview, the shutter, AF, and what the
/// camera says, for a phone propped beside a telescope or across a studio.
/// The address carries a random key, and nothing answers without it.
final class TetherRemote: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "fuji.tether.remote")
    private let lock = NSLock()
    private var jpeg = Data()
    private var statusText = "{}"
    let key = String(UUID().uuidString.prefix(8)).lowercased()
    private(set) var port: UInt16 = 0
    var onShoot: (() -> Void)?
    var onFocus: (() -> Void)?
    var isRunning: Bool { listener != nil }

    func update(jpeg: Data?, status: String) {
        lock.lock()
        if let jpeg { self.jpeg = jpeg }
        statusText = status
        lock.unlock()
    }

    func start(ready: @escaping (UInt16?) -> Void) {
        guard listener == nil else { ready(port); return }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: parameters, on: 8765) ?? NWListener(using: parameters) else { ready(nil); return }
        l.newConnectionHandler = { [weak self] c in self?.serve(c) }
        l.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.port = l.port?.rawValue ?? 0
                DispatchQueue.main.async { ready(self?.port) }
            case .failed:
                DispatchQueue.main.async { ready(nil) }
            default: break
            }
        }
        listener = l
        l.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func serve(_ c: NWConnection) {
        c.start(queue: queue)
        c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let head = String(data: data, encoding: .utf8)?.split(separator: "\r\n").first else { c.cancel(); return }
            let parts = head.split(separator: " ")
            let path = parts.count > 1 ? String(parts[1]) : "/"
            self.answer(path, on: c)
        }
    }

    private func answer(_ path: String, on c: NWConnection) {
        let base = "/r/\(key)"
        func send(_ type: String, _ body: Data, code: String = "200 OK") {
            var head = "HTTP/1.1 \(code)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
            head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
            c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
        }
        lock.lock(); let frame = jpeg, status = statusText; lock.unlock()
        switch path.split(separator: "?").first.map(String.init) ?? path {
        case base, base + "/": send("text/html; charset=utf-8", Data(Self.page(base).utf8))
        case base + "/live.jpg": send("image/jpeg", frame)
        case base + "/status": send("application/json", Data(status.utf8))
        case base + "/shoot":
            DispatchQueue.main.async { self.onShoot?() }
            send("application/json", Data("{\"ok\":true}".utf8))
        case base + "/af":
            DispatchQueue.main.async { self.onFocus?() }
            send("application/json", Data("{\"ok\":true}".utf8))
        default: send("text/plain", Data("Not here".utf8), code: "404 Not Found")
        }
    }

    private static func page(_ base: String) -> String {
        """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
        <meta name="apple-mobile-web-app-capable" content="yes"><title>Remote</title>
        <style>
        :root{color-scheme:dark}body{margin:0;background:#111;color:#eee;font:15px -apple-system,system-ui;display:flex;flex-direction:column;height:100vh}
        #live{width:100%;flex:1;object-fit:contain;background:#000;min-height:0}
        #bar{display:flex;align-items:center;justify-content:space-between;padding:14px 22px calc(14px + env(safe-area-inset-bottom))}
        #status{color:#aaa;font-size:13px;line-height:1.4}
        button{border:0;font:inherit;color:#111}
        #af{width:58px;height:58px;border-radius:29px;background:#333;color:#eee;font-weight:600}
        #shoot{width:78px;height:78px;border-radius:39px;background:#eee;box-shadow:0 0 0 4px #111,0 0 0 6px #eee}
        #shoot:active{transform:scale(.94)}
        </style></head><body>
        <img id="live" alt="">
        <div id="bar"><button id="af">AF</button><div id="status">Connecting</div><button id="shoot" aria-label="Shutter"></button></div>
        <script>
        const b='\(base)';let busy=false;
        async function frame(){if(busy)return;busy=true;try{const r=await fetch(b+'/live.jpg?'+Date.now());
          const u=URL.createObjectURL(await r.blob());const i=document.getElementById('live');const o=i.src;i.src=u;if(o)URL.revokeObjectURL(o);}catch(e){}busy=false;}
        async function status(){try{const s=await (await fetch(b+'/status')).json();
          document.getElementById('status').innerHTML=[s.camera,s.exposure,s.battery,s.extra].filter(x=>x).join('<br>');}catch(e){}}
        document.getElementById('shoot').onclick=()=>fetch(b+'/shoot');
        document.getElementById('af').onclick=()=>fetch(b+'/af');
        setInterval(frame,200);setInterval(status,1000);frame();status();
        </script></body></html>
        """
    }

    /// The address a phone on the same network can reach.
    static func address(wireless: Bool) -> String? {
        for interface in wireless ? ["ap1", "en0"] : ["en0", "en1", "en2"] {
            if let a = FujiNetwork.addresses(of: interface).first(where: { !$0.hasPrefix("169.254") && $0 != "192.168.78.1" }) { return a }
        }
        return nil
    }

    static func qr(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let out = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
    }
}

/// The remote's address as a QR code to point a phone at.
@MainActor
enum TetherRemotePanel {
    private static var panel: NSPanel?

    static func show(_ tether: TetherSession) {
        tether.startRemote { url in
            panel?.close()
            let view = VStack(spacing: 14) {
                if let url {
                    if let qr = TetherRemote.qr(url) { Image(nsImage: qr).interpolation(.none) }
                    Text(url).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    Text(tether.isUSB ? "A phone on the same Wi-Fi as this Mac." : "A phone joined to the camera network, \(tether.hotspot.name ?? "GFX Tether").")
                        .font(.system(size: 11)).foregroundStyle(TetherTheme.text2)
                    Button("Stop Remote") { tether.stopRemote(); panel?.close() }
                } else {
                    Text("The remote could not start: no network address, or the port is taken.")
                        .font(.system(size: 12)).foregroundStyle(TetherTheme.text2).frame(width: 260)
                }
            }
            .padding(24)
            .background(TetherTheme.panel)
            .preferredColorScheme(.dark)
            let host = NSHostingView(rootView: view)
            let p = NSPanel(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.titled, .closable, .utilityWindow],
                            backing: .buffered, defer: false)
            p.title = "Phone Remote"
            p.contentView = host
            p.isReleasedWhenClosed = false
            p.center()
            panel = p
            p.makeKeyAndOrderFront(nil)
        }
    }
}

extension TetherSession {
    func startRemote(_ ready: @escaping (String?) -> Void) {
        remote.onShoot = { [weak self] in self?.shoot() }
        remote.onFocus = { [weak self] in self?.autofocus() }
        let wireless = !isUSB
        remote.start { [weak self] port in
            guard let self, let port, let address = TetherRemote.address(wireless: wireless) else { ready(nil); return }
            self.feedRemote()
            ready("http://\(address):\(port)/r/\(self.remote.key)")
        }
    }

    func stopRemote() { remote.stop() }

    /// The frame and the readings, a few times a second, for the phone.
    private func feedRemote() {
        Task { [weak self] in
            while let self, self.remote.isRunning {
                let image = self.live.image
                let c = self.controls
                func label(_ id: String) -> String {
                    guard let control = (XSDKControl.all + XSDKControl.movieAll).first(where: { $0.id == id }), let v = c[id]?.value else { return "–" }
                    return control.label(v)
                }
                let ids = self.isMovie ? ["mshutter", "maperture", "miso"] : ["shutter", "aperture", "iso"]
                let status: [String: String] = [
                    "camera": self.phase == .idle ? "Not connected" : (self.recording == .recording ? "Recording" : "Ready"),
                    "exposure": ids.map(label).joined(separator: "  "),
                    "battery": self.battery.map { "Battery \($0)%" } ?? "",
                    "extra": self.run.map { "Sequence \($0.done)/\($0.total)" } ?? "",
                ]
                let json = (try? JSONSerialization.data(withJSONObject: status)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                let jpeg = await Task.detached { image.flatMap { TetherRemote.encode($0) } }.value
                self.remote.update(jpeg: jpeg, status: json)
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }
}

extension TetherRemote {
    static func encode(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.6,
                                                 kCGImageDestinationImageMaxPixelSize: 1280] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}

/// The newest shot, alone and large, for whoever is watching the shoot: on a
/// second screen when there is one.
@MainActor
enum TetherClientWindow {
    private static var window: NSWindow?

    static var isOpen: Bool { window?.isVisible == true }

    static func toggle(_ tether: TetherSession) {
        if let w = window, w.isVisible { w.close(); return }
        let screen = NSScreen.screens.count > 1 ? NSScreen.screens.last! : NSScreen.main!
        let w = NSWindow(contentRect: screen.visibleFrame.insetBy(dx: 80, dy: 80), styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "Client View"
        w.titlebarAppearsTransparent = true
        w.backgroundColor = .black
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: TetherClientView(tether: tether))
        w.setFrame(screen.visibleFrame, display: true)
        w.makeKeyAndOrderFront(nil)
        if NSScreen.screens.count > 1 { w.toggleFullScreen(nil) }
        window = w
    }
}

private struct TetherClientView: View {
    @ObservedObject var tether: TetherSession
    @State private var sharp: NSImage?

    private var shot: TetherShot? {
        tether.reviewShotID.flatMap { id in tether.shots.first { $0.id == id } } ?? tether.shots.first
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            if let image = sharp ?? shot?.preview {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).padding(24)
            } else {
                Text("Waiting for the first picture").font(.system(size: 18)).foregroundStyle(.gray)
            }
            if let shot, shot.rating != 0 {
                HStack(spacing: 4) {
                    if shot.rating < 0 {
                        Image(systemName: "xmark.circle")
                    } else {
                        ForEach(0..<shot.rating, id: \.self) { _ in Image(systemName: "star.fill") }
                    }
                }
                .font(.system(size: 16)).foregroundStyle(TetherTheme.accent)
                .padding(10).background(Capsule().fill(Color.black.opacity(0.6))).padding(30)
            }
        }
        .task(id: "\(shot?.id.uuidString ?? "")\(shot?.files.count ?? 0)") {
            sharp = nil
            guard let files = shot?.files, !files.isEmpty else { return }
            sharp = await Task.detached { TetherImages.quickest(files) }.value
        }
    }
}

/// Luminance by column: where in the frame the brights and darks sit.
struct TetherWaveform: View {
    let image: NSImage?

    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black.opacity(0.55)))
            for f in [0.25, 0.5, 0.75] {
                var rule = Path()
                rule.move(to: CGPoint(x: 0, y: size.height * f))
                rule.addLine(to: CGPoint(x: size.width, y: size.height * f))
                ctx.stroke(rule, with: .color(.white.opacity(0.08)), lineWidth: 1)
            }
            guard let columns = Self.columns(image) else { return }
            let cw = size.width / Double(columns.count)
            for (x, bins) in columns.enumerated() {
                for (y, n) in bins.enumerated() where n > 0 {
                    let alpha = min(1, Double(n) / 6)
                    ctx.fill(Path(CGRect(x: Double(x) * cw, y: size.height * (1 - Double(y + 1) / 64), width: cw, height: size.height / 64)),
                             with: .color(Color(red: 0.6, green: 1, blue: 0.7).opacity(alpha * 0.85)))
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    static func columns(_ image: NSImage?) -> [[Int]]? {
        guard let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = 160, h = 90
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return nil }
        let px = data.bindMemory(to: UInt8.self, capacity: w * h)
        var out = [[Int]](repeating: [Int](repeating: 0, count: 64), count: w)
        for y in 0..<h { for x in 0..<w { out[x][Int(px[y * w + x]) / 4] += 1 } }
        return out
    }
}
