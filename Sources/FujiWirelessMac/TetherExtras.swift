import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import FujiPTP
import FujiXSDK
import SwiftUI
import Vision

// Things around the shoot rather than in it: codes read through the lens, a
// screen for the client, a waveform.

/// Barcodes and QR codes in a liveview frame.
enum TetherCodes {
    static func read(_ image: NSImage) -> String? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let request = VNDetectBarcodesRequest()
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
        return (request.results ?? []).compactMap(\.payloadStringValue).first { !$0.isEmpty }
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
