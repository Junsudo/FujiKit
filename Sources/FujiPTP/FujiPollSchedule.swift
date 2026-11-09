import Foundation

/// What to ask the camera on this tick. Every call is a USB or Wi-Fi round trip
/// taken from the liveview, so nothing is read that cannot have changed: with
/// PC priority the body's dials are dead, and most values only move when the
/// app writes them, which reads back at once anyway.
public struct FujiPollSchedule {
    public struct Due: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let dials = Due(rawValue: 1 << 0)        // exposure values
        public static let values = Due(rawValue: 1 << 1)       // every other value
        public static let dialOptions = Due(rawValue: 1 << 2)
        public static let options = Due(rawValue: 1 << 3)      // what every setting allows
        public static let mode = Due(rawValue: 1 << 4)         // still or movie
        public static let status = Due(rawValue: 1 << 5)       // battery, card, shutter count, Mac disk
        public static let faces = Due(rawValue: 1 << 6)
        public static let focus = Due(rawValue: 1 << 7)        // position and range, manual focus
        public static let scale = Due(rawValue: 1 << 8)        // the near-to-infinity indicator
        public static let locks = Due(rawValue: 1 << 9)
        public static let area = Due(rawValue: 1 << 10)        // AF frame and its limits
        public static let recording = Due(rawValue: 1 << 11)
        public static let remaining = Due(rawValue: 1 << 12)
        public static let buffer = Due(rawValue: 1 << 13)
    }

    public struct State: Sendable {
        public var bodyLocked = true
        public var manualFocus = false
        public var facesWanted = false
        public var pictureShown = true
        public var movie = false
        public var recording = false
        public var busy = false            // shooting, a sequence, or files on their way
        public var written = false         // the app changed something since the last tick
        public var shot = false            // a picture arrived since the last tick
        public var liveViewPaused = false  // stopped on purpose: do not restart it
        public init() {}
    }

    private var last: [Int: TimeInterval] = [:]
    private var started = false

    public init() {}

    public mutating func due(at now: TimeInterval, _ s: State) -> Due {
        var due: Due = []
        func every(_ item: Due, _ seconds: Double) {
            if now - (last[item.rawValue] ?? -.infinity) >= seconds - 0.01 {
                due.insert(item)
                last[item.rawValue] = now
            }
        }
        func force(_ item: Due) { due.insert(item); last[item.rawValue] = now }

        if !started {
            started = true
            for item: Due in [.dials, .values, .dialOptions, .options, .mode, .status, .scale, .locks, .area] { force(item) }
        }
        every(.dials, s.bodyLocked ? 5 : 2)
        every(.values, s.bodyLocked ? 20 : 5)
        every(.dialOptions, 10)
        every(.options, 30)
        every(.mode, s.bodyLocked ? 10 : 3)
        every(.status, 30)
        every(.locks, s.bodyLocked ? 20 : 3)
        every(.area, s.bodyLocked ? 20 : 5)
        if s.written { for item: Due in [.options, .mode, .locks, .area] { force(item) } }
        if s.shot { force(.status) }
        if s.facesWanted && s.pictureShown { every(.faces, 1) }
        if s.manualFocus { every(.focus, 1); every(.scale, 1) } else { every(.scale, 5) }
        if s.movie {
            every(.recording, s.recording ? 1 : 3)
            every(.remaining, s.recording ? 10 : 30)
        }
        every(.buffer, s.busy ? 1 : 15)
        return due
    }
}
