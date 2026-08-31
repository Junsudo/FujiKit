// Client-side liveview effects — extracted from FujiWirelessMac's
// ProcessedLiveview so unit tests can feed synthetic CGImages and
// verify pixel-level output.

import Foundation
import CoreGraphics
import CoreImage

public enum FujiImageEffects {

    /// Zebra highlight: any pixel with Rec.709 luminance > threshold
    /// (default 0.92) gets painted opaque orange. Everything else
    /// passes through untouched. Threshold is in the 0..1 range.
    public static func applyZebra(_ cg: CGImage, threshold: Double = 0.92) -> CGImage? {
        let ci = CIImage(cgImage: cg)
        let mask = ci.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
            "inputGVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
            "inputBVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        ]).applyingFilter("CIColorThreshold", parameters: ["inputThreshold": threshold])
        let orange = CIImage(color: CIColor(red: 1, green: 0.55, blue: 0)).cropped(to: ci.extent)
        let out = orange.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: ci,
            kCIInputMaskImageKey: mask,
        ])
        return CIContext(options: nil).createCGImage(out, from: out.extent)
    }

    /// Shadow zebra: pixels with luminance < (1-threshold) painted blue.
    public static func applyShadowZebra(_ cg: CGImage, threshold: Double = 0.95) -> CGImage? {
        let ci = CIImage(cgImage: cg)
        let lum = ci.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
            "inputGVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
            "inputBVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        ])
        let inverted = lum.applyingFilter("CIColorInvert")
            .applyingFilter("CIColorThreshold", parameters: ["inputThreshold": threshold])
        let blue = CIImage(color: CIColor(red: 0.1, green: 0.4, blue: 1)).cropped(to: ci.extent)
        let out = blue.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: ci,
            kCIInputMaskImageKey: inverted,
        ])
        return CIContext(options: nil).createCGImage(out, from: out.extent)
    }

    /// Reads one pixel out of a CGImage. Coordinates are in image space,
    /// origin top-left. Returns (r, g, b, a) in the 0..255 range, or nil if
    /// the point is off-image or the read failed.
    public static func pixel(_ cg: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8)? {
        guard x >= 0, y >= 0, x < cg.width, y < cg.height else { return nil }
        let cs = CGColorSpaceCreateDeviceRGB()
        var buf = [UInt8](repeating: 0, count: 4)
        return buf.withUnsafeMutableBufferPointer { pixels -> (UInt8, UInt8, UInt8, UInt8)? in
            guard let ctx = CGContext(data: pixels.baseAddress,
                                      width: 1, height: 1,
                                      bitsPerComponent: 8, bytesPerRow: 4,
                                      space: cs,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.draw(cg, in: CGRect(x: -x, y: -(cg.height - y - 1), width: cg.width, height: cg.height))
            return (pixels[0], pixels[1], pixels[2], pixels[3])
        }
    }

    /// Synthesises a solid-colour 1×1 CGImage for tests.
    public static func makeSolid(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        var buf: [UInt8] = [r, g, b, 255]
        return buf.withUnsafeMutableBufferPointer { pixels in
            let ctx = CGContext(data: pixels.baseAddress,
                                width: 1, height: 1,
                                bitsPerComponent: 8, bytesPerRow: 4,
                                space: cs,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            return ctx?.makeImage()
        }
    }
}
