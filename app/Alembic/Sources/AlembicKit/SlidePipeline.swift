import Foundation

/// Reports a meeting app's current share state.
public protocol ShareReadingSource: Sendable {
    func read() async -> ShareReading
}

/// One screenshot of a share. OCR and JPEG encoding run only when asked.
public protocol SlideFrame: Sendable {
    var fingerprint: SlideFingerprint { get }
    var width: Int { get }
    var height: Int { get }
    func recognizeText() async -> [SlideTextLine]
    func jpegData() -> Data?
}

/// Takes one screenshot of a share target; nil on any failure.
public protocol SlideFrameSource: Sendable {
    func capture(_ target: ShareTarget) async -> (any SlideFrame)?
}

/// Polls the share state, screenshots another participant's share and writes
/// one JPEG per distinct slide plus the manifest into the session folder.
public actor SlidePipeline {
    public struct Configuration: Sendable, Equatable {
        /// Seconds between ticks in `run()`.
        public var pollInterval: Double
        public var gate: SlideChangeGate.Configuration
        public var deduper: SlideDeduper.Configuration

        public init(
            pollInterval: Double = 2,
            gate: SlideChangeGate.Configuration = .default,
            deduper: SlideDeduper.Configuration = .default
        ) {
            self.pollInterval = pollInterval
            self.gate = gate
            self.deduper = deduper
        }

        public static let `default` = Configuration()
    }

    /// What one tick did.
    public enum TickOutcome: Sendable, Equatable {
        /// No active share, or this tick's reading was not another participant's share.
        case idle
        case captureFailed
        /// The capture was not a candidate (`.noMaterialChange` or `.pending`).
        case gate(SlideChangeGate.Decision)
        /// The share changed during capture; the candidate was discarded.
        case dropped
        /// A kept or build slide could not be saved; it is retried once it settles again.
        case saveFailed
        case decided(SlideDeduper.Decision)
    }

    public let folder: URL
    private let shares: any ShareReadingSource
    private let frames: any SlideFrameSource
    private let sessionTime: @Sendable () -> Double
    private let configuration: Configuration
    private let onDiagnostic: @Sendable (String) -> Void
    private var stateMachine = ShareStateMachine()
    private var gate: SlideChangeGate
    private var deduper: SlideDeduper
    private var manifest: ScreenshotManifest

    /// `sessionTime` returns session-relative seconds; `onDiagnostic` receives non-fatal errors.
    public init(
        shares: any ShareReadingSource,
        frames: any SlideFrameSource,
        folder: URL,
        sessionTime: @escaping @Sendable () -> Double,
        configuration: Configuration = .default,
        onDiagnostic: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.shares = shares
        self.frames = frames
        self.folder = folder
        self.sessionTime = sessionTime
        self.configuration = configuration
        self.onDiagnostic = onDiagnostic
        self.gate = SlideChangeGate(configuration: configuration.gate)
        self.deduper = SlideDeduper(configuration: configuration.deduper)
        self.manifest = ScreenshotManifest(folder: folder)
    }

    /// Runs one read, capture and decide cycle.
    @discardableResult
    public func tick() async -> TickOutcome {
        let reading = await shares.read()
        guard stateMachine.ingest(reading) != nil else {
            gate = SlideChangeGate(configuration: configuration.gate)
            return .idle
        }
        // Hysteresis can keep a share active through missed readings; never capture then.
        guard case .other(let target) = reading else { return .idle }
        // Stopping cancels the polling task; start no capture after that.
        guard !Task.isCancelled else { return .idle }

        guard let frame = await frames.capture(target) else { return .captureFailed }
        let at = sessionTime()
        let gateDecision = gate.observe(frame.fingerprint, at: at)
        guard gateDecision == .candidate else { return .gate(gateDecision) }

        guard case .other(let after) = await shares.read(),
              after == target else {
            gate = SlideChangeGate(configuration: configuration.gate)
            return .dropped
        }

        let text = SlideText(lines: await frame.recognizeText())
        let candidate = SlideCandidate(words: text.words, title: text.title, fingerprint: frame.fingerprint)
        let decision = deduper.classify(candidate)
        var jpeg: Data?
        switch decision {
        case .kept, .build:
            jpeg = frame.jpegData()
            if jpeg == nil {
                onDiagnostic("slides: JPEG encoding failed for \(decision)")
                return saveFailed()
            }
        case .same, .blank, .notKeptCap:
            break
        }
        do {
            try manifest.record(decision, at: at, title: text.title, summary: text.summary,
                                jpeg: jpeg, width: frame.width, height: frame.height)
        } catch {
            onDiagnostic("slides: manifest write failed: \(error)")
            if jpeg != nil { return saveFailed() }
        }
        // Remember a kept or build slide only once it is saved.
        deduper.commit(decision, candidate)
        return .decided(decision)
    }

    /// Forgets the unsaved slide's settling so it is a candidate again once it settles.
    private func saveFailed() -> TickOutcome {
        gate = SlideChangeGate(configuration: configuration.gate)
        return .saveFailed
    }

    /// Ticks every `pollInterval` seconds until the task is cancelled.
    public func run() async {
        while !Task.isCancelled {
            await tick()
            try? await Task.sleep(for: .seconds(configuration.pollInterval))
        }
    }

    /// Deletes the session folder, if it exists.
    public func discard() {
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        do {
            try FileManager.default.removeItem(at: folder)
        } catch {
            onDiagnostic("slides: could not delete \(folder.lastPathComponent): \(error)")
        }
    }
}
