import CoreImage
import UIKit

/// Monitoring aids drawn into the liveview, as the Mac app does them
/// (FujiWirelessMac/TetherOverlays, ProcessedLiveview and TetherFalseColor),
/// for a CGImage on iOS. One shared CIContext: making one costs more than the filters.
struct LiveTools: Equatable, Codable {
    var peaking = false
    var zebra = false
    var shadowZebra = false
    var falseColor = false
    var mono = false
    /// Peaking colour and how readily an edge counts (high = more edges).
    var peakColor: PeakColor = .red
    var peakHigh = false
    /// Zebra thresholds, as a fraction of full scale (cameras offer 70 to 100%).
    var zebraLevel = 0.95
    var shadowLevel = 0.05
    var any: Bool { peaking || zebra || shadowZebra || falseColor || mono }

    enum PeakColor: String, CaseIterable, Codable {
        case red = "Red", yellow = "Yellow", blue = "Blue", cyan = "Cyan", white = "White"
        var ci: CIColor {
            switch self {
            case .red: return CIColor(red: 1, green: 0.15, blue: 0.15)
            case .yellow: return CIColor(red: 1, green: 0.9, blue: 0.1)
            case .blue: return CIColor(red: 0.2, green: 0.45, blue: 1)
            case .cyan: return CIColor(red: 0.2, green: 1, blue: 1)
            case .white: return CIColor(red: 1, green: 1, blue: 1)
            }
        }
    }
}

/// Lines drawn over the picture: a grid and an aspect-ratio frame guide.
struct LiveGuides: Equatable, Codable {
    enum Grid: String, CaseIterable, Codable { case none = "Off", thirds = "Thirds", quarters = "4x4", cross = "Centre" }
    enum Frame: String, CaseIterable, Codable {
        case none = "Off", wide = "16:9", scope = "2.39:1", square = "1:1", portrait = "4:5", cinema = "65:24"
        var ratio: Double? {
            switch self {
            case .none: return nil
            case .wide: return 16.0 / 9; case .scope: return 2.39; case .square: return 1
            case .portrait: return 4.0 / 5; case .cinema: return 65.0 / 24
            }
        }
    }
    var grid: Grid = .none
    var frame: Frame = .none
    var centre = false
}

enum LiveProcessing {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func apply(_ cg: CGImage, _ tools: LiveTools) -> CGImage? {
        var ci = CIImage(cgImage: cg)
        let luma = [
            "inputRVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
            "inputGVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
            "inputBVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
        ]
        if tools.falseColor {
            // False color takes the place of the picture; zebras would only repeat it.
            ci = ci.applyingFilter("CIColorMatrix", parameters: luma)
                .applyingFilter("CIColorMap", parameters: ["inputGradientImage": FalseColor.gradient])
        } else {
            if tools.mono { ci = ci.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.0]) }
            // Zebra: the stripes are laid over the picture first, then let through
            // only where the mask is lit. Blending bare stripes, as before, left
            // their gaps transparent and the effect hard to see.
            let original = ci
            if tools.zebra {
                let mask = original.applyingFilter("CIColorMatrix", parameters: luma)
                    .applyingFilter("CIColorThreshold", parameters: ["inputThreshold": tools.zebraLevel])
                // Dark stripes: they have to show on the very areas that are near white.
                let striped = stripes(CIColor(red: 0, green: 0, blue: 0, alpha: 0.75), ci.extent).composited(over: ci)
                ci = striped.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: ci, kCIInputMaskImageKey: mask])
            }
            if tools.shadowZebra {
                let mask = original.applyingFilter("CIColorMatrix", parameters: luma)
                    .applyingFilter("CIColorInvert")
                    .applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 1 - tools.shadowLevel])
                let striped = stripes(CIColor(red: 0.2, green: 0.5, blue: 1), ci.extent).composited(over: ci)
                ci = striped.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: ci, kCIInputMaskImageKey: mask])
            }
        }
        if tools.peaking {
            let edges = CIImage(cgImage: cg).applyingFilter("CIEdges", parameters: ["inputIntensity": 8.0])
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0.333, y: 0.333, z: 0.333, w: 0),
                    "inputGVector": CIVector(x: 0.333, y: 0.333, z: 0.333, w: 0),
                    "inputBVector": CIVector(x: 0.333, y: 0.333, z: 0.333, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                    "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                ])
                .applyingFilter("CIColorThreshold", parameters: ["inputThreshold": tools.peakHigh ? 0.3 : 0.45])
            let highlight = CIImage(color: tools.peakColor.ci).cropped(to: ci.extent)
                .applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: ci.extent),
                    kCIInputMaskImageKey: edges,
                ])
            ci = highlight.applyingFilter("CISourceOverCompositing", parameters: [kCIInputBackgroundImageKey: ci])
        }
        return context.createCGImage(ci, from: ci.extent)
    }

    /// The picture made brighter or darker by whole or part stops.
    static func exposure(_ cg: CGImage, stops: Double) -> CGImage? {
        let ci = CIImage(cgImage: cg).applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: stops])
        return context.createCGImage(ci, from: ci.extent)
    }

    /// Diagonal stripes in one colour, as a camera's zebra.
    private static func stripes(_ color: CIColor, _ extent: CGRect) -> CIImage {
        let s = CIFilter(name: "CIStripesGenerator", parameters: [
            "inputColor0": color, "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0),
            "inputWidth": 5.0, "inputSharpness": 1.0,
        ])!.outputImage!
        return s.transformed(by: CGAffineTransform(rotationAngle: .pi / 4)).cropped(to: extent)
    }
}

/// Display brightness in bands, the way a cinema monitor shows exposure. Values
/// are of the sRGB picture the camera sends: middle grey (18% linear) is 0.46.
enum FalseColor {
    struct Band { let from, to: Double; let color: (Double, Double, Double); let name: String }
    static let bands: [Band] = [
        Band(from: 0.00, to: 0.03, color: (0.45, 0.10, 0.65), name: "Crushed"),
        Band(from: 0.03, to: 0.12, color: (0.10, 0.30, 0.95), name: "Shadow"),
        Band(from: 0.42, to: 0.50, color: (0.15, 0.75, 0.25), name: "18% grey"),
        Band(from: 0.60, to: 0.68, color: (0.95, 0.50, 0.70), name: "Skin"),
        Band(from: 0.93, to: 0.98, color: (1.00, 0.85, 0.10), name: "Bright"),
        Band(from: 0.98, to: 1.01, color: (0.95, 0.10, 0.10), name: "Clipped"),
    ]
    static func color(at v: Double) -> (Double, Double, Double) {
        if let b = bands.first(where: { v >= $0.from && v < $0.to }) { return b.color }
        let g = v * 0.85
        return (g, g, g)
    }
    static let gradient: CIImage = {
        var bytes = [UInt8](repeating: 255, count: 256 * 4)
        for i in 0..<256 {
            let c = color(at: Double(i) / 255)
            bytes[i * 4] = UInt8(c.0 * 255); bytes[i * 4 + 1] = UInt8(c.1 * 255); bytes[i * 4 + 2] = UInt8(c.2 * 255)
        }
        return CIImage(bitmapData: Data(bytes), bytesPerRow: 256 * 4, size: CGSize(width: 256, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }()
}

/// RGB and luminance histogram of a frame, 64 bins each, from a 128x96
/// reduction, laid out as [R(64), G(64), B(64), Y(64), shadow clip, highlight clip]:
/// the clip values are the share of the frame at the very ends.
enum LiveHistogram {
    static let bins = 64
    static func compute(_ cg: CGImage) -> [Double] {
        let w = 128, h = 96, n = bins
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return [] }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var r = [Double](repeating: 0, count: n), g = r, b = r, y = r
        var low = 0.0, high = 0.0
        for i in 0..<(w * h) {
            let R = Int(px[i * 4]), G = Int(px[i * 4 + 1]), B = Int(px[i * 4 + 2])
            let Y = 0.2126 * Double(R) + 0.7152 * Double(G) + 0.0722 * Double(B)
            r[R * n / 256] += 1; g[G * n / 256] += 1; b[B * n / 256] += 1; y[min(n - 1, Int(Y) * n / 256)] += 1
            if Y <= 2 { low += 1 }
            if R >= 253 || G >= 253 || B >= 253 { high += 1 }
        }
        // Scaled together, so the channels compare; the tallest bin, ends aside,
        // sets the height, as one spike at pure black or white would flatten the rest.
        let top = max(1, ([r, g, b, y].flatMap { $0.dropFirst().dropLast() }).max() ?? 1)
        func norm(_ a: [Double]) -> [Double] { a.map { min(1, $0 / top) } }
        let total = Double(w * h)
        return norm(r) + norm(g) + norm(b) + norm(y) + [low / total, high / total]
    }
}

/// The colour temperature the camera's white balance came to, from a RAF: the
/// Fuji IFD keeps the gains it used (0xF00E, G R B) and its gains under two
/// standard lights (0xF00C, G R B and an EXIF light source each, on the
/// GFX100RF A at 2856 K and D65 at 6504 K). The R/B ratio, on a log scale, is
/// placed between the two and read off in mired. An estimate, about as close
/// as the two references allow; the liveview carries no such value.
enum RAFWhiteBalance {
    static let lightSourceKelvin: [UInt32: Double] = [17: 2856, 18: 4874, 19: 6774, 20: 5503, 21: 6504, 22: 7504, 23: 5003]

    static func kelvin(_ d: Data) -> Int? {
        guard d.count > 0x100, d.prefix(8) == Data("FUJIFILM".utf8),
              let std = longs(d, tag: 0xF00C, count: 8), let used = longs(d, tag: 0xF00E, count: 3),
              let k1 = lightSourceKelvin[std[3]], let k2 = lightSourceKelvin[std[7]],
              std[2] > 0, std[6] > 0, used[2] > 0 else { return nil }
        func x(_ r: UInt32, _ b: UInt32) -> Double { log(Double(r) / Double(b)) }
        let x1 = x(std[1], std[2]), x2 = x(std[5], std[6]), xu = x(used[1], used[2])
        guard abs(x2 - x1) > 1e-6 else { return nil }
        let m1 = 1e6 / k1, m2 = 1e6 / k2
        let mired = m1 + (xu - x1) / (x2 - x1) * (m2 - m1)
        guard mired > 50, mired < 600 else { return nil }
        return Int((1e6 / mired / 10).rounded()) * 10
    }

    /// A LONG array from the little-endian TIFF directory that holds the tag:
    /// the entry is found by its bytes, the offset counted from the "II*" before it.
    private static func longs(_ d: Data, tag: UInt16, count: UInt32) -> [UInt32]? {
        var pat = Data()
        withUnsafeBytes(of: tag.littleEndian) { pat.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(4).littleEndian) { pat.append(contentsOf: $0) }
        withUnsafeBytes(of: count.littleEndian) { pat.append(contentsOf: $0) }
        guard let e = d.range(of: pat), let base = d.range(of: Data([0x49, 0x49, 0x2A, 0x00]), options: .backwards, in: d.startIndex..<e.lowerBound) else { return nil }
        func u32(_ at: Int) -> UInt32? {
            guard at >= d.startIndex, at + 4 <= d.endIndex else { return nil }
            return d[at..<at + 4].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
        }
        guard let off = u32(e.upperBound) else { return nil }
        let start = base.lowerBound + Int(off)
        var out: [UInt32] = []
        for i in 0..<Int(count) { guard let v = u32(start + 4 * i) else { return nil }; out.append(v) }
        return out
    }
}
