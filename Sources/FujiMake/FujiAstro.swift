import Accelerate
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pictures of the night sky made from many frames.
///
/// Deep sky: every light is read from its RAW in linear light, a master dark
/// is taken off, its stars are found and matched to the first frame's, the
/// frame is turned and shifted onto it and added in. One frame is in memory at
/// a time, and every large buffer is a file on a scratch volume mapped into
/// memory, so a hundred 100-megapixel frames neither fill the RAM nor the
/// startup disk.
///
/// Star trails: the brightest value of each pixel across the frames.
public enum FujiAstro {
    public struct Failure: LocalizedError {
        public let text: String
        public var errorDescription: String? { text }
    }

    // MARK: Scratch space

    /// Float buffers backed by files in one folder, removed when this goes.
    public final class Scratch {
        public let folder: URL
        private var maps: [(pointer: UnsafeMutableRawPointer, bytes: Int, url: URL)] = []

        public init(in parent: URL) throws {
            folder = parent.appendingPathComponent("FujiStack-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        /// `count` floats, all zero, living in a file.
        public func floats(_ count: Int, name: String) throws -> UnsafeMutableBufferPointer<Float> {
            let url = folder.appendingPathComponent(name)
            let bytes = count * MemoryLayout<Float>.stride
            let fd = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
            guard fd >= 0 else { throw Failure(text: "Cannot create scratch file on \(folder.deletingLastPathComponent().path)") }
            defer { close(fd) }
            guard ftruncate(fd, off_t(bytes)) == 0 else { throw Failure(text: "Not enough room for scratch files on \(folder.deletingLastPathComponent().path)") }
            guard let p = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0), p != MAP_FAILED else {
                throw Failure(text: "Cannot map scratch file")
            }
            maps.append((p, bytes, url))
            return UnsafeMutableBufferPointer(start: p.bindMemory(to: Float.self, capacity: count), count: count)
        }

        deinit {
            for m in maps { munmap(m.pointer, m.bytes) }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Bytes of scratch a stack takes: the frame, its turned copy and the sum,
    /// and with darks the master dark and the dark being read, each four floats a pixel.
    public static func scratchBytes(width: Int, height: Int, darks: Bool) -> Int64 {
        Int64(width) * Int64(height) * 16 * (darks ? 5 : 3)
    }

    /// Free bytes on a folder's volume, counting none that the system would
    /// have to purge first (scratch is written in one go, nothing waits for a
    /// purge). The folder may not exist yet; its volume is what counts.
    public static func freeBytes(at folder: URL) -> Int64 {
        var url = folder
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url.deleteLastPathComponent() }
        return Int64((try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity ?? 0)
    }

    /// Where scratch files go when nothing was chosen: the external volume
    /// with the most room if one can take them, otherwise beside the pictures.
    public static func scratchParent(preferred: URL?, beside pictures: URL, needs bytes: Int64) -> URL {
        func free(_ url: URL) -> Int64 { freeBytes(at: url) }
        if let preferred, FileManager.default.isWritableFile(atPath: preferred.path) { return preferred }
        let keys: [URLResourceKey] = [.volumeIsInternalKey, .volumeIsReadOnlyKey, .volumeAvailableCapacityKey, .volumeIsBrowsableKey]
        let external = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? [])
            .filter { url in
                guard let v = try? url.resourceValues(forKeys: Set(keys)) else { return false }
                return v.volumeIsInternal == false && v.volumeIsReadOnly == false && v.volumeIsBrowsable == true
                    && FileManager.default.isWritableFile(atPath: url.path)
            }
            .max { free($0) < free($1) }
        if let external, free(external) > bytes + 2_000_000_000 { return external }
        return pictures
    }

    // MARK: Frames

    /// One frame in linear light: RGBA floats, alpha 1.
    public struct Size: Equatable, Sendable {
        public let width, height: Int
        public init(width: Int, height: Int) { self.width = width; self.height = height }
    }

    private static let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let context = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])

    /// The picture as Core Image reads it: a RAW developed plainly (no boost,
    /// no sharpening, no noise reduction, which would smear faint stars before
    /// the stack can average the noise away), anything else as it is.
    static func source(_ url: URL, scale: Double) -> CIImage? {
        if let raw = CIRAWFilter(imageURL: url) {
            raw.scaleFactor = Float(scale)
            raw.boostAmount = 0
            raw.isGamutMappingEnabled = false
            raw.luminanceNoiseReductionAmount = 0
            raw.colorNoiseReductionAmount = 0
            raw.sharpnessAmount = 0
            raw.isLensCorrectionEnabled = false
            return raw.outputImage
        }
        guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { return nil }
        return scale == 1 ? image : image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    }

    public static func size(of url: URL, scale: Double) -> Size? {
        guard let e = source(url, scale: scale)?.extent, e.width >= 8, e.height >= 8 else { return nil }
        return Size(width: Int(e.width), height: Int(e.height))
    }

    static func read(_ url: URL, scale: Double, size: Size, into buffer: UnsafeMutableBufferPointer<Float>) throws {
        guard let image = source(url, scale: scale) else { throw Failure(text: "Cannot read \(url.lastPathComponent)") }
        guard Int(image.extent.width) == size.width, Int(image.extent.height) == size.height else {
            throw Failure(text: "\(url.lastPathComponent) is not the size of the first frame")
        }
        context.render(image, toBitmap: buffer.baseAddress!, rowBytes: size.width * 16,
                       bounds: image.extent, format: .RGBAf, colorSpace: linear)
    }

    // MARK: Stars

    public struct Star: Equatable, Sendable {
        public let x, y, flux: Double
        public init(x: Double, y: Double, flux: Double) { self.x = x; self.y = y; self.flux = flux }
    }

    /// Stars of an RGBA frame, brightest first: local peaks well above the
    /// sky, each placed by the centre of its light. The frame is binned first,
    /// which is quicker and takes single hot pixels out.
    public static func stars(_ frame: UnsafeMutableBufferPointer<Float>, size: Size, limit: Int = 120) -> [Star] {
        let bin = max(1, size.width / 1600)
        let gw = size.width / bin, gh = size.height / bin
        guard gw > 16, gh > 16 else { return [] }
        var gray = [Float](repeating: 0, count: gw * gh)
        let p = frame.baseAddress!
        gray.withUnsafeMutableBufferPointer { buffer in
            let g = buffer.baseAddress!
            DispatchQueue.concurrentPerform(iterations: gh) { gy in
                for gx in 0..<gw {
                    var sum: Float = 0
                    for by in 0..<bin {
                        let row = ((gy * bin + by) * size.width + gx * bin) * 4
                        for bx in 0..<bin { let i = row + bx * 4; sum += p[i] + p[i + 1] + p[i + 2] }
                    }
                    g[gy * gw + gx] = sum / Float(bin * bin * 3)
                }
            }
        }
        // Sky level and its noise from a sample: median and median deviation.
        var sample: [Float] = []
        sample.reserveCapacity(gw * gh / 16 + 1)
        var i = 0
        while i < gray.count { sample.append(gray[i]); i += 17 }
        sample.sort()
        let median = sample[sample.count / 2]
        var deviations = sample.map { abs($0 - median) }
        deviations.sort()
        let sigma = max(1.4826 * deviations[deviations.count / 2], 1e-6)
        let threshold = median + 6 * sigma, faint = median + 3 * sigma
        var found: [Star] = []
        for y in 3..<(gh - 3) {
            for x in 3..<(gw - 3) {
                let v = gray[y * gw + x]
                guard v > threshold else { continue }
                var isPeak = true, lit = 0
                for dy in -1...1 {
                    for dx in -1...1 where dx != 0 || dy != 0 {
                        let n = gray[(y + dy) * gw + x + dx]
                        if n > v || (n == v && (dy < 0 || (dy == 0 && dx < 0))) { isPeak = false }
                        if n > faint { lit += 1 }
                    }
                }
                guard isPeak, lit >= 2 else { continue }
                var sx = 0.0, sy = 0.0, flux = 0.0
                for dy in -3...3 {
                    for dx in -3...3 {
                        let w = Double(max(0, gray[(y + dy) * gw + x + dx] - median))
                        sx += w * Double(dx); sy += w * Double(dy); flux += w
                    }
                }
                guard flux > 0 else { continue }
                let b = Double(bin)
                found.append(Star(x: (Double(x) + sx / flux + 0.5) * b - 0.5, y: (Double(y) + sy / flux + 0.5) * b - 0.5, flux: flux))
            }
        }
        return Array(found.sorted { $0.flux > $1.flux }.prefix(limit))
    }

    // MARK: Alignment

    /// A turn and a shift: where a point of the reference frame lies in another.
    public struct Transform: Equatable, Sendable {
        public var cos = 1.0, sin = 0.0, dx = 0.0, dy = 0.0
        public init(cos: Double = 1, sin: Double = 0, dx: Double = 0, dy: Double = 0) {
            self.cos = cos; self.sin = sin; self.dx = dx; self.dy = dy
        }
        public init(angle: Double, dx: Double, dy: Double) { self.init(cos: Foundation.cos(angle), sin: Foundation.sin(angle), dx: dx, dy: dy) }
        public var angle: Double { atan2(sin, cos) }
        public func apply(_ x: Double, _ y: Double) -> (x: Double, y: Double) { (cos * x - sin * y + dx, sin * x + cos * y + dy) }
    }

    /// The transform that lays the reference's stars on the frame's, starting
    /// from a guess (the frame before, as the sky moves a little each time).
    /// Nil when too few stars agree.
    public static func align(reference: [Star], frame: [Star], guess: Transform = Transform(), scale: Double = 1) -> Transform? {
        guard reference.count >= 5, frame.count >= 5 else { return nil }
        func refine(_ start: Transform, radii: [Double]) -> (Transform, Int, Double)? {
            var t = start
            var count = 0, rms = 0.0
            for radius in radii {
                var pairs: [(Star, Star)] = []
                for r in reference {
                    let p = t.apply(r.x, r.y)
                    var best: Star?, bestD = radius * radius
                    for s in frame {
                        let d = (s.x - p.x) * (s.x - p.x) + (s.y - p.y) * (s.y - p.y)
                        if d < bestD { bestD = d; best = s }
                    }
                    if let best { pairs.append((r, best)) }
                }
                guard pairs.count >= 5 else { return nil }
                // Least squares turn and shift (two-dimensional Procrustes).
                let n = Double(pairs.count)
                let rx = pairs.reduce(0) { $0 + $1.0.x } / n, ry = pairs.reduce(0) { $0 + $1.0.y } / n
                let fx = pairs.reduce(0) { $0 + $1.1.x } / n, fy = pairs.reduce(0) { $0 + $1.1.y } / n
                var a = 0.0, b = 0.0
                for (r, s) in pairs {
                    let ux = r.x - rx, uy = r.y - ry, vx = s.x - fx, vy = s.y - fy
                    a += ux * vx + uy * vy
                    b += ux * vy - uy * vx
                }
                let norm = (a * a + b * b).squareRoot()
                guard norm > 0 else { return nil }
                let c = a / norm, s = b / norm
                t = Transform(cos: c, sin: s, dx: fx - (c * rx - s * ry), dy: fy - (s * rx + c * ry))
                var sum = 0.0
                for (r, st) in pairs { let p = t.apply(r.x, r.y); sum += (st.x - p.x) * (st.x - p.x) + (st.y - p.y) * (st.y - p.y) }
                count = pairs.count
                rms = (sum / n).squareRoot()
            }
            return (t, count, rms)
        }
        let radii = [16.0, 8, 4, 3].map { $0 * scale }
        let enough = max(5, min(reference.count, frame.count) / 4)
        if let (t, count, rms) = refine(guess, radii: radii), count >= enough, rms < 2.5 * scale { return t }
        // The guess was off: let the brightest stars vote for a shift.
        var votes: [Int: (n: Int, dx: Double, dy: Double)] = [:]
        let cell = 8 * scale
        for r in reference.prefix(40) {
            for s in frame.prefix(40) {
                let dx = s.x - r.x, dy = s.y - r.y
                let key = Int((dx / cell).rounded()) &* 100_003 &+ Int((dy / cell).rounded())
                let v = votes[key] ?? (0, 0, 0)
                votes[key] = (v.n + 1, v.dx + dx, v.dy + dy)
            }
        }
        guard let top = votes.values.max(by: { $0.n < $1.n }), top.n >= 4 else { return nil }
        let start = Transform(dx: top.dx / Double(top.n), dy: top.dy / Double(top.n))
        if let (t, count, rms) = refine(start, radii: [24 * scale] + radii), count >= enough, rms < 2.5 * scale { return t }
        return nil
    }

    /// The frame laid onto the reference: each pixel of `out` takes, with
    /// bilinear weights, the frame's value where the transform says it is.
    /// Outside the frame stays zero, alpha included, which is what makes the
    /// sum's alpha the count of frames covering each pixel.
    static func warp(_ frame: UnsafeMutableBufferPointer<Float>, size: Size, by t: Transform, into out: UnsafeMutableBufferPointer<Float>) {
        let w = size.width, h = size.height
        let src = frame.baseAddress!, dst = out.baseAddress!
        DispatchQueue.concurrentPerform(iterations: h) { y in
            var sx = -t.sin * Double(y) + t.dx, sy = t.cos * Double(y) + t.dy
            var o = y * w * 4
            for _ in 0..<w {
                let x0 = Int(sx.rounded(.down)), y0 = Int(sy.rounded(.down))
                if x0 >= 0, y0 >= 0, x0 < w - 1, y0 < h - 1 {
                    let fx = Float(sx - Double(x0)), fy = Float(sy - Double(y0))
                    let i = (y0 * w + x0) * 4, j = i + w * 4
                    let w00 = (1 - fx) * (1 - fy), w10 = fx * (1 - fy), w01 = (1 - fx) * fy, w11 = fx * fy
                    for c in 0..<4 {
                        dst[o + c] = src[i + c] * w00 + src[i + 4 + c] * w10 + src[j + c] * w01 + src[j + 4 + c] * w11
                    }
                } else {
                    dst[o] = 0; dst[o + 1] = 0; dst[o + 2] = 0; dst[o + 3] = 0
                }
                o += 4
                sx += t.cos; sy += t.sin
            }
        }
    }

    // MARK: Deep sky

    public struct Stacked: Sendable {
        public let size: Size
        /// Frames that went in, and those left out because their stars could
        /// not be matched (cloud, a knock, daylight).
        public let used: Int
        public let skipped: [String]
        public let stars: Int
    }

    /// The core, apart from files so it can be tried on made-up skies: frames
    /// come from `load`, which fills the buffer it is given with frame `i`.
    /// Leaves the mean in `sum` (alpha: how many frames covered the pixel).
    public static func accumulate(count: Int, size: Size, scratch: Scratch, dark: UnsafeMutableBufferPointer<Float>?,
                           names: (Int) -> String, load: (Int, UnsafeMutableBufferPointer<Float>) throws -> Void,
                           progress: (Double) -> Void) throws -> (sum: UnsafeMutableBufferPointer<Float>, result: Stacked) {
        let n = size.width * size.height * 4
        let frame = try scratch.floats(n, name: "frame"), turned = try scratch.floats(n, name: "turned"), sum = try scratch.floats(n, name: "sum")
        var reference: [Star] = [], last = Transform()
        var used = 0, skipped: [String] = []
        let rule = Double(max(1, size.width / 1600))     // star positions are good to a fraction of a binned pixel
        for i in 0..<count {
            try load(i, frame)
            if let dark { vDSP_vsub(dark.baseAddress!, 1, frame.baseAddress!, 1, frame.baseAddress!, 1, vDSP_Length(n)) }
            // After the dark, alpha is 0: put it back, and keep the sky above zero.
            var zero: Float = 0
            vDSP_vthr(frame.baseAddress!, 1, &zero, frame.baseAddress!, 1, vDSP_Length(n))
            var one: Float = 1
            vDSP_vfill(&one, frame.baseAddress! + 3, 4, vDSP_Length(n / 4))
            let found = stars(frame, size: size)
            if reference.isEmpty {
                guard found.count >= 5 else { skipped.append(names(i)); progress(Double(i + 1) / Double(count)); continue }
                reference = found
                vDSP_vadd(sum.baseAddress!, 1, frame.baseAddress!, 1, sum.baseAddress!, 1, vDSP_Length(n))
                used += 1
            } else if let t = align(reference: reference, frame: found, guess: last, scale: rule) {
                last = t
                warp(frame, size: size, by: t, into: turned)
                vDSP_vadd(sum.baseAddress!, 1, turned.baseAddress!, 1, sum.baseAddress!, 1, vDSP_Length(n))
                used += 1
            } else {
                skipped.append(names(i))
            }
            progress(Double(i + 1) / Double(count))
        }
        guard used > 0 else { throw Failure(text: "No stars found to line the frames up by") }
        // The mean where anything landed.
        let p = sum.baseAddress!
        DispatchQueue.concurrentPerform(iterations: size.height) { y in
            var o = y * size.width * 4
            for _ in 0..<size.width {
                let weight = p[o + 3]
                if weight > 0 { p[o] /= weight; p[o + 1] /= weight; p[o + 2] /= weight }
                o += 4
            }
        }
        return (sum, Stacked(size: size, used: used, skipped: skipped, stars: reference.count))
    }

    /// Lights (and darks, if any) into one picture. Writes a 16-bit TIFF in
    /// linear light for editing and a stretched JPEG to look at.
    public static func stack(lights: [URL], darks: [URL], scale: Double, scratchParent: URL, tiff: URL, preview: URL,
                             progress: (Double) -> Void = { _ in }) throws -> Stacked {
        guard let first = lights.first, let size = size(of: first, scale: scale) else { throw Failure(text: "No frames to stack") }
        let need = scratchBytes(width: size.width, height: size.height, darks: !darks.isEmpty)
        let free = freeBytes(at: scratchParent)
        guard free > need + 500_000_000 else {
            throw Failure(text: "Scratch space: \(ByteCountFormatter.string(fromByteCount: need, countStyle: .file)) needed, "
                          + "\(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free on \(scratchParent.path)")
        }
        let scratch = try Scratch(in: scratchParent)
        let n = size.width * size.height * 4
        let total = Double(lights.count + darks.count) + 1
        var dark: UnsafeMutableBufferPointer<Float>?
        if !darks.isEmpty {
            // The master dark: the mean of the darks, read one at a time.
            let master = try scratch.floats(n, name: "dark"), one = try scratch.floats(n, name: "darkframe")
            for (i, url) in darks.enumerated() {
                try read(url, scale: scale, size: size, into: one)
                vDSP_vadd(master.baseAddress!, 1, one.baseAddress!, 1, master.baseAddress!, 1, vDSP_Length(n))
                progress(Double(i + 1) / total)
            }
            var count = Float(darks.count)
            vDSP_vsdiv(master.baseAddress!, 1, &count, master.baseAddress!, 1, vDSP_Length(n))
            dark = master
        }
        let (sum, result) = try accumulate(count: lights.count, size: size, scratch: scratch, dark: dark,
                                           names: { lights[$0].lastPathComponent },
                                           load: { try read(lights[$0], scale: scale, size: size, into: $1) },
                                           progress: { progress((Double(darks.count) + $0 * Double(lights.count)) / total) })
        try write16(sum, size: size, to: tiff)
        try FujiMake.write(try stretched(sum, size: size), to: preview)
        progress(1)
        return result
    }

    /// The mean as a 16-bit TIFF in linear sRGB: nothing stretched, nothing
    /// clipped that was not already, for whatever does the processing next.
    static func write16(_ sum: UnsafeMutableBufferPointer<Float>, size: Size, to url: URL) throws {
        let w = size.width, h = size.height
        var pixels = [UInt16](repeating: 65535, count: w * h * 4)
        let p = sum.baseAddress!
        pixels.withUnsafeMutableBufferPointer { out in
            let o = out.baseAddress!
            DispatchQueue.concurrentPerform(iterations: h) { y in
                var i = y * w * 4
                for _ in 0..<w {
                    for c in 0..<3 { o[i + c] = UInt16(min(65535, max(0, p[i + c] * 65535))) }
                    i += 4
                }
            }
        }
        let data = pixels.withUnsafeBufferPointer { Data(buffer: $0) } as CFData
        guard let provider = CGDataProvider(data: data),
              let image = CGImage(width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: w * 8,
                                  space: CGColorSpace(name: CGColorSpace.linearSRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw Failure(text: "Could not build the stacked picture") }
        try FujiMake.write(image, to: url, type: .tiff)
    }

    /// The mean made visible: the sky's level taken off each channel (which
    /// also evens out its colour), then an arcsinh curve that lifts the faint
    /// without burning the stars.
    public static func stretched(_ sum: UnsafeMutableBufferPointer<Float>, size: Size) throws -> CGImage {
        let w = size.width, h = size.height
        let p = sum.baseAddress!
        var black = [Float](repeating: 0, count: 3), white = [Float](repeating: 1, count: 3)
        for c in 0..<3 {
            var sample: [Float] = []
            sample.reserveCapacity(w * h / 97 + 1)
            var i = c
            while i < w * h * 4 { if p[i - c + 3] > 0 { sample.append(p[i]) }; i += 97 * 4 }
            guard sample.count > 16 else { continue }
            sample.sort()
            black[c] = sample[sample.count / 2]
            white[c] = max(sample[min(sample.count - 1, Int(Double(sample.count) * 0.9995))], black[c] + 1e-4)
        }
        let range = (0..<3).map { white[$0] - black[$0] }.max() ?? 1
        let strength: Float = 60, norm = asinh(strength)
        var out = [UInt8](repeating: 255, count: w * h * 4)
        out.withUnsafeMutableBufferPointer { buffer in
            let o = buffer.baseAddress!
            DispatchQueue.concurrentPerform(iterations: h) { y in
                var i = y * w * 4
                for _ in 0..<w {
                    for c in 0..<3 {
                        let v = max(0, (p[i + c] - black[c]) / range)
                        // A little pedestal, so the sky is dark grey and not a hole.
                        let s = 0.04 + 0.96 * asinh(strength * v) / norm
                        o[i + c] = UInt8(min(255, max(0, s * 255)))
                    }
                    i += 4
                }
            }
        }
        guard let image = FujiMake.image(out, width: w, height: h) else { throw Failure(text: "Could not build the preview") }
        return image
    }

    // MARK: Star trails

    /// Every pixel at its brightest across the frames: the stars' paths drawn
    /// by their own light, the ground as it was. From the pictures as the
    /// camera rendered them, which is what trails are made of.
    public static func trails(_ files: [URL], maxPixel: Int = 6000, progress: (Double) -> Void = { _ in }) throws -> CGImage {
        guard let first = files.first.flatMap({ FujiMake.load($0, maxPixel: maxPixel) }) else { throw Failure(text: "No frames for trails") }
        let width = first.width, height = first.height
        var output = FujiMake.rgba(first, width: width, height: height)
        progress(1 / Double(files.count))
        for (k, url) in files.dropFirst().enumerated() {
            guard let frame = FujiMake.load(url, maxPixel: maxPixel) else { throw Failure(text: "Cannot read \(url.lastPathComponent)") }
            let pixels = FujiMake.rgba(frame, width: width, height: height)
            vDSP_vmaxD_bytes(pixels, &output)
            progress(Double(k + 2) / Double(files.count))
        }
        guard let image = FujiMake.image(output, width: width, height: height) else { throw Failure(text: "Could not build the trails") }
        return image
    }

    /// Element-wise maximum of two byte arrays into the second.
    private static func vDSP_vmaxD_bytes(_ a: [UInt8], _ b: inout [UInt8]) {
        let count = min(a.count, b.count)
        a.withUnsafeBufferPointer { ap in
            b.withUnsafeMutableBufferPointer { bp in
                let x = ap.baseAddress!, y = bp.baseAddress!
                DispatchQueue.concurrentPerform(iterations: 16) { part in
                    let from = count * part / 16, to = count * (part + 1) / 16
                    for i in from..<to where x[i] > y[i] { y[i] = x[i] }
                }
            }
        }
    }
}
