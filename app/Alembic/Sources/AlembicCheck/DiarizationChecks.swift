import Foundation
import AlembicKit

// Checks for voice diarization: clustering, the rolling buffer, the
// stop-time rewrite, and the session end to end with a fake embedder.

/// Fake embedder: reads the angle (degrees) encoded in a constant-amplitude
/// stretch of audio as `amplitude = 0.1 + angle / 1000` and returns the unit
/// vector at that angle, so a test chooses each segment's "voice" by its audio.
private struct AngleEmbedder: SpeakerEmbedder {
    func embedding(for samples: [Float], sampleRate: Double) async -> [Float]? {
        guard !samples.isEmpty else { return nil }
        let mean = Double(samples.reduce(0, +)) / Double(samples.count)
        let radians = (mean - 0.1) * 1000 * .pi / 180
        return [Float(cos(radians)), Float(sin(radians))]
    }
}

/// Fake embedder whose first call outlasts any short query timeout and, like
/// a Core ML prediction, ignores cancellation: it returns a real vector after
/// its delay anyway. Later calls answer at once.
private final class FirstCallSlowEmbedder: SpeakerEmbedder, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var lateReturned = false

    /// `true` once the slow first call has returned its (too late) vector.
    var firstCallReturned: Bool { lock.withLock { lateReturned } }

    func embedding(for samples: [Float], sampleRate: Double) async -> [Float]? {
        let first: Bool = lock.withLock { calls += 1; return calls == 1 }
        if first {
            // An unstructured task does not inherit the caller's cancellation.
            await Task.detached { try? await Task.sleep(for: .milliseconds(300)) }.value
            lock.withLock { lateReturned = true }
        }
        return [1, 0]
    }
}

/// Emits each scripted finalized event once it has been fed audio through the
/// event's end, like a recognizer finalizing a phrase after hearing it, and
/// `atFinish` events only while it is being finished (during `stop()`).
private actor AudioDrivenEngine: TranscriptionEngine {
    nonisolated let results: AsyncStream<TranscriptEvent>
    private let continuation: AsyncStream<TranscriptEvent>.Continuation
    private var pending: [TranscriptEvent]
    private let atFinish: [TranscriptEvent]

    init(script: [TranscriptEvent], atFinish: [TranscriptEvent] = []) {
        pending = script
        self.atFinish = atFinish
        (results, continuation) = AsyncStream<TranscriptEvent>.makeStream(bufferingPolicy: .unbounded)
    }

    func start() async throws {}

    func append(_ chunk: AudioChunk) async {
        while let next = pending.first, next.end <= chunk.endTime + 1e-9 {
            continuation.yield(next)
            pending.removeFirst()
        }
    }

    func finish() async {
        for event in pending + atFinish { continuation.yield(event) }
        pending = []
        continuation.finish()
    }
}

extension AlembicCheck {
    static func checkDiarization(_ s: CheckSuite) async {
        func vec(_ degrees: Double) -> [Float] {
            let r = degrees * .pi / 180
            return [Float(cos(r)), Float(sin(r))]
        }
        func speakers(_ labels: [SpeakerClustering.Label?]) -> [Int?] { labels.map { $0?.speaker } }
        func makeTempDir() throws -> URL {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("alembic-diarization-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        @Sendable func decodeLines(_ url: URL) throws -> [FinalizedSegmentDTO] {
            try String(contentsOf: url, encoding: .utf8)
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map { try JSONDecoder().decode(FinalizedSegmentDTO.self, from: Data($0.utf8)) }
        }
        /// `.md` segment lines (everything after the frontmatter's closing `---`).
        func mdLines(_ url: URL) throws -> [String] {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            let close = lines.indices.filter { lines[$0] == "---" }.dropFirst().first ?? -1
            return lines[(close + 1)...].filter { !$0.isEmpty }
        }
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)

        // MARK: (a) clustering

        s.check("SpeakerClustering: two interleaved voices get two stable labels, numbered by first appearance in time") { s in
            var c = SpeakerClustering()
            // Arrival order puts B (t=2) before A (t=0), as a slow finalization could.
            let segments: [(deg: Double, start: Double)] = [(0, 2), (90, 0), (90, 4), (0, 6), (90, 8), (0, 10)]
            let live = segments.map { c.assign(embedding: vec($0.deg), start: $0.start, duration: 2)?.speaker }
            s.expectEqual(live, [0, 1, 1, 0, 1, 0], "live: one label per voice, numbered by arrival")
            s.expectEqual(speakers(c.finalLabels()), [1, 0, 0, 1, 0, 1], "final: same two groups, A (earliest at t=0) is speaker 0")
        }

        s.check("SpeakerClustering: a voice the live pass over-split is merged by the stop-time re-cluster") { s in
            var c = SpeakerClustering()
            // 0° and 62° are below the 0.5 similarity threshold (cos 62° ≈ 0.47),
            // but the same voice keeps landing between them. 10 s each, so the
            // split-off piece is too big for the small-cluster fold to hide.
            let live = [0.0, 62, 25, 30, 35].enumerated().map {
                c.assign(embedding: vec($0.element), start: Double($0.offset) * 10, duration: 10)?.speaker
            }
            s.expectEqual(live, [0, 1, 0, 0, 0], "live pass split the drifting voice into two speakers")
            s.expectEqual(speakers(c.finalLabels()), [0, 0, 0, 0, 0], "stop-time re-cluster merges it into one")
        }

        s.check("SpeakerClustering: a segment shorter than the seed minimum never creates a speaker") { s in
            var c = SpeakerClustering()
            s.expect(c.assign(embedding: vec(90), start: 0, duration: 1) == nil, "short first segment: no live label, no speaker")
            s.expectEqual(c.assign(embedding: vec(0), start: 1, duration: 5)?.speaker, 0, "long segment seeds speaker 0")
            // Four short turns of a different voice: 4.8 s together, enough to
            // survive the fold if short segments could form a cluster.
            let shorts = (0..<4).map { c.assign(embedding: vec(180), start: 6 + Double($0) * 1.5, duration: 1.2)?.speaker }
            s.expectEqual(shorts, [0, 0, 0, 0], "short, dissimilar segments join the nearest speaker live")
            _ = c.assign(embedding: vec(0), start: 12, duration: 5)
            s.expectEqual(speakers(c.finalLabels()), [0, 0, 0, 0, 0, 0, 0], "final: still one speaker; short segments are assigned to it")
        }

        s.check("SpeakerClustering: a recording of only short segments is labelled as one speaker at stop") { s in
            var c = SpeakerClustering()
            for (i, deg) in [0.0, 90, 180].enumerated() { _ = c.assign(embedding: vec(deg), start: Double(i) * 2, duration: 1) }
            let finals = c.finalLabels()
            s.expectEqual(speakers(finals), [0, 0, 0], "every segment is speaker 0")
            s.expect(finals.allSatisfy { ($0?.similarity ?? 0) > 0 }, "with a positive similarity (it becomes the confidence)")
        }

        s.check("SpeakerClustering: a cluster under 3% of the speech is removed and each of its segments goes to its own nearest speaker") { s in
            var c = SpeakerClustering()
            // Speakers at 0° and 130°, 100 s each.
            for i in 0..<10 { _ = c.assign(embedding: vec(0), start: Double(i) * 10, duration: 10) }
            for i in 0..<10 { _ = c.assign(embedding: vec(130), start: 100 + Double(i) * 10, duration: 10) }
            // A small cluster (55° and 75° merge: cos 20° ≈ 0.94; its average
            // similarity to either speaker, ≈ 0.42, is under the threshold):
            // 5 s in 205 s of speech, above the 4 s floor, below 3% (6.15 s).
            // 55° is nearest the 0° speaker, 75° nearest the 130° one.
            _ = c.assign(embedding: vec(55), start: 200, duration: 2.5)
            _ = c.assign(embedding: vec(75), start: 203, duration: 2.5)
            let finals = speakers(c.finalLabels())
            s.expectEqual(Set(finals.prefix(20)), [0, 1], "two speakers remain")
            s.expectEqual(Array(finals.suffix(2)), [0, 1], "each segment of the removed cluster goes to its own nearest speaker")
        }

        // MARK: (b) buffer

        s.check("RollingAudioBuffer: cuts exact samples across chunk boundaries; evicted or future windows are nil") { s in
            var b = RollingAudioBuffer(capacitySeconds: 2) // 20 samples at 10 Hz
            func ramp(_ from: Int, _ count: Int) -> [Float] { (from..<(from + count)).map(Float.init) }
            b.append(ramp(0, 7), sampleRate: 10, startTime: 0)
            b.append(ramp(7, 7), sampleRate: 10, startTime: 0.7)
            s.expectEqual(b.samples(from: 0.5, to: 1.0), ramp(5, 5), "window spanning two chunks")
            s.expect(b.samples(from: 1.0, to: 1.6) == nil, "window past the newest audio is nil")
            b.append(ramp(14, 14), sampleRate: 10, startTime: 1.4) // 28 samples: 0.0–0.8 s evicted
            s.expect(b.samples(from: 0.5, to: 1.0) == nil, "window reaching into evicted audio is nil")
            s.expectEqual(b.samples(from: 0.8, to: 2.8), ramp(8, 20), "the full retained window wraps the ring correctly")
        }

        // MARK: (e) atomic rewrite

        await s.checkAsync("TranscriptWriter.rewrite replaces both files completely, leaves no temp file, and a failed rewrite keeps the originals") { s in
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let writer = try TranscriptWriter(meetingName: "Rewrite", directory: dir, date: fixedDate, writeReadableRender: true)
            await writer.append(TranscriptEvent(kind: .finalized, source: .you, start: 0, end: 1, text: "hello"))
            await writer.append(TranscriptEvent(kind: .finalized, source: .them, start: 1, end: 2, text: "hi",
                                                attribution: TranscriptAttribution(source: "voice", confidence: 0.9, speaker: "Speaker 2")))
            await writer.append(TranscriptEvent(kind: .finalized, source: .them, start: 2, end: 3, text: "there"))
            let voice = { (speaker: String) in TranscriptAttribution(source: "voice", confidence: 0.8, speaker: speaker) }
            // A reader that opened the file before the rewrite (e.g. a sync tool) must
            // keep seeing the complete old file, never a truncated or half-new one.
            let liveBytes = try Data(contentsOf: writer.outputURL)
            let reader = try FileHandle(forReadingFrom: writer.outputURL)
            defer { try? reader.close() }
            try await writer.rewrite([
                FinalizedSegmentDTO(start: 0, end: 1, source: .you, text: "hello"),
                FinalizedSegmentDTO(start: 1, end: 2, source: .them, text: "hi", attribution: voice("Speaker 1")),
                FinalizedSegmentDTO(start: 2, end: 3, source: .them, text: "there",
                                    attribution: TranscriptAttribution(source: "ax+voice", confidence: 0.9, displayName: "Jane Doe", speaker: "Speaker 1")),
            ])
            s.expectEqual(try reader.readToEnd(), liveBytes, "an earlier reader still sees the complete old file (replaced, not overwritten)")
            let dtos = try decodeLines(writer.outputURL)
            s.expectEqual(dtos.map(\.attribution?.speaker), [nil, "Speaker 1", "Speaker 1"], "jsonl holds exactly the rewritten segments")
            s.expectEqual(try mdLines(writer.readableURL!), [
                "[00:00:00] you: hello",
                "[00:00:01] Speaker 1 (them): hi",
                "[00:00:02] Jane Doe (them): there",
            ], "md re-rendered: speaker label without a name, the name when there is one")
            let md = try String(contentsOf: writer.readableURL!, encoding: .utf8)
            s.expect(md.hasPrefix("---\n"), "md keeps its frontmatter")
            let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
            s.expectEqual(names, [writer.outputURL.lastPathComponent, writer.readableURL!.lastPathComponent].sorted(), "no temp file left behind")

            // Failure after the temp file is written: the jsonl is immutable, so the rename fails.
            let dir2 = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir2) }
            let writer2 = try TranscriptWriter(meetingName: "RewriteFail", directory: dir2, date: fixedDate, writeReadableRender: true)
            await writer2.append(TranscriptEvent(kind: .finalized, source: .them, start: 1, end: 2, text: "keep me"))
            let jsonlBefore = try Data(contentsOf: writer2.outputURL)
            let mdBefore = try Data(contentsOf: writer2.readableURL!)
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: writer2.outputURL.path)
            defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: writer2.outputURL.path) }
            var threw = false
            do { try await writer2.rewrite([FinalizedSegmentDTO(start: 1, end: 2, source: .them, text: "new")]) } catch { threw = true }
            s.expect(threw, "rewrite that cannot replace the jsonl throws")
            s.expectEqual(try Data(contentsOf: writer2.outputURL), jsonlBefore, "failed rewrite leaves the jsonl intact")
            s.expectEqual(try Data(contentsOf: writer2.readableURL!), mdBefore, "failed rewrite leaves the md intact")
            s.expectEqual(try FileManager.default.contentsOfDirectory(atPath: dir2.path).count, 2, "failed rewrite leaves no temp file")
        }

        await s.checkAsync("TranscriptWriter.rewrite: when the md cannot be replaced, the jsonl has the new content, the md the complete old, no temp file remains, and the error says so") { s in
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let writer = try TranscriptWriter(meetingName: "RewriteMdFail", directory: dir, date: fixedDate, writeReadableRender: true)
            await writer.append(TranscriptEvent(kind: .finalized, source: .them, start: 1, end: 2, text: "old"))
            let mdURL = writer.readableURL!
            let mdBefore = try Data(contentsOf: mdURL)
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: mdURL.path)
            defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: mdURL.path) }
            var thrown: Error?
            do { try await writer.rewrite([FinalizedSegmentDTO(start: 1, end: 2, source: .them, text: "new")]) } catch { thrown = error }
            s.expect(thrown.map { "\($0)".contains("readable transcript") } ?? false, "throws, saying the readable file was not updated (\(thrown.map { "\($0)" } ?? "no error"))")
            s.expectEqual(try decodeLines(writer.outputURL).map(\.text), ["new"], "the jsonl holds the new content")
            s.expectEqual(try Data(contentsOf: mdURL), mdBefore, "the md holds the complete old content")
            s.expectEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 2, "no temp file left behind")
        }

        // MARK: (c) session end to end

        await s.checkAsync("MeetingSession + SpeakerDiarizer: them lines get live Speaker N labels, and the files carry the final labels after stop, including a line finalized during stop") { s in
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            // 100 Hz "them" audio; each segment's amplitude encodes its voice angle.
            let plan: [(start: Double, end: Double, deg: Double)] = [
                (0, 2, 0), (2, 4, 62), (4, 6, 25), (6, 8, 30), (8, 10, 35), (10, 15, 180),
            ]
            var audio: [Float] = []
            for p in plan { audio += [Float](repeating: Float(0.1 + p.deg / 1000), count: Int((p.end - p.start) * 100)) }
            let chunks = stride(from: 0, to: audio.count, by: 70).map { i in
                AudioChunk(samples: Array(audio[i..<min(i + 70, audio.count)]), sampleRate: 100, channelCount: 1,
                           source: .them, startTime: Double(i) / 100)
            }
            let them = AudioDrivenEngine(script: plan.enumerated().map {
                TranscriptEvent(kind: .finalized, source: .them, start: $0.element.start, end: $0.element.end, text: "line \($0.offset)")
            }, atFinish: [
                // Finalized only while the engine shuts down, inside stop() and
                // before the rewrite; its audio (the 180° voice) is buffered.
                TranscriptEvent(kind: .finalized, source: .them, start: 11, end: 13, text: "late line"),
            ])
            let you = FakeTranscriptionEngine(script: [
                TranscriptEvent(kind: .finalized, source: .you, start: 0.5, end: 1.5, text: "mine"),
            ], emitOnStart: true)
            let source = FakeAudioSource(script: chunks, finishAfterScript: false)
            let session = await MainActor.run {
                MeetingSession(
                    audioSource: source,
                    engineFactory: { tag, _ in tag == .you ? you as any TranscriptionEngine : them },
                    makeWriter: { try TranscriptWriter(meetingName: "Diarized", directory: dir, date: fixedDate, writeReadableRender: true) },
                    diarizer: SpeakerDiarizer(embedder: AngleEmbedder()))
            }
            await session.loadTargets()
            await session.start(target: session.availableTargets.first!)
            guard let jsonlURL = await session.outputURL, let mdURL = await session.readableURL else {
                s.expect(false, "session opened both files"); return
            }
            s.expect(await waitUntil { ((try? decodeLines(jsonlURL).count) ?? 0) == 7 }, "all seven lines written live")

            func themSpeakers() throws -> [String?] {
                try decodeLines(jsonlURL).filter { $0.source == .them }.sorted { $0.start < $1.start }.map { $0.attribution?.speaker }
            }
            s.expectEqual(try themSpeakers(), ["Speaker 1", "Speaker 2", "Speaker 1", "Speaker 1", "Speaker 1", "Speaker 3"],
                          "live labels (the drifting voice is over-split)")
            s.expect(try mdLines(mdURL).contains("[00:00:02] Speaker 2 (them): line 1"), "live md shows the live label")
            s.expect(try !decodeLines(jsonlURL).contains { $0.text == "late line" }, "the late line is not written before stop")

            await session.stop()
            guard case .saved = await session.state else { s.expect(false, "session saved"); return }

            s.expectEqual(try themSpeakers(), ["Speaker 1", "Speaker 1", "Speaker 1", "Speaker 1", "Speaker 1", "Speaker 2", "Speaker 2"],
                          "after stop the jsonl carries the final labels, the late line's included")
            let lines = try decodeLines(jsonlURL)
            s.expectEqual(lines.count, 8, "every line still decodes; none lost")
            s.expect(lines.filter { $0.source == .them }.allSatisfy {
                $0.attribution?.source == "voice" && $0.attribution?.displayName == nil && ($0.attribution?.confidence ?? 0) > 0
            }, "them lines are voice-only: source voice, a confidence, no displayName")
            s.expect(lines.filter { $0.source == .you }.allSatisfy { $0.attribution == nil }, "you lines are never labelled")
            let md = try mdLines(mdURL)
            s.expect(md.contains("[00:00:02] Speaker 1 (them): line 1") && md.contains("[00:00:10] Speaker 2 (them): line 5"),
                     "md shows the final labels")
            s.expect(md.contains("[00:00:11] Speaker 2 (them): late line"), "md has the late line with its final label")
            s.expect(md.contains("[00:00:00] you: mine"), "md you line unchanged")
            s.expectEqual(await session.finalizedTranscript.filter { $0.source == .them }.map { $0.attribution?.speaker },
                          ["Speaker 1", "Speaker 1", "Speaker 1", "Speaker 1", "Speaker 1", "Speaker 2", "Speaker 2"],
                          "in-memory transcript shows the final labels too")
            s.expectEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 2, "no temp file left behind")
        }

        await s.checkAsync("MeetingSession + SpeakerDiarizer: a line folded at stop into a speaker whose voice is opposite its own still gets that speaker's label in the files") { s in
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            // 10 s at 0°, then 2 s at 180°: live, the second is its own speaker;
            // at stop its cluster is too small and is folded into Speaker 1,
            // with a similarity of -1 to that speaker's centroid.
            let plan: [(start: Double, end: Double, deg: Double)] = [(0, 10, 0), (10, 12, 180)]
            var audio: [Float] = []
            for p in plan { audio += [Float](repeating: Float(0.1 + p.deg / 1000), count: Int((p.end - p.start) * 100)) }
            let chunks = stride(from: 0, to: audio.count, by: 70).map { i in
                AudioChunk(samples: Array(audio[i..<min(i + 70, audio.count)]), sampleRate: 100, channelCount: 1,
                           source: .them, startTime: Double(i) / 100)
            }
            let them = AudioDrivenEngine(script: plan.enumerated().map {
                TranscriptEvent(kind: .finalized, source: .them, start: $0.element.start, end: $0.element.end, text: "line \($0.offset)")
            })
            let you = FakeTranscriptionEngine(script: [], emitOnStart: true)
            let source = FakeAudioSource(script: chunks, finishAfterScript: false)
            let session = await MainActor.run {
                MeetingSession(
                    audioSource: source,
                    engineFactory: { tag, _ in tag == .you ? you as any TranscriptionEngine : them },
                    makeWriter: { try TranscriptWriter(meetingName: "Folded", directory: dir, date: fixedDate, writeReadableRender: true) },
                    diarizer: SpeakerDiarizer(embedder: AngleEmbedder()))
            }
            await session.loadTargets()
            await session.start(target: session.availableTargets.first!)
            guard let jsonlURL = await session.outputURL, let mdURL = await session.readableURL else {
                s.expect(false, "session opened both files"); return
            }
            s.expect(await waitUntil { ((try? decodeLines(jsonlURL).count) ?? 0) == 2 }, "both lines written live")
            s.expectEqual(try decodeLines(jsonlURL).map { $0.attribution?.speaker }, ["Speaker 1", "Speaker 2"],
                          "live, the 180° line is its own speaker")

            await session.stop()
            guard case .saved = await session.state else { s.expect(false, "session saved"); return }

            s.expectEqual(try decodeLines(jsonlURL).sorted { $0.start < $1.start }.map { $0.attribution?.speaker },
                          ["Speaker 1", "Speaker 1"], "after stop the jsonl gives both lines the final Speaker 1")
            let md = try mdLines(mdURL)
            s.expectEqual(md, ["[00:00:00] Speaker 1 (them): line 0", "[00:00:10] Speaker 1 (them): line 1"],
                          "after stop the md gives both lines Speaker 1")
            s.expect(!md.contains { $0.contains("Speaker 2") }, "no md line keeps the obsolete Speaker 2")
        }

        await s.checkAsync("MeetingSession + SpeakerDiarizer: a slow embedding warns that speaker labels stopped; no line is labelled, not even the timed-out one whose embedding returns late, and the recording saves") { s in
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let chunks = (0..<6).map { i in
                AudioChunk(samples: [Float](repeating: 0.1, count: 100), sampleRate: 100, channelCount: 1,
                           source: .them, startTime: Double(i))
            }
            let them = AudioDrivenEngine(script: (0..<3).map {
                TranscriptEvent(kind: .finalized, source: .them, start: Double($0 * 2), end: Double($0 * 2 + 2), text: "line \($0)")
            })
            let you = FakeTranscriptionEngine(script: [], emitOnStart: true)
            let source = FakeAudioSource(script: chunks, finishAfterScript: false)
            let embedder = FirstCallSlowEmbedder()
            let session = await MainActor.run {
                MeetingSession(
                    audioSource: source,
                    engineFactory: { tag, _ in tag == .you ? you as any TranscriptionEngine : them },
                    makeWriter: { try TranscriptWriter(meetingName: "SlowEmbed", directory: dir, date: fixedDate, writeReadableRender: true) },
                    attributionQueryTimeout: .milliseconds(50),
                    diarizer: SpeakerDiarizer(embedder: embedder))
            }
            await session.loadTargets()
            await session.start(target: session.availableTargets.first!)
            guard let jsonlURL = await session.outputURL else { s.expect(false, "session opened the transcript"); return }
            s.expect(await waitUntil { ((try? decodeLines(jsonlURL).count) ?? 0) == 3 }, "all three them lines written live")
            s.expectEqual(await session.lastWarning,
                          "Speaker labels stopped for the rest of this recording (labelling a segment took too long).",
                          "the timeout is surfaced as a warning")
            // Stop only after the abandoned query's embedding came back (and
            // the diarizer had a moment to take it), so a recorded late
            // embedding would show up as a final label below.
            s.expect(await waitUntil { embedder.firstCallReturned }, "the timed-out embedding returned late")
            try? await Task.sleep(for: .milliseconds(50))

            await session.stop()
            guard case .saved = await session.state, let mdURL = await session.readableURL else { s.expect(false, "session saved"); return }
            let lines = try decodeLines(jsonlURL)
            s.expectEqual(lines.map(\.text), ["line 0", "line 1", "line 2"], "every them line written, in order")
            s.expect(lines.allSatisfy { $0.attribution == nil }, "no line is labelled, the timed-out one included")
            s.expect(try mdLines(mdURL).allSatisfy { $0.contains("] them: ") }, "md lines are unlabelled too")
        }

        // MARK: (f) CoreML embedder input preparation (no model files needed)

        s.check("CoreMLSpeakerEmbedder.resampled: 48 kHz to 16 kHz keeps length and timing, passes speech-band tones, removes tones above 8 kHz") { s in
            func tone(_ hz: Double, rate: Double, seconds: Double = 1) -> [Float] {
                (0..<Int(rate * seconds)).map { Float(0.5 * sin(2 * .pi * hz * Double($0) / rate)) }
            }
            guard let low = CoreMLSpeakerEmbedder.resampled(tone(1_000, rate: 48_000), from: 48_000),
                  let high = CoreMLSpeakerEmbedder.resampled(tone(10_000, rate: 48_000), from: 48_000) else {
                s.expect(false, "resampling returned nil"); return
            }
            guard low.count == 16_000, high.count == 16_000 else {
                s.expect(false, "1 s at 48 kHz becomes 16,000 samples (got \(low.count) and \(high.count))"); return
            }
            let reference = tone(1_000, rate: 16_000)
            let error = (500..<15_500).map { abs(low[$0] - reference[$0]) }.max() ?? 1
            s.expect(error < 0.01, "1 kHz tone matches a 16 kHz 1 kHz tone sample for sample (max error \(error))")
            let rms = (high[500..<15_500].reduce(0) { $0 + $1 * $1 } / 15_000).squareRoot()
            s.expect(rms < 0.02, "10 kHz tone is filtered out, not aliased (rms \(rms), input 0.35)")
            s.expect(CoreMLSpeakerEmbedder.resampled([], from: 48_000) == nil, "empty input has no audio")
        }

        s.check("CoreMLSpeakerEmbedder.modelWindows: a short span is repeated to fill one window; a long span is cut into equal pieces, each repeated") { s in
            s.expectEqual(CoreMLSpeakerEmbedder.modelWindows(for: [1, 2, 3, 4], windowLength: 10),
                          [[1, 2, 3, 4, 1, 2, 3, 4, 1, 2]], "short span tiled to the window")
            let long = (0..<25).map(Float.init)
            s.expectEqual(CoreMLSpeakerEmbedder.modelWindows(for: long, windowLength: 10), [
                [0, 1, 2, 3, 4, 5, 6, 7, 0, 1],
                [8, 9, 10, 11, 12, 13, 14, 15, 8, 9],
                [16, 17, 18, 19, 20, 21, 22, 23, 24, 16],
            ], "25 samples: three pieces of 8, 8, 9, each tiled to 10")
            s.expectEqual(CoreMLSpeakerEmbedder.modelWindows(for: [], windowLength: 10), [], "no audio, no window")
        }

        s.check("AlembicCheck diarize: dispatched with its arguments") { s in
            let args = ["a.wav", "b.wav", "--segment-seconds", "3", "--expect-speakers", "3", "--models", "/m"]
            s.expectEqual(SubcommandDispatch.resolve(arguments: ["AlembicCheck", "diarize"] + args), .diarize(args: args),
                          "diarize dispatches with its sub-arguments")
        }

        // MARK: (d) off by default

        await s.checkAsync("MeetingSession without a diarizer: output bytes match the pre-diarization format, Vision attribution shape included") { s in
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let you = FakeTranscriptionEngine(script: [
                TranscriptEvent(kind: .finalized, source: .you, start: 0, end: 1, text: "hello"),
            ], emitOnStart: true)
            let them = FakeTranscriptionEngine(script: [
                TranscriptEvent(kind: .finalized, source: .them, start: 1, end: 2, text: "hi there"),
                TranscriptEvent(kind: .finalized, source: .them, start: 2, end: 3.5, text: "unnamed"),
            ], emitOnStart: false)
            let source = FakeAudioSource(script: [
                AudioChunk(samples: [0.1, 0.2], sampleRate: 48_000, channelCount: 1, source: .them, startTime: 1),
            ], finishAfterScript: true)
            let provider = FakeAttributionProvider(script: [1...2: SpeakerAttributionResult(displayName: "Alex Kim", confidence: 0.87)])
            let session = await MainActor.run {
                MeetingSession(
                    audioSource: source,
                    engineFactory: { tag, _ in tag == .you ? you : them },
                    makeWriter: { try TranscriptWriter(meetingName: "Off", directory: dir, date: fixedDate, writeReadableRender: true) },
                    attributionProvider: provider)
            }
            await session.loadTargets()
            await session.start(target: session.availableTargets.first!)
            s.expect(await waitUntil { await MainActor.run { !session.finalizedTranscript.isEmpty } }, "you line ingested first")
            await session.stop()
            guard case .saved(let url) = await session.state, let mdURL = await session.readableURL else {
                s.expect(false, "session saved"); return
            }
            // Golden bytes produced by the same session on the code before diarization existed.
            s.expectEqual(try String(contentsOf: url, encoding: .utf8), """
                {"end":1,"schemaVersion":1,"source":"you","start":0,"text":"hello"}
                {"attribution":{"confidence":0.87,"displayName":"Alex Kim","source":"vision"},"end":2,"schemaVersion":1,"source":"them","start":1,"text":"hi there"}
                {"end":3.5,"schemaVersion":1,"source":"them","start":2,"text":"unnamed"}

                """, "jsonl bytes unchanged")
            s.expectEqual(try mdLines(mdURL), [
                "[00:00:00] you: hello",
                "[00:00:01] Alex Kim (them): hi there",
                "[00:00:02] them: unnamed",
            ], "md lines unchanged")
        }
    }
}
