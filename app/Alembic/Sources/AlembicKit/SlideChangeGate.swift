import Foundation

/// Decides which captures are slide candidates: content that differs from the
/// last candidate and has settled, paced by a minimum interval. Pure and stateful.
public struct SlideChangeGate: Sendable {
    /// Timing rules, in session seconds.
    public struct Configuration: Sendable, Equatable {
        /// Non-moving content must hold this long before it is a candidate.
        public var settleSeconds: Double
        /// Minimum time between two candidates.
        public var minCandidateInterval: Double
        /// A change that never settles is emitted after this long.
        public var maxPendingSeconds: Double
        public var fingerprint: SlideFingerprint.Configuration

        public init(
            settleSeconds: Double = 1.5,
            minCandidateInterval: Double = 5,
            maxPendingSeconds: Double = 5,
            fingerprint: SlideFingerprint.Configuration = .default
        ) {
            self.settleSeconds = settleSeconds
            self.minCandidateInterval = minCandidateInterval
            self.maxPendingSeconds = maxPendingSeconds
            self.fingerprint = fingerprint
        }

        public static let `default` = Configuration()
    }

    public enum Decision: Sendable, Equatable {
        case noMaterialChange
        case pending
        case candidate
    }

    public let configuration: Configuration
    private var reference: SlideFingerprint?
    private var previous: SlideFingerprint?
    private var settleAnchor: (fingerprint: SlideFingerprint, since: Double)?
    private var pendingSince: Double?
    private var lastCandidateAt: Double?

    public init(configuration: Configuration = .default) {
        self.configuration = configuration
    }

    /// Feeds one capture taken at session time `time`; the previous capture is its motion sample.
    public mutating func observe(_ fingerprint: SlideFingerprint, at time: Double) -> Decision {
        let c = configuration
        let motion = previous
        previous = fingerprint

        let differs = reference.map {
            SlideFingerprint.compare($0, fingerprint, motionSample: motion, configuration: c.fingerprint).changed
        } ?? true
        guard differs else {
            settleAnchor = nil
            pendingSince = nil
            return .noMaterialChange
        }

        if pendingSince == nil { pendingSince = time }
        if let anchor = settleAnchor,
           !SlideFingerprint.compare(anchor.fingerprint, fingerprint, motionSample: motion, configuration: c.fingerprint).changed {
            // Non-moving content unchanged since the anchor.
        } else {
            settleAnchor = (fingerprint, time)
        }

        let settled = time - (settleAnchor?.since ?? time) >= c.settleSeconds
        let overdue = time - (pendingSince ?? time) >= c.maxPendingSeconds
        let paced = lastCandidateAt.map { time - $0 >= c.minCandidateInterval } ?? true
        guard paced, settled || overdue else { return .pending }

        reference = fingerprint
        lastCandidateAt = time
        settleAnchor = nil
        pendingSince = nil
        return .candidate
    }
}
