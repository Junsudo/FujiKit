import Foundation

/// A night's run worked out before it starts: how long each frame may be, how
/// many frames a total exposure takes, what stacking them buys, how long it
/// all lasts and what it costs in disk and in sky drifting out of the frame.
public struct FujiAstroPlan: Equatable, Codable, Sendable {
    public enum Target: String, Codable, CaseIterable, Sendable {
        case deepSky, milkyWay, trails
        public var label: String {
            switch self {
            case .deepSky: return "Deep sky"
            case .milkyWay: return "Milky Way"
            case .trails: return "Star trails"
            }
        }
    }

    /// How round the stars must stay: the NPF rule's factor.
    public enum Sharpness: Int, Codable, CaseIterable, Sendable {
        case pinpoint = 1, normal = 2, relaxed = 3
        public var label: String {
            switch self {
            case .pinpoint: return "Pinpoint"
            case .normal: return "Normal"
            case .relaxed: return "Relaxed"
            }
        }
    }

    public var target: Target
    /// One frame's exposure.
    public var subSeconds: Int
    /// The exposure all the frames add up to.
    public var totalMinutes: Int
    public var darks: Int
    /// On a star tracker: the sky does not drift and the frame may be long.
    public var tracked: Bool
    public var sharpness: Sharpness

    public init(target: Target = .deepSky, subSeconds: Int = 7, totalMinutes: Int = 30, darks: Int = 10,
                tracked: Bool = false, sharpness: Sharpness = .pinpoint) {
        self.target = target; self.subSeconds = subSeconds; self.totalMinutes = totalMinutes
        self.darks = darks; self.tracked = tracked; self.sharpness = sharpness
    }

    /// The GFX100RF: a fixed 35 mm lens over 11648 pixels in 43.8 mm.
    public static let focalLength = 35.0, pixelPitch = 3.76, sensorWidth = 11648.0
    /// A bulb frame's exposure, then the time to close, write and start again
    /// (as `FujiSequencePlan.period` has it).
    public static let overhead = 3

    /// Where each kind of night starts from, at this aperture.
    public static func suggested(_ target: Target, aperture: Double) -> FujiAstroPlan {
        switch target {
        case .deepSky:
            return FujiAstroPlan(target: target, subSeconds: limit(aperture: aperture, sharpness: .pinpoint), totalMinutes: 30, darks: 10)
        case .milkyWay:
            let sub = limit(aperture: aperture, sharpness: .normal)
            return FujiAstroPlan(target: target, subSeconds: sub, totalMinutes: max(1, sub * 16 / 60), darks: 4, sharpness: .normal)
        case .trails:
            return FujiAstroPlan(target: target, subSeconds: 30, totalMinutes: 60, darks: 0, sharpness: .relaxed)
        }
    }

    /// The longest frame with stars still points on a fixed tripod, by the
    /// simplified NPF rule: (35 x aperture + 30 x pixel pitch) / focal length,
    /// times the sharpness factor. Worst case, a star on the celestial equator.
    public static func npfSeconds(aperture: Double, sharpness: Sharpness) -> Double {
        Double(sharpness.rawValue) * (35 * aperture + 30 * pixelPitch) / focalLength
    }
    public static func limit(aperture: Double, sharpness: Sharpness) -> Int {
        max(1, Int(npfSeconds(aperture: aperture, sharpness: sharpness).rounded(.down)))
    }

    /// Frames it takes to add up to the total.
    public var frames: Int { max(1, Int((Double(totalMinutes * 60) / Double(max(1, subSeconds))).rounded(.up))) }
    public var integrationSeconds: Int { frames * subSeconds }

    /// Stacking N frames divides the random noise by the square root of N.
    public var noiseDivisor: Double { Double(frames).squareRoot() }
    /// The same in stops of sensitivity gained.
    public var stopsGained: Double { log2(noiseDivisor) }
    /// Frames it would take to halve the noise once more: four times as many.
    public var framesToHalveAgain: Int { frames * 4 }

    public var lightsSeconds: Int { frames * (subSeconds + Self.overhead) }
    public var wallSeconds: Int { (frames + darks) * (subSeconds + Self.overhead) }

    /// How far the sky moves across the sensor during the lights, in pixels:
    /// the earth's turn times focal length over pixel pitch. Zero on a tracker.
    public var driftPixels: Double {
        tracked ? 0 : 7.2921e-5 * Double(lightsSeconds) * Self.focalLength * 1000 / Self.pixelPitch
    }
    /// The share of the frame every light still covers once aligned.
    public var overlap: Double { max(0, 1 - driftPixels / Self.sensorWidth) }

    /// The arc a star draws over the run: 15.04 degrees an hour at the equator.
    public var trailDegrees: Double { 15.041 * Double(lightsSeconds) / 3600 }

    /// True when the frame is longer than the stars stay round for.
    public func trailsInFrame(aperture: Double) -> Bool {
        target != .trails && !tracked && subSeconds > Self.limit(aperture: aperture, sharpness: sharpness)
    }

    public func bytes(perFrame: Int64) -> Int64 { Int64(frames + darks) * perFrame }

    /// The run as the sequence runner takes it.
    public var sequence: FujiSequencePlan {
        FujiSequencePlan(kind: .interval, frames: frames, seconds: 1, bulbSeconds: subSeconds, darkFrames: darks)
    }

    /// "42 min", "1 h 05 min".
    public static func duration(_ seconds: Int) -> String {
        let m = Int((Double(seconds) / 60).rounded())
        if m < 1 { return "\(seconds) s" }
        return m < 60 ? "\(m) min" : "\(m / 60) h \(String(format: "%02d", m % 60)) min"
    }
}
