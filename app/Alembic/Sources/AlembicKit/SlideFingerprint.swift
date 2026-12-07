import Foundation

/// A 320x176 row-major grayscale thumbnail of one capture, plus the source
/// image size, used to detect slide changes by comparing 8x8-pixel blocks.
public struct SlideFingerprint: Sendable, Equatable {
    public static let width = 320
    public static let height = 176
    public static let blockSize = 8
    public static let blocksAcross = width / blockSize
    public static let blocksDown = height / blockSize
    public static let blockCount = blocksAcross * blocksDown

    /// Thresholds for block comparison and blank detection.
    public struct Configuration: Sendable, Equatable {
        /// A block changed when its mean absolute difference is above this.
        public var changeThreshold: Double
        /// A block is moving when its difference from the motion sample is above this.
        public var motionThreshold: Double
        /// Motion covering this fraction of blocks or more is not masked.
        public var maxMaskedMotionFraction: Double
        /// Blocks within this many blocks of a moving block are also masked.
        public var motionMarginBlocks: Int
        /// A relative source width or height change above this counts as a full change.
        public var sizeTolerance: Double
        /// A fingerprint is blank when max minus min sample is at most this.
        public var blankTolerance: Int

        public init(
            changeThreshold: Double = 16,
            motionThreshold: Double = 8,
            maxMaskedMotionFraction: Double = 0.25,
            motionMarginBlocks: Int = 2,
            sizeTolerance: Double = 0.05,
            blankTolerance: Int = 6
        ) {
            self.changeThreshold = changeThreshold
            self.motionThreshold = motionThreshold
            self.maxMaskedMotionFraction = maxMaskedMotionFraction
            self.motionMarginBlocks = motionMarginBlocks
            self.sizeTolerance = sizeTolerance
            self.blankTolerance = blankTolerance
        }

        public static let `default` = Configuration()
    }

    public let sourceWidth: Int
    public let sourceHeight: Int
    /// `width * height` grayscale samples, row-major.
    public let samples: [UInt8]

    public init(sourceWidth: Int, sourceHeight: Int, samples: [UInt8]) {
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.samples = samples
    }

    /// True when the samples are nearly one flat value (e.g. protected content).
    public func isBlank(configuration: Configuration = .default) -> Bool {
        guard let lo = samples.min(), let hi = samples.max() else { return true }
        return Int(hi) - Int(lo) <= configuration.blankTolerance
    }

    private var hasValidSamples: Bool {
        samples.count == Self.width * Self.height
    }

    /// Compares `current` with `reference`, ignoring blocks that move between
    /// `motionSample` and `current` (plus a margin) when motion is small.
    public static func compare(
        _ reference: SlideFingerprint,
        _ current: SlideFingerprint,
        motionSample: SlideFingerprint? = nil,
        configuration c: Configuration = .default
    ) -> SlideComparison {
        guard reference.hasValidSamples, current.hasValidSamples else {
            return SlideComparison(changed: true, changedBlocks: blockCount, movingBlocks: 0)
        }

        var masked = [Bool](repeating: false, count: blockCount)
        var movingBlocks = 0
        if let motionSample, motionSample.hasValidSamples {
            let motion = blockDifferences(current.samples, motionSample.samples)
            let moving = motion.indices.filter { motion[$0] > c.motionThreshold }
            movingBlocks = moving.count
            if Double(movingBlocks) < c.maxMaskedMotionFraction * Double(blockCount) {
                let m = c.motionMarginBlocks
                for index in moving {
                    let bx = index % blocksAcross, by = index / blocksAcross
                    for y in max(0, by - m)...min(blocksDown - 1, by + m) {
                        for x in max(0, bx - m)...min(blocksAcross - 1, bx + m) {
                            masked[y * blocksAcross + x] = true
                        }
                    }
                }
            }
        }

        if sizeDiffers(reference.sourceWidth, current.sourceWidth, c.sizeTolerance)
            || sizeDiffers(reference.sourceHeight, current.sourceHeight, c.sizeTolerance) {
            return SlideComparison(changed: true, changedBlocks: blockCount, movingBlocks: movingBlocks)
        }

        let diff = blockDifferences(reference.samples, current.samples)
        let changed = diff.indices.filter { !masked[$0] && diff[$0] > c.changeThreshold }.count
        return SlideComparison(changed: changed > 0, changedBlocks: changed, movingBlocks: movingBlocks)
    }

    private static func sizeDiffers(_ reference: Int, _ current: Int, _ tolerance: Double) -> Bool {
        Double(abs(current - reference)) > tolerance * Double(reference)
    }

    /// Mean absolute sample difference per 8x8 block.
    private static func blockDifferences(_ a: [UInt8], _ b: [UInt8]) -> [Double] {
        var sums = [Int](repeating: 0, count: blockCount)
        for y in 0..<height {
            let row = y * width
            let blockRow = (y / blockSize) * blocksAcross
            for x in 0..<width {
                sums[blockRow + x / blockSize] += abs(Int(a[row + x]) - Int(b[row + x]))
            }
        }
        let area = Double(blockSize * blockSize)
        return sums.map { Double($0) / area }
    }
}

/// The result of comparing two fingerprints.
public struct SlideComparison: Sendable, Equatable {
    public let changed: Bool
    public let changedBlocks: Int
    public let movingBlocks: Int

    public init(changed: Bool, changedBlocks: Int, movingBlocks: Int) {
        self.changed = changed
        self.changedBlocks = changedBlocks
        self.movingBlocks = movingBlocks
    }
}
