import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import FujiPTP
import SwiftUI

// Picture aids drawn over or beside the tether preview.

/// Rule-of-thirds — 2 vertical + 2 horizontal lines, dividing the frame in
/// thirds. This is what the camera body shows on its own LCD when Grid ON.
enum TetherGrid: String, CaseIterable, Identifiable {
    case thirds, quarters, diagonal, golden
    var id: String { rawValue }
    var label: String {
        switch self {
        case .thirds: return "Thirds"
        case .quarters: return "4 × 4"
        case .diagonal: return "Diagonals"
        case .golden: return "Golden ratio"
        }
    }
}

enum TetherGridColor: String, CaseIterable, Identifiable {
    case white, yellow, green, red
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    var color: Color {
        switch self {
        case .white: return .white
        case .yellow: return Color(red: 1, green: 0.86, blue: 0.2)
        case .green: return Color(red: 0.3, green: 1, blue: 0.45)
        case .red: return Color(red: 1, green: 0.3, blue: 0.25)
        }
    }
}

/// The chosen composition grid: a solid line with a dark edge, so it reads on
/// a white wall and on a night sky alike.
struct TetherGridOverlay: View {
    let style: TetherGrid
    var color: TetherGridColor = .white

    var body: some View {
        ZStack {
            lines.stroke(Color.black.opacity(0.5), lineWidth: 3.5)
            lines.stroke(color.color.opacity(0.95), lineWidth: 1.5)
        }
    }

    private var lines: some Shape { GridLines(style: style) }
}

private struct GridLines: Shape {
    let style: TetherGrid

    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        return Path { p in
                func line(_ a: CGPoint, _ b: CGPoint) { p.move(to: a); p.addLine(to: b) }
                switch style {
                case .thirds:
                    for f in [1.0 / 3, 2.0 / 3] {
                        line(CGPoint(x: w * f, y: 0), CGPoint(x: w * f, y: h))
                        line(CGPoint(x: 0, y: h * f), CGPoint(x: w, y: h * f))
                    }
                case .quarters:
                    for f in [0.25, 0.5, 0.75] {
                        line(CGPoint(x: w * f, y: 0), CGPoint(x: w * f, y: h))
                        line(CGPoint(x: 0, y: h * f), CGPoint(x: w, y: h * f))
                    }
                case .diagonal:
                    line(.zero, CGPoint(x: w, y: h))
                    line(CGPoint(x: w, y: 0), CGPoint(x: 0, y: h))
                    for f in [1.0 / 3, 2.0 / 3] {
                        line(CGPoint(x: w * f, y: 0), CGPoint(x: w * f, y: h))
                        line(CGPoint(x: 0, y: h * f), CGPoint(x: w, y: h * f))
                    }
                case .golden:
                    let g = 0.382
                    for f in [g, 1 - g] {
                        line(CGPoint(x: w * f, y: 0), CGPoint(x: w * f, y: h))
                        line(CGPoint(x: 0, y: h * f), CGPoint(x: w, y: h * f))
                    }
                }
            }
    }
}

struct RuleOfThirdsOverlay: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            Path { p in
                p.move(to: CGPoint(x: w / 3, y: 0)); p.addLine(to: CGPoint(x: w / 3, y: h))
                p.move(to: CGPoint(x: 2 * w / 3, y: 0)); p.addLine(to: CGPoint(x: 2 * w / 3, y: h))
                p.move(to: CGPoint(x: 0, y: h / 3)); p.addLine(to: CGPoint(x: w, y: h / 3))
                p.move(to: CGPoint(x: 0, y: 2 * h / 3)); p.addLine(to: CGPoint(x: w, y: 2 * h / 3))
            }
            .stroke(Color.white.opacity(0.35), lineWidth: 0.5)
        }
    }
}

/// Center crosshair — 24 px horizontal + 24 px vertical tick meeting at the
/// exact frame centre. Useful for precise centering.
struct CenterMarkerOverlay: View {
    var body: some View {
        GeometryReader { geo in
            let cx = geo.size.width / 2
            let cy = geo.size.height / 2
            Path { p in
                p.move(to: CGPoint(x: cx - 12, y: cy)); p.addLine(to: CGPoint(x: cx + 12, y: cy))
                p.move(to: CGPoint(x: cx, y: cy - 12)); p.addLine(to: CGPoint(x: cx, y: cy + 12))
            }
            .stroke(Color.yellow.opacity(0.8), lineWidth: 1)
        }
    }
}

/// Zebra and focus peaking through Core Image, on the decoded preview.
enum ProcessedLiveview {
    /// Applies zebra + shadow-zebra + peaking via Core Image.
    /// * `zebra`  → orange over pixels with luminance > 0.92 (clip highlight)
    /// * `shadowZebra` → blue over pixels with luminance < 0.05 (clip shadow)
    /// * `peaking` → cyan on edges (in-focus highlight)
    /// All three composite over the original.
    /// One context for every frame: making one costs more than the filters.
    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// The frame turned by quarter turns clockwise, for a camera on its side.
    static func turned(_ cg: CGImage, quarters: Int) -> CGImage? {
        let orientation: CGImagePropertyOrientation = [.up, .right, .down, .left][((quarters % 4) + 4) % 4]
        let ci = CIImage(cgImage: cg).oriented(orientation)
        return context.createCGImage(ci, from: ci.extent)
    }

    static func applyEffects(_ nsimg: NSImage, zebra: Bool, shadowZebra: Bool = false, peaking: Bool, isolate: Int = 0) -> NSImage? {
        guard let cg = nsimg.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let out = applyEffects(cg, zebra: zebra, shadowZebra: shadowZebra, peaking: peaking, isolate: isolate, peakColor: nil, peakHigh: false) else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: out.width, height: out.height))
    }

    /// `peakColor` follows the camera's own MF assist when it is set to peaking.
    static func applyEffects(_ cg: CGImage, zebra: Bool, shadowZebra: Bool = false, peaking: Bool, isolate: Int = 0,
                             peakColor: CIColor? = nil, peakHigh: Bool = false, falseColor: Bool = false,
                             mono: Bool = false, gain: (r: Double, b: Double)? = nil) -> CGImage? {
        var ci = CIImage(cgImage: cg)
        // For the eye only: a neutral picked on the liveview, and colour taken
        // out where it distracts. False color reads the camera's own picture.
        if !falseColor {
            if let gain {
                ci = ci.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: gain.r, y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: gain.b, w: 0),
                ])
            }
            if mono { ci = ci.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.0]) }
        }
        // False color takes the place of the picture; zebras would only repeat it.
        if falseColor {
            ci = ci.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
                "inputGVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
                "inputBVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ]).applyingFilter("CIColorMap", parameters: ["inputGradientImage": TetherFalseColor.gradient])
        }
        // Channel isolate — zero out the other two channels. Not a colour
        // conversion, just a look at what one channel contributes.
        if isolate == 1 {
            ci = ci.applyingFilter("CIColorMatrix", parameters: [
                "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
        } else if isolate == 2 {
            ci = ci.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
        } else if isolate == 3 {
            ci = ci.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
        }
        if zebra, !falseColor {
            // Any pixel above the threshold → orange. Keep the rest untouched.
            let mask = ci.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
                "inputGVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
                "inputBVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ]).applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.92])
            let orange = CIImage(color: CIColor(red: 1, green: 0.55, blue: 0)).cropped(to: ci.extent)
            ci = orange.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: ci,
                kCIInputMaskImageKey: mask,
            ])
        }
        if shadowZebra, !falseColor {
            let mask = ci.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
                "inputGVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
                "inputBVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
            // Invert so dark pixels become bright in mask, then threshold.
            let inverted = mask.applyingFilter("CIColorInvert")
                .applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.95])
            let blue = CIImage(color: CIColor(red: 0.1, green: 0.4, blue: 1)).cropped(to: ci.extent)
            ci = blue.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: ci,
                kCIInputMaskImageKey: inverted,
            ])
        }
        if peaking {
            let edges = ci.applyingFilter("CIEdges", parameters: ["inputIntensity": 8.0])
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0.333, y: 0.333, z: 0.333, w: 0),
                    "inputGVector": CIVector(x: 0.333, y: 0.333, z: 0.333, w: 0),
                    "inputBVector": CIVector(x: 0.333, y: 0.333, z: 0.333, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                    "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                ])
                .applyingFilter("CIColorThreshold", parameters: ["inputThreshold": peakHigh ? 0.3 : 0.45])
            let cyan = CIImage(color: peakColor ?? CIColor(red: 0.2, green: 1, blue: 1)).cropped(to: ci.extent)
            let highlight = cyan.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: ci.extent),
                kCIInputMaskImageKey: edges,
            ])
            ci = highlight.applyingFilter("CISourceOverCompositing", parameters: [
                kCIInputBackgroundImageKey: ci,
            ])
        }
        return context.createCGImage(ci, from: ci.extent)
    }
}

/// Live RGB histogram computed from the current preview frame. Downscales
/// the NSImage to 128×… before scanning so the count loop stays cheap
/// enough to run every publish tick without hurting the video framerate.
struct HistogramOverlay: View {
    let image: NSImage?
    var body: some View {
        Canvas { ctx, size in
            guard let bins = Self.compute(image) else { return }
            let maxCount = max(bins.r.max() ?? 1,
                               bins.g.max() ?? 1,
                               bins.b.max() ?? 1)
            let w = size.width / 256
            let h = size.height
            let bg = Path(CGRect(origin: .zero, size: size))
            ctx.fill(bg, with: .color(Color.black.opacity(0.55)))
            for (values, color) in [(bins.r, Color.red),
                                    (bins.g, Color.green),
                                    (bins.b, Color.blue)] {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: h))
                for i in 0..<256 {
                    let x = CGFloat(i) * w
                    let y = h - (CGFloat(values[i]) / CGFloat(maxCount)) * h
                    path.addLine(to: CGPoint(x: x, y: y))
                }
                path.addLine(to: CGPoint(x: size.width, y: h))
                path.closeSubpath()
                ctx.fill(path, with: .color(color.opacity(0.55)))
            }
        }
        .cornerRadius(4)
    }

    /// Downsample to ~128 px on the long edge, then count each 8-bit
    /// channel value into a 256-bin per channel. That's ~16k pixels — a few
    /// hundred microseconds on Apple Silicon, well under one frame time.
    static func compute(_ nsimg: NSImage?) -> (r: [Int], g: [Int], b: [Int])? {
        guard let nsimg,
              let src = nsimg.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let targetW = min(128, src.width)
        let targetH = max(1, Int(Double(src.height) * Double(targetW) / Double(src.width)))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil,
                                  width: targetW, height: targetH,
                                  bitsPerComponent: 8,
                                  bytesPerRow: targetW * 4,
                                  space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(src, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        guard let buf = ctx.data else { return nil }
        let ptr = buf.assumingMemoryBound(to: UInt8.self)
        var r = [Int](repeating: 0, count: 256)
        var g = [Int](repeating: 0, count: 256)
        var b = [Int](repeating: 0, count: 256)
        let n = targetW * targetH * 4
        var i = 0
        while i < n {
            r[Int(ptr[i])] &+= 1
            g[Int(ptr[i + 1])] &+= 1
            b[Int(ptr[i + 2])] &+= 1
            i += 4
        }
        return (r, g, b)
    }
}

/// Bridges an AppKit scroll-wheel event into a SwiftUI callback. Used as a
/// background of the liveview so mouse-wheel scrolling drives MF focus.
/// Consumes the event only inside the liveview area; outside a normal
/// window scroll still works.
struct ScrollListener: NSViewRepresentable {
    let onScroll: (Double) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onScroll: onScroll) }
    func makeNSView(context: Context) -> NSView {
        let v = ScrollingView()
        v.coordinator = context.coordinator
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? ScrollingView)?.coordinator = context.coordinator
    }
    final class Coordinator {
        let onScroll: (Double) -> Void
        init(onScroll: @escaping (Double) -> Void) { self.onScroll = onScroll }
    }
    final class ScrollingView: NSView {
        weak var coordinator: Coordinator?
        override func scrollWheel(with event: NSEvent) {
            // Prefer scrollingDeltaY (which respects "natural scroll" +
            // trackpad momentum); fall back to deltaY for old mice.
            let dy = event.hasPreciseScrollingDeltas ? Double(event.scrollingDeltaY) : Double(event.deltaY)
            coordinator?.onScroll(dy)
        }
        override var acceptsFirstResponder: Bool { true }
    }
}

/// Display brightness in bands, the way a cinema monitor shows exposure.
/// Values are of the sRGB picture the camera sends (film simulation and all),
/// not of the RAW: middle grey (18% linear) sits at 0.46 there.
enum TetherFalseColor {
    struct Band { let from, to: Double; let color: (Double, Double, Double); let name: String }
    static let bands: [Band] = [
        Band(from: 0.00, to: 0.03, color: (0.45, 0.10, 0.65), name: "Crushed"),
        Band(from: 0.03, to: 0.12, color: (0.10, 0.30, 0.95), name: "Shadow"),
        Band(from: 0.42, to: 0.50, color: (0.15, 0.75, 0.25), name: "Grey 18%"),
        Band(from: 0.60, to: 0.68, color: (0.95, 0.50, 0.70), name: "Skin"),
        Band(from: 0.93, to: 0.98, color: (1.00, 0.85, 0.10), name: "Bright"),
        Band(from: 0.98, to: 1.01, color: (0.95, 0.10, 0.10), name: "Clipped"),
    ]

    static func color(at v: Double) -> (Double, Double, Double) {
        if let b = bands.first(where: { v >= $0.from && v < $0.to }) { return b.color }
        let g = v * 0.85    // outside a band: the picture in grey, a little dimmed
        return (g, g, g)
    }

    /// 256 by 1 for CIColorMap.
    static let gradient: CIImage = {
        var bytes = [UInt8](repeating: 255, count: 256 * 4)
        for i in 0..<256 {
            let c = color(at: Double(i) / 255)
            bytes[i * 4] = UInt8(c.0 * 255); bytes[i * 4 + 1] = UInt8(c.1 * 255); bytes[i * 4 + 2] = UInt8(c.2 * 255)
        }
        return CIImage(bitmapData: Data(bytes), bytesPerRow: 256 * 4, size: CGSize(width: 256, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }()

    /// The mean of a small patch in linear light, per channel.
    static func patch(in image: CGImage, x: Double, y: Double, radius: Double = 0.012) -> (r: Double, g: Double, b: Double)? {
        let w = image.width, h = image.height
        let side = max(3, Int(Double(min(w, h)) * radius * 2))
        let cx = Int(x * Double(w)), cy = Int(y * Double(h))
        let rect = CGRect(x: max(0, cx - side / 2), y: max(0, cy - side / 2), width: side, height: side)
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard !rect.isEmpty, let patch = image.cropping(to: rect) else { return nil }
        let pw = patch.width, ph = patch.height
        var px = [UInt8](repeating: 0, count: pw * ph * 4)
        guard let ctx = CGContext(data: &px, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.draw(patch, in: CGRect(x: 0, y: 0, width: pw, height: ph))
        func linear(_ v: UInt8) -> Double {
            let c = Double(v) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        var r = 0.0, g = 0.0, b = 0.0
        for i in 0..<(pw * ph) { r += linear(px[i * 4]); g += linear(px[i * 4 + 1]); b += linear(px[i * 4 + 2]) }
        let n = Double(pw * ph)
        return (r / n, g / n, b / n)
    }

    /// Stops from middle grey of a patch of the picture, read in linear light.
    static func stops(in image: CGImage, x: Double, y: Double) -> Double? {
        guard let p = patch(in: image, x: x, y: y) else { return nil }
        let mean = 0.2126 * p.r + 0.7152 * p.g + 0.0722 * p.b
        return mean > 0 ? log2(mean / 0.18) : -10
    }
}

/// Exposure read off the liveview, shown like a level meter. This is the app's
/// own reading of the picture the camera sends, weighted the way the metering
/// mode names; the camera's meter itself is not exposed by the SDK as far as found.
enum TetherMeter {
    /// Stops from middle grey. Mode: 1 average, 2 centre weighted, 3 multi
    /// (read as average here), 4 centre spot.
    static func stops(in image: CGImage, mode: Int) -> Double? {
        let w = 64, h = 48
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0.0, weights = 0.0
        for y in 0..<h {
            for x in 0..<w {
                let dx = (Double(x) + 0.5) / Double(w) - 0.5, dy = (Double(y) + 0.5) / Double(h) - 0.5
                let d2 = dx * dx + dy * dy
                let weight: Double
                switch mode {
                case 2: weight = exp(-d2 / 0.045)                // most of the weight within the middle third
                case 4: weight = d2 < 0.0025 ? 1 : 0            // a spot about a tenth of the frame across
                default: weight = 1
                }
                guard weight > 0 else { continue }
                let i = (y * w + x) * 4
                sum += weight * (0.2126 * lin[Int(px[i])] + 0.7152 * lin[Int(px[i + 1])] + 0.0722 * lin[Int(px[i + 2])])
                weights += weight
            }
        }
        guard weights > 0 else { return nil }
        let mean = sum / weights
        return mean > 0 ? log2(mean / 0.18) : -10
    }

    private static let lin: [Double] = (0..<256).map { v in
        let c = Double(v) / 255
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
}

/// The reading as a vertical tape, three stops either way of middle grey.
struct TetherMeterTape: View {
    let stops: Double
    let peak: Double

    var body: some View {
        let span = 3.0
        GeometryReader { geo in
            let h = geo.size.height
            let y = { (s: Double) in h * (0.5 - min(span, max(-span, s)) / (2 * span)) }
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 4).fill(.black.opacity(0.55))
                // The bar grows from middle grey towards the reading.
                Rectangle()
                    .fill(abs(stops) < 0.34 ? TetherTheme.good : abs(stops) < 2 ? Color.yellow : TetherTheme.bad)
                    .frame(width: 8, height: max(2, abs(y(stops) - y(0))))
                    .offset(x: 6, y: min(y(stops), y(0)))
                Rectangle().fill(.white.opacity(0.9)).frame(width: 12, height: 1.5).offset(x: 4, y: y(peak))
                ForEach(-3...3, id: \.self) { s in
                    Rectangle().fill(.white.opacity(s == 0 ? 0.9 : 0.45)).frame(width: s == 0 ? 20 : 6, height: 1)
                        .offset(x: s == 0 ? 0 : 20, y: y(Double(s)))
                    Text(s == 0 ? "0" : s > 0 ? "+\(s)" : "\(s)").font(.system(size: 8, weight: .medium)).monospacedDigit()
                        .foregroundStyle(.white.opacity(0.75)).offset(x: 28, y: y(Double(s)) - 5)
                }
            }
        }
        .frame(width: 46)
        .overlay(alignment: .bottom) {
            Text(stops < -9 ? "–" : String(format: "%+.1f", stops)).font(.system(size: 10, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundStyle(.white).padding(.horizontal, 4).background(.black.opacity(0.6), in: Capsule()).offset(y: 20)
        }
    }
}

/// The bands, along the bottom of the picture while false color is on.
struct TetherFalseColorLegend: View {
    var body: some View {
        HStack(spacing: 10) {
            ForEach(TetherFalseColor.bands, id: \.name) { b in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(red: b.color.0, green: b.color.1, blue: b.color.2))
                        .frame(width: 10, height: 10)
                    Text(b.name).font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.9))
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(.black.opacity(0.55), in: Capsule())
    }
}

/// An option-click reading: a ring on the patch and its stops from middle grey.
struct TetherSpotMark: View {
    let stops: Double
    var body: some View {
        VStack(spacing: 3) {
            Circle().stroke(.white, lineWidth: 1.5).frame(width: 22, height: 22)
                .overlay(Circle().stroke(.black.opacity(0.5), lineWidth: 3.5).frame(width: 22, height: 22).blendMode(.multiply))
            Text(stops < -9 ? "black" : String(format: "%+.1f EV", stops))
                .font(.system(size: 11, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.black.opacity(0.6), in: Capsule())
        }
    }
}
