import Foundation

/// What to do with a property write before it touches the wire.
public enum WritePreflight: Equatable {
    /// Advertised (or capabilities unknown) and legal — send as is.
    case send
    /// The camera does not advertise the property right now. The write is
    /// still sent (an unadvertised property is not proven dead), but the
    /// caller must not paint the value until the camera confirms it.
    case dropped
    /// Scalar value off the camera's enum — send the nearest legal value.
    case snap(Int64)
    /// Never sent: wireless-unwritable, or a named-enum value the camera
    /// does not list (labels are not a number line, nearest is nonsense).
    case refused(String)
}

/// A write whose camera-side fate is still open: the event stream may
/// restore a different value within `window` seconds (the body's setting
/// wins), which the tile must reflect instead of the value we asked for.
public struct PendingWrite: Equatable {
    public let code: UInt16
    public let value: Int64
    public let at: TimeInterval
    public init(code: UInt16, value: Int64, at: TimeInterval) {
        self.code = code; self.value = value; self.at = at
    }
}

public enum EventVerdict: Equatable {
    /// The event carries the value we wrote.
    case confirmed
    /// The camera restored another value inside the window.
    case reverted(Int64)
    /// Different property, or outside the window.
    case unrelated
}

public enum WritePolicy {
    /// - legal: the camera's advertised enum for `code` (empty when none).
    /// - advertised: nil when 0x902B has not been read yet.
    public static func preflight(code: UInt16, value: Int64, legal: [Int64], advertised: Bool?) -> WritePreflight {
        if FujiHelpers.wirelessUnwritable.contains(code) { return .refused("wireless-unwritable") }
        if !legal.isEmpty, !legal.contains(value) {
            // The camera's own enum decides. Snap only where "nearest" means
            // something (aperture, EV, kelvin, tone); a named enum is a set
            // of labels, so an off-list value is refused outright.
            if case .named = FujiPropertyValues.presentation(for: code) {
                return .refused("not in the camera's list \(legal)")
            }
            if let nearest = legal.min(by: { abs($0 - value) < abs($1 - value) }) { return .snap(nearest) }
        }
        if advertised == false { return .dropped }
        return .send
    }

    public static func classify(event code: UInt16, value: Int64, pending: PendingWrite?,
                                now: TimeInterval, window: TimeInterval = 1.5) -> EventVerdict {
        guard let p = pending, p.code == code, now >= p.at, now - p.at <= window else { return .unrelated }
        return value == p.value ? .confirmed : .reverted(value)
    }
}
