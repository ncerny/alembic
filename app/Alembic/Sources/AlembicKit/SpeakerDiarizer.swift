import Foundation

/// Turns a stretch of mono audio into a speaker embedding (e.g. 256 floats).
///
/// The production implementation (CoreML) lives under `Platform/macOS/`;
/// checks use fakes. Must return promptly: it runs inside the per-segment
/// attribution query, which `MeetingSession` bounds with a timeout.
public protocol SpeakerEmbedder: Sendable {
    /// `samples` are mono float PCM at `sampleRate` Hz (the capture rate; the
    /// implementation resamples as its model needs). `nil` when no usable
    /// embedding can be made.
    func embedding(for samples: [Float], sampleRate: Double) async -> [Float]?
}

/// On-device voice diarization for the far-end ("them") audio.
///
/// Keeps a rolling in-memory buffer of `them` audio, embeds each finalized
/// `them` segment's window, and labels it `Speaker N` live (an
/// `AttributionProvider` returning `source: "voice"`). At stop,
/// `finalAttributions()` re-clusters every embedding of the call and returns
/// the final label for each labelled window. Audio is never written anywhere
/// and is kept only for the buffer's window; embeddings are kept for the call.
public actor SpeakerDiarizer: AttributionProvider {
    private let embedder: any SpeakerEmbedder
    private var buffer: RollingAudioBuffer
    private var clustering: SpeakerClustering
    /// Window of each segment recorded in `clustering`, in the same order.
    private var windows: [ClosedRange<Double>] = []

    public init(
        embedder: any SpeakerEmbedder,
        configuration: SpeakerClustering.Configuration = .default,
        bufferSeconds: Double = 120
    ) {
        self.embedder = embedder
        self.buffer = RollingAudioBuffer(capacitySeconds: bufferSeconds)
        self.clustering = SpeakerClustering(configuration: configuration)
    }

    /// Adds captured audio to the rolling buffer. Only `them` chunks are kept.
    public func append(_ chunk: AudioChunk) {
        guard chunk.source == .them else { return }
        buffer.append(chunk.samples, sampleRate: chunk.sampleRate, startTime: chunk.startTime)
    }

    /// Provisional label for a finalized `them` segment, or `nil` when its
    /// audio is no longer (or not yet) buffered, the embedder fails, the query
    /// was cancelled (then the segment is not recorded), or the segment is too
    /// short to start the first speaker.
    public func attribution(forThemSegment window: ClosedRange<Double>) async -> SpeakerAttributionResult? {
        let rate = buffer.sampleRate
        guard let samples = buffer.samples(from: window.lowerBound, to: window.upperBound),
              let embedding = await embedder.embedding(for: samples, sampleRate: rate) else { return nil }
        // The session abandons (cancels) a query that outlives its timeout;
        // a late embedding must not give that segment a label at stop.
        guard !Task.isCancelled else { return nil }
        let count = clustering.segmentCount
        let label = clustering.assign(
            embedding: embedding, start: window.lowerBound, duration: window.upperBound - window.lowerBound)
        if clustering.segmentCount > count { windows.append(window) }
        return label.map(Self.result)
    }

    /// Final label for every window this diarizer recorded, after the global
    /// re-cluster. Empty when nothing could be labelled.
    public func finalAttributions() -> [ClosedRange<Double>: SpeakerAttributionResult] {
        var out: [ClosedRange<Double>: SpeakerAttributionResult] = [:]
        for (window, label) in zip(windows, clustering.finalLabels()) {
            if let label { out[window] = Self.result(label) }
        }
        return out
    }

    /// Confidence is the cosine similarity to the speaker's centroid mapped
    /// from [-1, 1] to [0, 1] and rounded to two places, with a floor of 0.01.
    /// A label the clustering assigned is always usable: the session drops a
    /// result whose confidence is not above 0, so without the floor a segment
    /// opposite its (final) speaker's centroid would keep its stale live label.
    private static func result(_ label: SpeakerClustering.Label) -> SpeakerAttributionResult {
        SpeakerAttributionResult(
            displayName: nil,
            speaker: "Speaker \(label.speaker + 1)",
            confidence: max(0.01, (Double((label.similarity + 1) / 2) * 100).rounded() / 100),
            source: "voice")
    }
}
