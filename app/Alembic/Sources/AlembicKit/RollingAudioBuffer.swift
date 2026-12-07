import Foundation

/// The most recent `capacitySeconds` of one source's mono audio, indexed by
/// session time, so a finalized segment's `start...end` can be cut back out.
///
/// In memory only: a fixed-size ring, never written anywhere. Chunks are
/// expected to be contiguous (as `ContiguousAudioTimeline` delivers them); a
/// chunk that does not continue the previous one, or that changes the sample
/// rate, restarts the buffer at that chunk. Pure and Foundation-only.
public struct RollingAudioBuffer: Sendable {
    public let capacitySeconds: Double
    /// Sample rate of the retained audio (0 until the first chunk).
    public private(set) var sampleRate: Double = 0

    private var ring: [Float] = []
    /// Session time of absolute sample 0 (the first sample since the last restart).
    private var origin: Double = 0
    /// Samples appended since the last restart.
    private var written = 0

    public init(capacitySeconds: Double = 120) {
        self.capacitySeconds = capacitySeconds
    }

    public mutating func append(_ samples: [Float], sampleRate rate: Double, startTime: Double) {
        guard rate > 0, !samples.isEmpty else { return }
        let expected = origin + Double(written) / rate
        if rate != sampleRate || ring.isEmpty || abs(startTime - expected) > 0.5 / rate + 1e-6 {
            sampleRate = rate
            ring = [Float](repeating: 0, count: max(1, Int((capacitySeconds * rate).rounded())))
            origin = startTime
            written = 0
        }
        for sample in samples {
            ring[written % ring.count] = sample
            written += 1
        }
    }

    /// The samples covering session time `start..<end`, or `nil` when any of
    /// that window has been evicted or has not arrived yet. An `end` up to
    /// 50 ms past the newest sample is clamped to it (recognizer rounding).
    public func samples(from start: Double, to end: Double) -> [Float]? {
        guard sampleRate > 0, end > start else { return nil }
        let a = Int(((start - origin) * sampleRate).rounded())
        var b = Int(((end - origin) * sampleRate).rounded())
        if b > written, b - written <= Int(0.05 * sampleRate) { b = written }
        guard a >= 0, a >= written - ring.count, b <= written, b > a else { return nil }
        return (a..<b).map { ring[$0 % ring.count] }
    }
}
