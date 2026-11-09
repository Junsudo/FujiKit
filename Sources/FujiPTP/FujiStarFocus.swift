import Foundation

/// Focus on stars by numbers rather than by eye: the half-flux diameter of the
/// brightest stars in a patch of liveview, smallest when sharp.
public enum FujiStarFocus {
    public struct Reading: Equatable, Sendable {
        /// Half-flux diameter in pixels of the patch, averaged over the stars found.
        public let hfd: Double
        /// Brightest pixel over the background, 0 to 1.
        public let peak: Double
        public let stars: Int
        public init(hfd: Double, peak: Double, stars: Int) {
            self.hfd = hfd; self.peak = peak; self.stars = stars
        }
    }

    /// `gray` is row-major luminance from 0 to 1.
    public static func measure(gray: [Float], width: Int, height: Int, maxStars: Int = 5) -> Reading? {
        guard width > 8, height > 8, gray.count == width * height else { return nil }
        var sorted = gray
        sorted.sort()
        let background = Double(sorted[sorted.count / 2])
        // Noise from the spread of the darker half, which stars do not reach.
        let noise = max(0.004, Double(sorted[sorted.count * 3 / 4] - sorted[sorted.count / 4]) / 1.35)
        let threshold = background + max(6 * noise, 0.06)
        var work = gray
        var hfds: [Double] = []
        var brightest = 0.0
        let radius = max(6, min(width, height) / 10)
        for _ in 0..<maxStars {
            var best = -1, top: Float = 0
            for i in work.indices where work[i] > top { top = work[i]; best = i }
            guard best >= 0, Double(top) > threshold else { break }
            let cx = best % width, cy = best / width
            var flux = 0.0, weighted = 0.0
            for y in max(0, cy - radius)...min(height - 1, cy + radius) {
                for x in max(0, cx - radius)...min(width - 1, cx + radius) {
                    let dx = Double(x - cx), dy = Double(y - cy)
                    let r = (dx * dx + dy * dy).squareRoot()
                    guard r <= Double(radius) else { continue }
                    let f = max(0, Double(gray[y * width + x]) - background)
                    flux += f
                    weighted += f * r
                    work[y * width + x] = 0    // this star is counted once
                }
            }
            if flux > 0 { hfds.append(2 * weighted / flux) }
            brightest = max(brightest, Double(top) - background)
        }
        guard !hfds.isEmpty else { return nil }
        return Reading(hfd: hfds.reduce(0, +) / Double(hfds.count), peak: brightest, stars: hfds.count)
    }

    /// Sharpness of any subject: the mean size of the Laplacian over the patch.
    /// Higher is sharper; the number only means something against itself.
    public static func contrast(gray: [Float], width: Int, height: Int) -> Double {
        guard width > 2, height > 2, gray.count == width * height else { return 0 }
        var total = 0.0
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let i = y * width + x
                total += Double(abs(4 * gray[i] - gray[i - 1] - gray[i + 1] - gray[i - width] - gray[i + width]))
            }
        }
        return 1000 * total / Double((width - 2) * (height - 2))
    }

    /// The position where the measured size bottoms out: a parabola through the
    /// lowest point and its neighbours, or the lowest point itself.
    public static func best(_ samples: [(position: Int, hfd: Double)]) -> Int? {
        let s = samples.sorted { $0.position < $1.position }
        guard let low = s.indices.min(by: { s[$0].hfd < s[$1].hfd }) else { return nil }
        guard low > 0, low < s.count - 1 else { return s[low].position }
        let (x0, y0) = (Double(s[low - 1].position), s[low - 1].hfd)
        let (x1, y1) = (Double(s[low].position), s[low].hfd)
        let (x2, y2) = (Double(s[low + 1].position), s[low + 1].hfd)
        let d = (x0 - x1) * (x0 - x2) * (x1 - x2)
        guard d != 0 else { return s[low].position }
        let a = (x2 * (y1 - y0) + x1 * (y0 - y2) + x0 * (y2 - y1)) / d
        let b = (x2 * x2 * (y0 - y1) + x1 * x1 * (y2 - y0) + x0 * x0 * (y1 - y2)) / d
        guard a > 0 else { return s[low].position }
        let vertex = -b / (2 * a)
        return Int(min(max(vertex, x0), x2).rounded())
    }

    /// Lens position for a place on the near-to-infinity scale, from pairs seen
    /// so far. The scale is far from linear: on the GFX100RF 485 is infinity and
    /// 679 already 0.31 of the way towards the nearest focus.
    public static func position(forScale target: Double, seen: [(position: Int, scale: Double)],
                                infinity: Int, nearest: Int) -> Int {
        var points = seen.map { (Double($0.scale), Double($0.position)) }
        points.append((1, Double(infinity)))
        points.append((0, Double(nearest)))
        points.sort { $0.0 < $1.0 }
        let t = min(1, max(0, target))
        for i in 1..<points.count where points[i].0 >= t {
            let (s0, p0) = points[i - 1], (s1, p1) = points[i]
            let f = s1 > s0 ? (t - s0) / (s1 - s0) : 0
            return Int((p0 + (p1 - p0) * f).rounded())
        }
        return infinity
    }
}
