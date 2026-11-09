import Accelerate
import AVFoundation
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pictures made from a run of shots, on the Mac, after the fact.
public enum FujiMake {
    public struct Failure: LocalizedError {
        public let text: String
        public var errorDescription: String? { text }
    }

    /// Any shot the app saves (RAF, HEIC, JPEG) as a bitmap no larger than
    /// `maxPixel` on its long side. RAW goes through the camera's own JPEG
    /// inside it when that is big enough, which is fast.
    public static func load(_ url: URL, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary)
    }

    /// RGBA, 8 bits a channel, premultiplied, at an exact size.
    static func rgba(_ image: CGImage, width: Int, height: Int) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            let ctx = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            ctx?.interpolationQuality = .high
            ctx?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }

    static func image(_ pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        let data = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    public static func write(_ image: CGImage, to url: URL, type: UTType = .jpeg, quality: Double = 0.95) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw Failure(text: "Cannot write \(url.lastPathComponent)")
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw Failure(text: "Cannot write \(url.lastPathComponent)") }
    }

    // MARK: Focus stack

    /// Sharpness at each pixel: the Laplacian of luminance, its size averaged
    /// over a small neighbourhood so a choice does not flicker pixel to pixel.
    static func sharpness(_ rgba: [UInt8], width: Int, height: Int, radius: Int = 4) -> [Float] {
        var gray = [Float](repeating: 0, count: width * height)
        for i in 0..<(width * height) {
            let p = i * 4
            gray[i] = 0.299 * Float(rgba[p]) + 0.587 * Float(rgba[p + 1]) + 0.114 * Float(rgba[p + 2])
        }
        var lap = [Float](repeating: 0, count: width * height)
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let i = y * width + x
                lap[i] = abs(4 * gray[i] - gray[i - 1] - gray[i + 1] - gray[i - width] - gray[i + width])
            }
        }
        // Box blur, rows then columns, through running sums.
        var tmp = [Float](repeating: 0, count: width * height)
        let n = Float(2 * radius + 1)
        for y in 0..<height {
            var sum: Float = 0
            let row = y * width
            for x in -radius...radius { sum += lap[row + min(max(x, 0), width - 1)] }
            for x in 0..<width {
                tmp[row + x] = sum / n
                sum += lap[row + min(x + radius + 1, width - 1)] - lap[row + max(x - radius, 0)]
            }
        }
        var out = [Float](repeating: 0, count: width * height)
        for x in 0..<width {
            var sum: Float = 0
            for y in -radius...radius { sum += tmp[min(max(y, 0), height - 1) * width + x] }
            for y in 0..<height {
                out[y * width + x] = sum / n
                sum += tmp[min(y + radius + 1, height - 1) * width + x] - tmp[max(y - radius, 0) * width + x]
            }
        }
        return out
    }

    /// One picture, sharp throughout, from frames focused at different
    /// distances: each pixel comes from the frame where it is sharpest. Frames
    /// are taken one at a time, so a long stack does not fill memory.
    public static func focusStack(_ files: [URL], maxPixel: Int = 4000, progress: (Double) -> Void = { _ in }) throws -> CGImage {
        guard let first = files.first.flatMap({ load($0, maxPixel: maxPixel) }) else { throw Failure(text: "No frames to stack") }
        let width = first.width, height = first.height
        var output = rgba(first, width: width, height: height)
        var best = sharpness(output, width: width, height: height)
        progress(1 / Double(files.count))
        for (k, url) in files.dropFirst().enumerated() {
            guard let frame = load(url, maxPixel: maxPixel) else { throw Failure(text: "Cannot read \(url.lastPathComponent)") }
            let pixels = rgba(frame, width: width, height: height)
            let sharp = sharpness(pixels, width: width, height: height)
            for i in 0..<(width * height) where sharp[i] > best[i] {
                best[i] = sharp[i]
                let p = i * 4
                output[p] = pixels[p]; output[p + 1] = pixels[p + 1]; output[p + 2] = pixels[p + 2]; output[p + 3] = pixels[p + 3]
            }
            progress(Double(k + 2) / Double(files.count))
        }
        guard let image = image(output, width: width, height: height) else { throw Failure(text: "Could not build the stack") }
        return image
    }

    // MARK: Timelapse

    /// A movie of the frames in order, each held for one frame at `fps`,
    /// fitted to `width` across with the shape of the first frame.
    public static func timelapse(_ files: [URL], to out: URL, fps: Int = 24, width: Int = 3840, hevc: Bool = true,
                                 progress: (Double) -> Void = { _ in }) throws {
        guard let first = files.first.flatMap({ load($0, maxPixel: width) }) else { throw Failure(text: "No frames for the movie") }
        let w = min(width, first.width) / 2 * 2
        let h = Int(Double(w) * Double(first.height) / Double(first.width)) / 2 * 2
        try? FileManager.default.removeItem(at: out)
        let writer = try AVAssetWriter(outputURL: out, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: w, AVVideoHeightKey: h,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ])
        guard writer.canAdd(input) else { throw Failure(text: "Cannot write this movie") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure(text: "Cannot start the movie") }
        writer.startSession(atSourceTime: .zero)
        for (i, url) in files.enumerated() {
            guard let frame = i == 0 ? first : load(url, maxPixel: width) else { continue }
            while !input.isReadyForMoreMediaData { usleep(2_000) }
            guard let pool = adaptor.pixelBufferPool else { throw Failure(text: "No pixel buffers") }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { throw Failure(text: "No pixel buffer") }
            CVPixelBufferLockBaseAddress(buffer, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            ctx?.interpolationQuality = .high
            ctx?.draw(frame, in: CGRect(x: 0, y: 0, width: w, height: h))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps)))
            progress(Double(i + 1) / Double(files.count))
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        if writer.status != .completed { throw writer.error ?? Failure(text: "The movie did not finish") }
    }

    // MARK: Exposure fusion

    /// One picture from a bracket: each pixel weighted by how well exposed,
    /// how saturated and how detailed it is in each frame (Mertens' measures),
    /// with the weights smoothed so seams do not follow edges. No tone mapping
    /// and no 32-bit file: the result looks like a well-exposed photograph.
    public static func fuseExposures(_ files: [URL], maxPixel: Int = 4000, progress: (Double) -> Void = { _ in }) throws -> CGImage {
        guard let first = files.first.flatMap({ load($0, maxPixel: maxPixel) }) else { throw Failure(text: "No frames to merge") }
        let width = first.width, height = first.height, count = width * height
        var sum = [Float](repeating: 0, count: count * 3)
        var weights = [Float](repeating: 1e-6, count: count)
        for (k, url) in files.enumerated() {
            guard let frame = k == 0 ? first : load(url, maxPixel: maxPixel) else { throw Failure(text: "Cannot read \(url.lastPathComponent)") }
            let px = rgba(frame, width: width, height: height)
            let detail = sharpness(px, width: width, height: height, radius: 2)
            var w = [Float](repeating: 0, count: count)
            for i in 0..<count {
                let p = i * 4
                let r = Float(px[p]) / 255, g = Float(px[p + 1]) / 255, b = Float(px[p + 2]) / 255
                let mean = (r + g + b) / 3
                let sat = sqrt(((r - mean) * (r - mean) + (g - mean) * (g - mean) + (b - mean) * (b - mean)) / 3)
                func exposed(_ v: Float) -> Float { exp(-((v - 0.5) * (v - 0.5)) / 0.08) }
                w[i] = (min(detail[i] / 40, 1) + 0.05) * (sat + 0.05) * exposed(r) * exposed(g) * exposed(b) + 1e-6
            }
            w = blur(w, width: width, height: height, radius: max(4, width / 200))
            for i in 0..<count {
                let p = i * 4
                sum[i * 3] += w[i] * Float(px[p]); sum[i * 3 + 1] += w[i] * Float(px[p + 1]); sum[i * 3 + 2] += w[i] * Float(px[p + 2])
                weights[i] += w[i]
            }
            progress(Double(k + 1) / Double(files.count))
        }
        var out = [UInt8](repeating: 255, count: count * 4)
        for i in 0..<count {
            for c in 0..<3 { out[i * 4 + c] = UInt8(max(0, min(255, (sum[i * 3 + c] / weights[i]).rounded()))) }
        }
        guard let image = image(out, width: width, height: height) else { throw Failure(text: "Could not build the merge") }
        return image
    }

    static func blur(_ v: [Float], width: Int, height: Int, radius: Int) -> [Float] {
        var tmp = [Float](repeating: 0, count: v.count), out = tmp
        let n = Float(2 * radius + 1)
        for y in 0..<height {
            let row = y * width
            var s: Float = 0
            for x in -radius...radius { s += v[row + min(max(x, 0), width - 1)] }
            for x in 0..<width {
                tmp[row + x] = s / n
                s += v[row + min(x + radius + 1, width - 1)] - v[row + max(x - radius, 0)]
            }
        }
        for x in 0..<width {
            var s: Float = 0
            for y in -radius...radius { s += tmp[min(max(y, 0), height - 1) * width + x] }
            for y in 0..<height {
                out[y * width + x] = s / n
                s += tmp[min(y + radius + 1, height - 1) * width + x] - tmp[max(y - radius, 0) * width + x]
            }
        }
        return out
    }
}
