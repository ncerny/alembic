import Foundation

/// Saves another participant's shared slides for one recording session.
/// The one slide object the app holds.
public actor SlideRecorder {
    private let pipeline: SlidePipeline
    private var task: Task<Void, Never>?

    /// Nil when the meeting app has no confirmed share markers (`ShareMarkerCatalog`).
    public init?(
        bundleID: String,
        folder: URL,
        sessionTime: @escaping @Sendable () -> Double,
        onDiagnostic: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        guard let entry = ShareMarkerCatalog.entry(forBundleID: bundleID) else { return nil }
        pipeline = SlidePipeline(
            shares: ShareAccessibilityReader(bundleID: bundleID, entry: entry),
            frames: SlideWindowScreenshotter(),
            folder: folder,
            sessionTime: sessionTime,
            onDiagnostic: onDiagnostic)
    }

    /// Starts polling at utility priority; no-op when already started.
    public func start() {
        guard task == nil else { return }
        let pipeline = pipeline
        task = Task(priority: .utility) { await pipeline.run() }
    }

    /// Stops polling and waits for the current tick to finish. Concurrent
    /// callers all wait for the same task.
    public func stop() async {
        guard let task else { return }
        task.cancel()
        await task.value
        if self.task == task { self.task = nil }
    }

    /// Stops polling and deletes the session's slide folder.
    public func discard() async {
        await stop()
        await pipeline.discard()
    }
}
