import Foundation

/// Groups per-segment speaker embeddings into speakers (pure, Foundation-only).
///
/// One embedding per finalized `them` segment. Two passes, as measured in the
/// diarization spike (`docs/3-speaker-attribution-v2/`):
///
/// - **Live** (`assign`): each new segment joins the nearest speaker when its
///   cosine similarity to that speaker's centroid is at least `threshold`,
///   otherwise it starts a new speaker. Provisional; may over-split.
/// - **Stop** (`finalLabels`): global agglomerative clustering (average linkage,
///   cosine similarity, merge while similarity ≥ `threshold`) over the segments
///   of `minimumSeedDuration` or longer. Then, smallest first, a speaker whose
///   segments of `minimumSeedDuration` or longer total less than
///   `max(minimumClusterSeconds, minimumClusterShare × all labelled speech)` is
///   removed, and each of its segments is reassigned on its own to the nearest
///   remaining speaker (the spike's fold; not a merge of the whole cluster
///   into one neighbour). Final speakers are numbered by first appearance in
///   session time.
///
/// Segments shorter than `minimumSeedDuration` never start a speaker and never
/// shape a centroid; they are assigned to the nearest speaker. When no segment
/// is long enough to seed a speaker, the stop pass treats the call as one
/// speaker, as the spike did.
public struct SpeakerClustering: Sendable {

    public struct Configuration: Sendable, Equatable {
        /// Cosine *similarity* (not distance) a segment needs to join a speaker
        /// live, and that two clusters need to merge at stop. Spike: 0.5.
        public var threshold: Float
        /// Segments shorter than this (seconds) are assigned only. Spike: 1.5 s.
        public var minimumSeedDuration: Double
        /// A final speaker with less than this share of all labelled speech is
        /// removed; its segments each go to the nearest remaining one. Spike: 3%.
        public var minimumClusterShare: Double
        /// Absolute floor for the fold rule (seconds). Spike: 4 s.
        public var minimumClusterSeconds: Double

        public init(
            threshold: Float = 0.5,
            minimumSeedDuration: Double = 1.5,
            minimumClusterShare: Double = 0.03,
            minimumClusterSeconds: Double = 4
        ) {
            self.threshold = threshold
            self.minimumSeedDuration = minimumSeedDuration
            self.minimumClusterShare = minimumClusterShare
            self.minimumClusterSeconds = minimumClusterSeconds
        }

        public static let `default` = Configuration()
    }

    /// A speaker index (0-based) and the segment's cosine similarity to it.
    public struct Label: Sendable, Equatable {
        public let speaker: Int
        public let similarity: Float
    }

    public let configuration: Configuration
    /// L2-normalized embedding, start and duration of every segment, in arrival order.
    private var embeddings: [[Float]] = []
    private var starts: [Double] = []
    private var durations: [Double] = []
    /// Live speakers: duration-weighted embedding sums.
    private var liveSums: [[Float]] = []

    public init(configuration: Configuration = .default) {
        self.configuration = configuration
    }

    /// Number of segments recorded (in arrival order; indexes `finalLabels()`).
    public var segmentCount: Int { embeddings.count }

    /// Records a segment and returns its live label, or `nil` when the
    /// embedding is unusable (empty, zero, or a dimension mismatch; the segment
    /// is then not recorded) or when the segment is too short to start the
    /// first speaker (recorded; it can still be labelled at stop).
    public mutating func assign(embedding raw: [Float], start: Double, duration: Double) -> Label? {
        guard let e = Self.normalized(raw), embeddings.first.map({ $0.count == e.count }) ?? true else { return nil }
        embeddings.append(e)
        starts.append(start)
        durations.append(duration)
        let isSeed = duration >= configuration.minimumSeedDuration

        let best = liveSums.indices
            .map { (index: $0, similarity: Self.dot(e, Self.normalized(liveSums[$0]) ?? [])) }
            .max { $0.similarity < $1.similarity }
        if let best, best.similarity >= configuration.threshold || !isSeed {
            if isSeed { Self.accumulate(&liveSums[best.index], e, weight: duration) }
            return Label(speaker: best.index, similarity: best.similarity)
        }
        guard isSeed else { return nil }
        liveSums.append(e.map { $0 * Float(duration) })
        return Label(speaker: liveSums.count - 1, similarity: 1)
    }

    /// Stop-time labels for every recorded segment, in arrival order. Speakers
    /// are numbered 0, 1, … by their earliest segment start. When no segment
    /// is long enough to seed a speaker, every segment is speaker 0 with
    /// similarity `threshold` (there is no seeded centroid to measure against;
    /// the bar a segment needs to join a speaker stands in for it).
    public func finalLabels() -> [Label?] {
        let c = configuration
        let seeds = embeddings.indices.filter { durations[$0] >= c.minimumSeedDuration }
        guard !seeds.isEmpty else { return embeddings.map { _ in Label(speaker: 0, similarity: c.threshold) } }

        // Average-linkage AHC over seed segments (Lance–Williams update).
        let n = seeds.count
        var sim = [[Float]](repeating: [Float](repeating: 0, count: n), count: n)
        for a in 0..<n { for b in (a + 1)..<n { let v = Self.dot(embeddings[seeds[a]], embeddings[seeds[b]]); sim[a][b] = v; sim[b][a] = v } }
        var alive = [Bool](repeating: true, count: n)
        var size = [Int](repeating: 1, count: n)
        var members: [[Int]] = (0..<n).map { [seeds[$0]] }
        while true {
            var best: Float = -.infinity, bi = -1, bj = -1
            for i in 0..<n where alive[i] {
                for j in (i + 1)..<n where alive[j] && sim[i][j] > best { best = sim[i][j]; bi = i; bj = j }
            }
            guard bi >= 0, best >= c.threshold else { break }
            for k in 0..<n where alive[k] && k != bi && k != bj {
                let v = (sim[bi][k] * Float(size[bi]) + sim[bj][k] * Float(size[bj])) / Float(size[bi] + size[bj])
                sim[bi][k] = v; sim[k][bi] = v
            }
            size[bi] += size[bj]
            alive[bj] = false
            members[bi] += members[bj]
        }
        var clusters = (0..<n).filter { alive[$0] }.map { members[$0] }

        // Remove clusters below the minimum share of labelled speech, smallest
        // first; their segments are reassigned one by one below.
        let totalSpeech = durations.reduce(0, +)
        let minimum = max(c.minimumClusterSeconds, c.minimumClusterShare * totalSpeech)
        while clusters.count > 1 {
            let totals = clusters.map { $0.reduce(0) { $0 + durations[$1] } }
            guard let smallest = totals.indices.min(by: { totals[$0] < totals[$1] }), totals[smallest] < minimum else { break }
            clusters.remove(at: smallest)
        }

        // Number by first appearance in time; assign every segment to its nearest centroid.
        clusters.sort { $0.map { starts[$0] }.min()! < $1.map { starts[$0] }.min()! }
        let centroids = clusters.map { cluster -> [Float] in
            var sum = [Float](repeating: 0, count: embeddings[cluster[0]].count)
            for i in cluster { Self.accumulate(&sum, embeddings[i], weight: durations[i]) }
            return Self.normalized(sum) ?? sum
        }
        var owner = [Int?](repeating: nil, count: embeddings.count)
        for (k, cluster) in clusters.enumerated() { for i in cluster { owner[i] = k } }
        return embeddings.indices.map { i in
            let k = owner[i] ?? centroids.indices.max { Self.dot(embeddings[i], centroids[$0]) < Self.dot(embeddings[i], centroids[$1]) }!
            return Label(speaker: k, similarity: Self.dot(embeddings[i], centroids[k]))
        }
    }

    // MARK: - Vector helpers

    private static func dot(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return -1 }
        var r: Float = 0
        for i in a.indices { r += a[i] * b[i] }
        return r
    }

    private static func normalized(_ v: [Float]) -> [Float]? {
        let norm = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard norm > 0, norm.isFinite else { return nil }
        return v.map { $0 / norm }
    }

    private static func accumulate(_ sum: inout [Float], _ v: [Float], weight: Double) {
        for i in sum.indices { sum[i] += v[i] * Float(weight) }
    }
}
