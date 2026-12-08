import Foundation
// `@preconcurrency`: AVFoundation and CoreML predate `Sendable`. Their objects
// (models, buffers, converters) are created and used only inside this actor or
// inside one synchronous call; none escapes.
@preconcurrency import AVFoundation
@preconcurrency import CoreML

/// The production `SpeakerEmbedder`: pyannote Community-1 FBank + WeSpeaker
/// ResNet34 embedding (Core ML conversions by Fluid Inference, CC-BY-4.0),
/// run on device. Same procedure as the diarization spike's prototype:
///
/// 1. resample the span to 16 kHz mono;
/// 2. cut it into equal pieces of at most one 10 s model window, and tile
///    (repeat) each piece until it fills the window;
/// 3. per window: `FBank` → `fbank_features`, then `Embedding` with an
///    all-ones `weights` mask → 256 floats;
/// 4. sum the windows' embeddings and L2-normalize.
///
/// The models are read from a directory holding `FBank.mlmodelc` and
/// `Embedding.mlmodelc` (in the app: `Contents/Resources`, see
/// `bundledModelDirectory()`). Loading never downloads anything.
public actor CoreMLSpeakerEmbedder: SpeakerEmbedder {

    /// Compiled model folders that must be present in the model directory.
    public static let modelNames = ["FBank.mlmodelc", "Embedding.mlmodelc"]
    /// Sample rate the models expect.
    public static let modelSampleRate: Double = 16_000
    /// Samples in one model window (10 s at 16 kHz).
    public static let windowLength = 160_000
    /// Frames of the embedding model's `weights` mask per window.
    static let maskFrames = 589

    public enum LoadError: Error, CustomStringConvertible {
        case missingModel(URL)
        /// The models loaded but the warm-up prediction produced no embedding.
        case noEmbedding
        public var description: String {
            switch self {
            case .missingModel(let url): return "Speaker model not found: \(url.path)"
            case .noEmbedding: return "Speaker models loaded but produced no embedding"
            }
        }
    }

    private let fbank: MLModel
    private let embedder: MLModel
    private let weights: MLMultiArray

    /// Loads both models from `modelDirectory`. Synchronous and slow on a cold
    /// cache (about 1 s measured): call it off the main actor, or use
    /// `load(from:)`. Throws `LoadError.missingModel` when a model folder is
    /// absent, or Core ML's error when a model cannot be loaded.
    public init(modelDirectory: URL) throws {
        for name in Self.modelNames {
            let url = modelDirectory.appendingPathComponent(name, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw LoadError.missingModel(url)
            }
        }
        // As in the spike (and FluidAudio): FBank on the CPU, the embedding
        // network on any unit Core ML picks.
        let cpu = MLModelConfiguration()
        cpu.computeUnits = .cpuOnly
        let any = MLModelConfiguration()
        any.computeUnits = .all
        fbank = try MLModel(contentsOf: modelDirectory.appendingPathComponent("FBank.mlmodelc"), configuration: cpu)
        embedder = try MLModel(contentsOf: modelDirectory.appendingPathComponent("Embedding.mlmodelc"), configuration: any)
        weights = try Self.multiArray([Float](repeating: 1, count: Self.maskFrames), shape: [1, Self.maskFrames])
    }

    /// Loads the models off the caller's actor and runs one warm-up window, so
    /// the first real segment does not pay the load or first-prediction cost.
    /// Call before a session starts. Throws, like a missing model, when the
    /// warm-up prediction fails or yields no embedding.
    public static func load(from modelDirectory: URL) async throws -> CoreMLSpeakerEmbedder {
        let embedder = try await Task.detached(priority: .userInitiated) {
            try CoreMLSpeakerEmbedder(modelDirectory: modelDirectory)
        }.value
        try await embedder.warmUp()
        return embedder
    }

    /// Runs one prediction on a quiet window and discards the result. Throws
    /// Core ML's error, or `LoadError.noEmbedding` when there is no result.
    public func warmUp() throws {
        let noise = (0..<Self.windowLength).map { Float(($0 * 7919) % 200 - 100) * 1e-5 }
        guard try embed(windows: [noise]) != nil else { throw LoadError.noEmbedding }
    }

    /// The app bundle's `Resources` folder when it holds every model, else `nil`
    /// (e.g. under `swift run`, or a build made without the models).
    public static func bundledModelDirectory(in bundle: Bundle = .main) -> URL? {
        guard let resources = bundle.resourceURL else { return nil }
        let complete = modelNames.allSatisfy {
            FileManager.default.fileExists(atPath: resources.appendingPathComponent($0).path)
        }
        return complete ? resources : nil
    }

    // MARK: - SpeakerEmbedder

    public func embedding(for samples: [Float], sampleRate: Double) async -> [Float]? {
        guard let audio = Self.resampled(samples, from: sampleRate), !audio.isEmpty else { return nil }
        return try? embed(windows: Self.modelWindows(for: audio))
    }

    // MARK: - Pure steps (public for AlembicCheck)

    /// `samples` (mono, `rate` Hz) converted to `targetRate`, with the
    /// converter's latency compensated so the output has `count × target / rate`
    /// samples aligned with the input. `nil` for empty input or a bad rate.
    public static func resampled(_ samples: [Float], from rate: Double, to targetRate: Double = modelSampleRate) -> [Float]? {
        guard !samples.isEmpty, rate > 0, rate.isFinite, targetRate > 0 else { return nil }
        if rate == targetRate { return samples }
        guard let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: outFormat),
              let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let output = AVAudioPCMBuffer(
                  pcmFormat: outFormat,
                  frameCapacity: AVAudioFrameCount((Double(samples.count) * targetRate / rate).rounded(.up)) + 64),
              let source = input.floatChannelData?[0] else { return nil }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source.update(from: $0.baseAddress!, count: samples.count) }
        let feed = SingleBuffer(input)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if let buffer = feed.take() {
                state.pointee = .haveData
                return buffer
            }
            state.pointee = .endOfStream
            return nil
        }
        guard error == nil, status != .error, let out = output.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: out, count: Int(output.frameLength)))
    }

    /// The model windows for one span: equal pieces of at most `windowLength`
    /// samples, each repeated until it is exactly `windowLength` long.
    public static func modelWindows(for samples: [Float], windowLength: Int = windowLength) -> [[Float]] {
        guard !samples.isEmpty, windowLength > 0 else { return [] }
        let count = (samples.count + windowLength - 1) / windowLength
        return (0..<count).map { i in
            let piece = samples[(samples.count * i / count)..<(samples.count * (i + 1) / count)]
            var window: [Float] = []
            window.reserveCapacity(windowLength)
            while window.count < windowLength { window.append(contentsOf: piece.prefix(windowLength - window.count)) }
            return window
        }
    }

    // MARK: - Model

    /// Sum of the windows' embeddings, L2-normalized.
    private func embed(windows: [[Float]]) throws -> [Float]? {
        var sum: [Float] = []
        for window in windows {
            let audio = try Self.multiArray(window, shape: [1, 1, Self.windowLength])
            let features = try fbank.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": audio]))
            guard let fbankFeatures = features.featureValue(for: "fbank_features")?.multiArrayValue else { return nil }
            let output = try embedder.prediction(from: MLDictionaryFeatureProvider(
                dictionary: ["fbank_features": fbankFeatures, "weights": weights]))
            guard let embedding = output.featureValue(for: "embedding")?.multiArrayValue else { return nil }
            let vector = MLShapedArray<Float>(converting: embedding).scalars
            guard !vector.isEmpty, sum.isEmpty || sum.count == vector.count else { return nil }
            sum = sum.isEmpty ? vector : zip(sum, vector).map(+)
        }
        let norm = sum.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard norm > 0, norm.isFinite else { return nil }
        return sum.map { $0 / norm }
    }

    private static func multiArray(_ values: [Float], shape: [Int]) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: .float32)
        array.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
            values.withUnsafeBufferPointer { buffer.baseAddress!.update(from: $0.baseAddress!, count: values.count) }
        }
        return array
    }
}

/// Hands `AVAudioConverter`'s pull block one buffer, then nothing. A reference
/// type so the synchronously invoked, `@Sendable`-typed block can consume it.
private final class SingleBuffer: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?
    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    func take() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
    }
}
