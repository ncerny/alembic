import Foundation

/// A settled capture with its OCR words and title, ready for de-duplication.
public struct SlideCandidate: Sendable, Equatable {
    public let words: Set<String>
    public let title: String?
    public let fingerprint: SlideFingerprint

    public init(words: Set<String>, title: String?, fingerprint: SlideFingerprint) {
        self.words = words
        self.title = title
        self.fingerprint = fingerprint
    }
}

/// Decides whether a candidate is a new slide, a repeat, a fuller build of the
/// last slide, blank, or over the cap. `n` is the 1-based index of a kept slide.
public struct SlideDeduper: Sendable {
    public enum Decision: Sendable, Equatable {
        case kept(Int)
        case same(Int)
        case build(Int)
        case blank
        case notKeptCap
    }

    /// De-duplication thresholds.
    public struct Configuration: Sendable, Equatable {
        /// Both slides need this many words for the text comparison.
        public var minWordsForText: Int
        /// Word-set Jaccard similarity at or above this is the same slide.
        public var sameJaccard: Double
        /// Low-text slides are the same when at most this fraction of blocks changed.
        public var sameMaxChangedBlockFraction: Double
        /// A build keeps at least this fraction of the last slide's words.
        public var buildMinRetainedFraction: Double
        /// At most this many slides are kept per session.
        public var maxKept: Int
        public var fingerprint: SlideFingerprint.Configuration

        public init(
            minWordsForText: Int = 8,
            sameJaccard: Double = 0.7,
            sameMaxChangedBlockFraction: Double = 0.1,
            buildMinRetainedFraction: Double = 0.9,
            maxKept: Int = 60,
            fingerprint: SlideFingerprint.Configuration = .default
        ) {
            self.minWordsForText = minWordsForText
            self.sameJaccard = sameJaccard
            self.sameMaxChangedBlockFraction = sameMaxChangedBlockFraction
            self.buildMinRetainedFraction = buildMinRetainedFraction
            self.maxKept = maxKept
            self.fingerprint = fingerprint
        }

        public static let `default` = Configuration()
    }

    public let configuration: Configuration
    private var kept: [SlideCandidate] = []

    public init(configuration: Configuration = .default) {
        self.configuration = configuration
    }

    /// Classifies `candidate` and records it when it is kept or a build.
    public mutating func decide(_ candidate: SlideCandidate) -> Decision {
        let decision = classify(candidate)
        commit(decision, candidate)
        return decision
    }

    /// Returns what `decide` would, without recording anything. A repeat of an
    /// earlier kept slide wins over a build of the last one.
    public func classify(_ candidate: SlideCandidate) -> Decision {
        let c = configuration
        if candidate.fingerprint.isBlank(configuration: c.fingerprint) { return .blank }

        if let last = kept.last {
            for index in kept.indices.dropLast().reversed() where isSame(kept[index], candidate) {
                return .same(index + 1)
            }
            if isBuild(of: last, candidate) { return .build(kept.count) }
            if isSame(last, candidate) { return .same(kept.count) }
        }

        guard kept.count < c.maxKept else { return .notKeptCap }
        return .kept(kept.count + 1)
    }

    /// Records `candidate` for a `.kept` or `.build` decision from `classify`;
    /// other decisions, and ones that no longer fit the kept slides, change nothing.
    public mutating func commit(_ decision: Decision, _ candidate: SlideCandidate) {
        switch decision {
        case .kept(let n) where n == kept.count + 1:
            kept.append(candidate)
        case .build(let n) where kept.indices.contains(n - 1):
            kept[n - 1] = SlideCandidate(words: candidate.words, title: kept[n - 1].title, fingerprint: candidate.fingerprint)
        default:
            break
        }
    }

    private func isBuild(of last: SlideCandidate, _ candidate: SlideCandidate) -> Bool {
        guard !last.words.isEmpty, let title = last.title, title == candidate.title,
              candidate.words.count > last.words.count else { return false }
        let retained = Double(last.words.intersection(candidate.words).count) / Double(last.words.count)
        return retained >= configuration.buildMinRetainedFraction
    }

    private func isSame(_ kept: SlideCandidate, _ candidate: SlideCandidate) -> Bool {
        let c = configuration
        if kept.words.count >= c.minWordsForText, candidate.words.count >= c.minWordsForText {
            let union = kept.words.union(candidate.words).count
            let jaccard = Double(kept.words.intersection(candidate.words).count) / Double(union)
            return jaccard >= c.sameJaccard
        }
        let comparison = SlideFingerprint.compare(kept.fingerprint, candidate.fingerprint, configuration: c.fingerprint)
        return Double(comparison.changedBlocks) <= c.sameMaxChangedBlockFraction * Double(SlideFingerprint.blockCount)
    }
}
