import Foundation
@preconcurrency import AVFoundation
import AlembicKit

/// Offline diarization run:
/// `swift run AlembicCheck diarize <audio-file>... [--segment-seconds <n>]
///  [--expect-speakers <n>] [--models <dir>]`
///
/// Feeds the file(s) as `them` audio, one after another on one session
/// timeline, through the real `SpeakerDiarizer` + `CoreMLSpeakerEmbedder`, and
/// prints speakers, speech per speaker, segments, label switches, timing, and
/// how many live labels changed at stop. Segments come from the on-device
/// recognizer (`SpeechAnalyzerEngine`, as in the app) unless
/// `--segment-seconds n` asks for fixed windows of at most n seconds (no
/// speech models needed; used in CI). A segment never spans two files. The
/// labelled transcript (`.jsonl`/`.md`, live labels rewritten with the final
/// ones as at stop in the app) goes to a temp directory that is printed.
///
/// Differences from the app: the whole input stays in the diarizer's buffer
/// (offline, the recognizer can fall far behind the feed), and the per-segment
/// query has no timeout (the app uses 5 s); the slowest query is reported
/// instead.
enum DiarizeProbe {

    struct Options: Equatable {
        var files: [String] = []
        var segmentSeconds: Double?
        var expectSpeakers: Int?
        var models: String?
    }

    static let usage = "usage: AlembicCheck diarize <audio-file>... [--segment-seconds <n>] [--expect-speakers <n>] [--models <dir>]"

    /// Pure argument parsing; `nil` plus a message on bad usage.
    static func parse(_ arguments: [String]) -> (options: Options?, error: String?) {
        var options = Options()
        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            guard arg.hasPrefix("--") else { options.files.append(arg); i += 1; continue }
            guard i + 1 < arguments.count else { return (nil, "\(arg) needs a value") }
            let value = arguments[i + 1]
            switch arg {
            case "--segment-seconds":
                guard let n = Double(value), n > 0, n.isFinite else { return (nil, "--segment-seconds must be a positive number") }
                options.segmentSeconds = n
            case "--expect-speakers":
                guard let n = Int(value), n > 0 else { return (nil, "--expect-speakers must be a positive integer") }
                options.expectSpeakers = n
            case "--models":
                options.models = value
            default:
                return (nil, "unknown option \(arg)")
            }
            i += 2
        }
        guard !options.files.isEmpty else { return (nil, "no audio file given") }
        return (options, nil)
    }

    /// `app/Alembic/Models`, found from this source file's location in the package.
    static var defaultModelsDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Models", isDirectory: true)
    }

    private struct Segment {
        let window: ClosedRange<Double>
        let text: String
        let live: SpeakerAttributionResult?
        let querySeconds: Double
    }

    static func run(arguments: [String]) async {
        let (parsed, error) = parse(arguments)
        guard let options = parsed else {
            print("AlembicCheck diarize: \(error ?? "bad arguments")\n\(usage)")
            exit(64)
        }
        let modelDirectory = options.models.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultModelsDirectory
        do {
            try await diarize(options, modelDirectory: modelDirectory)
        } catch CoreMLSpeakerEmbedder.LoadError.missingModel(let url) {
            print("error: diarization model missing: \(url.path)")
            print("       Run `bash fetch-models.sh` in app/Alembic (or pass --models <dir>).")
            exit(1)
        } catch {
            print("error: \(error)")
            exit(1)
        }
    }

    private static func diarize(_ options: Options, modelDirectory: URL) async throws {
        let loadStart = Date()
        let embedder = try await CoreMLSpeakerEmbedder.load(from: modelDirectory)
        let loadSeconds = Date().timeIntervalSince(loadStart)

        let files = try options.files.map { try readMono(URL(fileURLWithPath: $0)) }
        let audioSeconds = files.reduce(0) { $0 + Double($1.samples.count) / $1.rate }
        let diarizer = SpeakerDiarizer(embedder: embedder, bufferSeconds: audioSeconds + 10)
        let locale = options.segmentSeconds == nil ? try await SpeechAssetManager().preflight() : nil

        let runStart = Date()
        var segments: [Segment] = []
        var offset = 0.0
        for file in files {
            let duration = Double(file.samples.count) / file.rate
            if let locale {
                segments += try await recognizerSegments(file, offset: offset, locale: locale, diarizer: diarizer)
            } else {
                await feed(file, offset: offset, to: diarizer, engine: nil)
                for start in stride(from: 0.0, to: duration, by: options.segmentSeconds!) {
                    let window = (offset + start)...(offset + min(start + options.segmentSeconds!, duration))
                    segments.append(await query(diarizer, window: window, text: "(fixed window)"))
                }
            }
            offset += duration
        }
        let finals = await diarizer.finalAttributions()
        let runSeconds = Date().timeIntervalSince(runStart)

        // Transcript as the app leaves it: live labels written, then rewritten with the final ones.
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("alembic-diarize-\(UUID().uuidString)")
        let writer = try TranscriptWriter(meetingName: "diarize", directory: outDir, writeReadableRender: true)
        func event(_ s: Segment, _ speaker: String?, _ confidence: Double?) -> TranscriptEvent {
            TranscriptEvent(kind: .finalized, source: .them, start: s.window.lowerBound, end: s.window.upperBound, text: s.text,
                            attribution: speaker.map { TranscriptAttribution(source: "voice", confidence: confidence, speaker: $0) })
        }
        for s in segments { await writer.append(event(s, s.live?.speaker, s.live?.confidence)) }
        try await writer.rewrite(segments.map {
            FinalizedSegmentDTO(event: event($0, finals[$0.window]?.speaker, finals[$0.window]?.confidence))
        })

        // Report.
        let ordered = segments.sorted { $0.window.lowerBound < $1.window.lowerBound }
        let finalLabels = ordered.map { finals[$0.window]?.speaker }
        var perSpeaker: [String: Double] = [:]
        for (s, label) in zip(ordered, finalLabels) {
            perSpeaker[label ?? "(unlabelled)", default: 0] += s.window.upperBound - s.window.lowerBound
        }
        let labelled = finalLabels.compactMap { $0 }
        let switches = zip(labelled, labelled.dropFirst()).filter { $0 != $1 }.count
        let changed = zip(ordered, finalLabels).filter { $0.live?.speaker != $1 }.count
        let speakers = Set(labelled).count
        let slowest = segments.map(\.querySeconds).max() ?? 0
        print("diarize: \(options.files.count) file(s), \(String(format: "%.1f", audioSeconds)) s of audio, segments: "
              + (options.segmentSeconds.map { "fixed windows ≤ \($0) s" } ?? "on-device recognizer"))
        print("speakers found: \(speakers)")
        for (label, seconds) in perSpeaker.sorted(by: { $0.key.localizedStandardCompare($1.key) == .orderedAscending }) {
            print(String(format: "  %@: %.1f s", label, seconds))
        }
        print("segments: \(segments.count)")
        print("label switches: \(switches)")
        print(String(format: "processing: %.2f s for %.1f s of audio (%.3f s per audio-minute); model load + warm-up %.2f s; slowest segment query %.3f s",
                     runSeconds, audioSeconds, runSeconds / max(audioSeconds / 60, 1e-9), loadSeconds, slowest))
        print("live vs final labels: \(changed == 0 ? "same" : "differed") (\(changed) of \(segments.count) segments changed at stop)")
        print("transcript: \(outDir.path)")

        if let expected = options.expectSpeakers, expected != speakers {
            print("FAIL: expected \(expected) speakers, found \(speakers)")
            exit(1)
        }
    }

    // MARK: - Recognizer segments

    /// Runs one file through a fresh `them` recognizer (so no segment spans two
    /// files) and labels each finalized segment as it arrives, as the app does.
    private static func recognizerSegments(
        _ file: (samples: [Float], rate: Double), offset: Double, locale: Locale, diarizer: SpeakerDiarizer
    ) async throws -> [Segment] {
        let chunkCount = file.samples.count / max(1, Int(file.rate / 10)) + 2
        // Unbounded input queue: the file is fed faster than real time, and a dropped input is lost text.
        let engine = SpeechAnalyzerEngine(source: .them, locale: locale, clock: SessionClock(), inputBufferCapacity: chunkCount)
        try await engine.start()
        let consumer = Task {
            var out: [Segment] = []
            for await e in engine.results where e.kind == .finalized {
                out.append(await query(diarizer, window: (offset + e.start)...(offset + max(e.start, e.end)), text: e.text))
            }
            return out
        }
        await feed(file, offset: offset, to: diarizer, engine: engine)
        await engine.finish()
        let dropped = await engine.metrics().dropped
        if dropped > 0 { print("warning: the recognizer dropped \(dropped) audio input(s)") }
        return await consumer.value
    }

    // MARK: - Helpers

    /// Feeds `file` in 100 ms chunks: to the diarizer at session time, then to
    /// the recognizer (which keeps its own timeline from 0), like the app.
    private static func feed(_ file: (samples: [Float], rate: Double), offset: Double,
                             to diarizer: SpeakerDiarizer, engine: SpeechAnalyzerEngine?) async {
        let step = max(1, Int(file.rate / 10))
        for i in stride(from: 0, to: file.samples.count, by: step) {
            let samples = Array(file.samples[i..<min(i + step, file.samples.count)])
            let local = Double(i) / file.rate
            await diarizer.append(AudioChunk(samples: samples, sampleRate: file.rate, channelCount: 1, source: .them, startTime: offset + local))
            await engine?.append(AudioChunk(samples: samples, sampleRate: file.rate, channelCount: 1, source: .them, startTime: local))
        }
    }

    private static func query(_ diarizer: SpeakerDiarizer, window: ClosedRange<Double>, text: String) async -> Segment {
        let start = Date()
        let live = await diarizer.attribution(forThemSegment: window)
        return Segment(window: window, text: text, live: live, querySeconds: Date().timeIntervalSince(start))
    }

    /// Whole file as mono float samples at its own sample rate (channels averaged).
    private static func readMono(_ url: URL) throws -> (samples: [Float], rate: Double) {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
        }
        try file.read(into: buffer)
        let frames = Int(buffer.frameLength), channels = Int(format.channelCount)
        guard frames > 0, let data = buffer.floatChannelData else { return ([], format.sampleRate) }
        var mono = [Float](repeating: 0, count: frames)
        for c in 0..<channels {
            for f in 0..<frames { mono[f] += data[c][f] / Float(channels) }
        }
        return (mono, format.sampleRate)
    }
}
