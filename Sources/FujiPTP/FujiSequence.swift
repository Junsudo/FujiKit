import Foundation

/// A run of pictures the app takes by itself.
public struct FujiSequencePlan: Equatable, Codable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable { case interval, exposure, focus }

    public var kind: Kind
    public var frames: Int
    /// From one frame's start to the next. Interval only.
    public var seconds: Int
    /// Thirds of a stop between frames. Exposure only.
    public var evThirds: Int
    /// Focus steps between frames, positive towards infinity. Focus only.
    public var focusStep: Int
    /// Bulb exposure per frame in seconds; 0 uses the camera's shutter. Interval only.
    public var bulbSeconds: Int
    /// Frames with the lens covered after the run, at the same exposure.
    public var darkFrames: Int

    public init(kind: Kind = .interval, frames: Int = 10, seconds: Int = 10, evThirds: Int = 3, focusStep: Int = 4,
                bulbSeconds: Int = 0, darkFrames: Int = 0) {
        self.kind = kind
        self.frames = frames
        self.seconds = seconds
        self.evThirds = evThirds
        self.focusStep = focusStep
        self.bulbSeconds = bulbSeconds
        self.darkFrames = darkFrames
    }

    // Plans saved before bulb and darks existed still load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(Kind.self, forKey: .kind)
        frames = try c.decode(Int.self, forKey: .frames)
        seconds = try c.decode(Int.self, forKey: .seconds)
        evThirds = try c.decode(Int.self, forKey: .evThirds)
        focusStep = try c.decode(Int.self, forKey: .focusStep)
        bulbSeconds = try c.decodeIfPresent(Int.self, forKey: .bulbSeconds) ?? 0
        darkFrames = try c.decodeIfPresent(Int.self, forKey: .darkFrames) ?? 0
    }

    /// From one frame's start to the next: a bulb frame needs its exposure and
    /// a moment to write before the next can begin.
    public var period: Int { bulbSeconds > 0 ? max(seconds, bulbSeconds + 3) : max(1, seconds) }

    /// The darks: as many frames, same exposure, back to back.
    public var darks: FujiSequencePlan? {
        guard kind == .interval, darkFrames > 0 else { return nil }
        return FujiSequencePlan(kind: .interval, frames: darkFrames, seconds: 1, bulbSeconds: bulbSeconds)
    }

    public struct Frame: Equatable, Sendable {
        public let index: Int
        /// Offset from the exposure the run started at, in thirds of a stop.
        public let evOffset: Int
        /// Lens movement before this frame, relative to the frame before it.
        public let focusMove: Int
        /// Seconds after the run started that this frame is due.
        public let due: Double
    }

    public var shots: [Frame] {
        let count = max(1, frames)
        return (0..<count).map { i in
            switch kind {
            case .interval:
                return Frame(index: i, evOffset: 0, focusMove: 0, due: Double(i * period))
            case .exposure:
                // Metered frame first, then outwards: 0, -1, +1, -2, +2.
                let reach = (i + 1) / 2
                return Frame(index: i, evOffset: (i % 2 == 1 ? -reach : reach) * evThirds, focusMove: 0, due: 0)
            case .focus:
                return Frame(index: i, evOffset: 0, focusMove: i == 0 ? 0 : focusStep, due: 0)
            }
        }
    }

    /// The exposure compensation for an offset. The EV control counts tenths
    /// of a third, so +1 stop is 30. Nil when the camera has no such value.
    public static func evValue(base: Int, thirds: Int, options: [Int]) -> Int? {
        let target = base + thirds * 10
        return options.contains(target) ? target : nil
    }

    /// The shutter for an offset, in manual. Longer is brighter. Nil past the
    /// end of the ladder rather than a silently repeated exposure.
    public static func shutterValue(base: Int, thirds: Int, options: [Int]) -> Int? {
        let timed = options.filter { $0 > 0 }
        guard base > 0, !timed.isEmpty else { return nil }
        let target = log2(Double(base)) + Double(thirds) / 3
        let nearest = timed.min { abs(log2(Double($0)) - target) < abs(log2(Double($1)) - target) }!
        return abs(log2(Double(nearest)) - target) < 1.0 / 6 ? nearest : nil
    }
}

/// Runs a plan. Everything that touches the camera comes in as a closure, so
/// the same code runs against a stand-in in the unit test.
public struct FujiSequenceRunner: Sendable {
    public enum Outcome: Equatable, Sendable {
        case finished(Int)
        case stopped(Int)
        case failed(Int, String)
    }

    public var prepare: @Sendable (FujiSequencePlan.Frame) async throws -> Void
    public var shoot: @Sendable () async throws -> Void
    /// Waits for the frame to land; false when it never does.
    public var arrived: @Sendable () async -> Bool
    /// A reason to end the run early: the card is full, the battery is out.
    public var veto: @Sendable () async -> String?
    public var progress: @Sendable (Int) async -> Void
    /// Undoes `prepare`, however the run ended.
    public var finish: @Sendable () async -> Void
    public var now: @Sendable () -> TimeInterval
    public var sleep: @Sendable (TimeInterval) async -> Void

    public init(prepare: @escaping @Sendable (FujiSequencePlan.Frame) async throws -> Void,
                shoot: @escaping @Sendable () async throws -> Void,
                arrived: @escaping @Sendable () async -> Bool,
                veto: @escaping @Sendable () async -> String?,
                progress: @escaping @Sendable (Int) async -> Void,
                finish: @escaping @Sendable () async -> Void,
                now: @escaping @Sendable () -> TimeInterval,
                sleep: @escaping @Sendable (TimeInterval) async -> Void) {
        self.prepare = prepare
        self.shoot = shoot
        self.arrived = arrived
        self.veto = veto
        self.progress = progress
        self.finish = finish
        self.now = now
        self.sleep = sleep
    }

    public func run(_ plan: FujiSequencePlan) async -> Outcome {
        let start = now()
        var done = 0
        var outcome = Outcome.finished(plan.shots.count)
        frames: for frame in plan.shots {
            // A frame that ran long pushes the next one back; it does not
            // cause a catch-up burst.
            while now() - start < frame.due {
                if Task.isCancelled { break }
                await sleep(min(0.25, frame.due - (now() - start)))
            }
            if Task.isCancelled { outcome = .stopped(done); break frames }
            if let reason = await veto() { outcome = .failed(done, reason); break frames }
            do {
                try await prepare(frame)
                try await shoot()
            } catch {
                outcome = .failed(done, error.localizedDescription)
                break frames
            }
            guard await arrived() else {
                outcome = .failed(done, "Frame \(frame.index + 1) did not arrive")
                break frames
            }
            done += 1
            await progress(done)
        }
        await finish()
        return outcome
    }
}

/// A set of camera values kept under a name.
public struct FujiPreset: Equatable, Codable, Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let values: [String: Int]

    public init(name: String, values: [String: Int]) {
        self.name = name
        self.values = values
    }

    /// What has to be written to get there, in table order: the mode comes
    /// first because it decides what the later values may be.
    public func changes(from current: [String: Int], order: [String]) -> [(id: String, value: Int)] {
        order.compactMap { id in
            guard let wanted = values[id], current[id] != wanted else { return nil }
            return (id, wanted)
        }
    }
}

/// Room for a run before it starts: frames times the size of the last shot
/// against the Mac's free space (keeping a 2 GB margin, where the app already
/// moves to the card), and against the shots the card says it has left.
public enum FujiSequenceRoom {
    public enum Short: Equatable, Sendable {
        /// The Mac takes this many frames of the run.
        case mac(fits: Int)
        /// The card takes this many frames of the run.
        case card(fits: Int)
    }

    public static let macMargin: Int64 = 2_000_000_000

    public static func check(frames: Int, bytesPerFrame: Int64?, macFree: Int64?, cardShots: Int?,
                             toMac: Bool, toCard: Bool) -> [Short] {
        var out: [Short] = []
        if toMac, let per = bytesPerFrame, per > 0, let free = macFree {
            let fits = Int(max(0, free - macMargin) / per)
            if fits < frames { out.append(.mac(fits: fits)) }
        }
        if toCard, let left = cardShots, left < frames { out.append(.card(fits: left)) }
        return out
    }

    /// "132 shots" from the card readout; nil when it gave gigabytes instead.
    public static func shots(in readout: String?) -> Int? {
        guard let r = readout, r.hasSuffix(" shots") else { return nil }
        return Int(r.dropLast(6))
    }
}
