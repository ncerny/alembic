import Foundation

/// The meeting window showing another participant's share, in global screen
/// points with a top-left origin. `surfaceFrame` is the shared content, if known.
public struct ShareTarget: Sendable, Equatable {
    public let pid: Int32
    public let windowFrame: CGRect
    public let surfaceFrame: CGRect?

    public init(pid: Int32, windowFrame: CGRect, surfaceFrame: CGRect?) {
        self.pid = pid
        self.windowFrame = windowFrame
        self.surfaceFrame = surfaceFrame
    }
}

/// One reading of a meeting app's share state.
public enum ShareReading: Sendable, Equatable {
    case none
    case selfSharing
    case other(ShareTarget)
}

/// Debounces share readings: 2 consecutive `.other` readings start a share,
/// 3 consecutive readings that are not `.other` end it.
public struct ShareStateMachine: Sendable {
    public static let readingsToStart = 2
    public static let readingsToEnd = 3

    private var otherStreak = 0
    private var missStreak = 0
    private var target: ShareTarget?
    private var active = false

    public init() {}

    /// Feeds one reading and returns the active share target, if any.
    public mutating func ingest(_ reading: ShareReading) -> ShareTarget? {
        if case .other(let latest) = reading {
            otherStreak += 1
            missStreak = 0
            target = latest
            if otherStreak >= Self.readingsToStart { active = true }
        } else {
            otherStreak = 0
            missStreak += 1
            if missStreak >= Self.readingsToEnd { active = false }
        }
        return active ? target : nil
    }
}
