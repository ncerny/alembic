import Foundation

/// Incremental, crash-safe transcript persistence for a single meeting session.
///
/// ## Responsibilities
/// `TranscriptWriter` owns one **canonical `.jsonl`** file per session and
/// appends exactly one line per **finalized** transcript segment, encoded from
/// the stable `FinalizedSegmentDTO` schema. A `FileHandle` is kept open for the
/// life of the session and flushed (`synchronize()`) after every segment, so a
/// crash mid-meeting still leaves a usable, fully parseable transcript on disk.
///
/// Optionally it also emits a human-readable render (`.md`) alongside the
/// canonical file, with lines of the form `[hh:mm:ss] source: text`, or
/// `[hh:mm:ss] <displayName> (<source>): text` when the segment carries a
/// resolved `attribution.displayName` (else `attribution.speaker`).
///
/// ## Canonical schema decision
/// The `.jsonl` is **uniform: one `FinalizedSegmentDTO` per line, nothing else.**
/// We deliberately do *not* write a session header/metadata line into the
/// canonical file. Rationale: every line in the canonical transcript must decode
/// independently as a `FinalizedSegmentDTO`, which makes crash recovery and
/// downstream parsing trivial (read line, decode, done — no special-casing line
/// zero). Session-level metadata (start time, title) is recoverable from the
/// file name (`<yyyy-MM-dd_HHmm>-<meeting>.jsonl`) and surfaced via `outputURL`,
/// and richer headers can live in a sidecar later without breaking the line
/// schema.
///
/// ## Concurrency
/// This is an `actor`: all file mutation is actor-isolated, so the orchestrator
/// may call ``append(_:)-(TranscriptEvent)`` concurrently from any task without
/// data races. Compiles clean under Swift 6 strict concurrency.
///
/// ## Privacy
/// Transcripts are **sensitive at rest**. The resolved on-disk location is
/// surfaced via ``outputURL`` (and ``readableURL``) so the UI/orchestrator can
/// show the user exactly where their meeting is stored.
public actor TranscriptWriter {
    /// Resolved location of the canonical `.jsonl` transcript for this session.
    public nonisolated let outputURL: URL

    /// Resolved location of the optional human-readable `.md` render, or `nil`
    /// when readable rendering is disabled for this session.
    public nonisolated let readableURL: URL?

    private let jsonlHandle: FileHandle
    private let readableHandle: FileHandle?
    /// The `.md` frontmatter block, kept so ``rewrite(_:)`` can re-render it.
    private let readableHeader: String?
    private let encoder: JSONEncoder
    private var isClosed = false

    /// Number of finalized segments actually persisted (after volatile/empty
    /// filtering). Useful for assertions and orchestrator bookkeeping.
    public private(set) var segmentCount = 0

    /// The most recent error encountered while writing, if any. Writes never
    /// throw out of ``append(_:)-(FinalizedSegmentDTO)`` so a single bad write
    /// can't tear down a live meeting; inspect this for diagnostics.
    public private(set) var lastWriteError: Error?

    // MARK: - Initialization

    /// Opens (creating as needed) the canonical transcript file for a session,
    /// using a `MeetingContext` for file naming and `.md` frontmatter.
    ///
    /// - Parameters:
    ///   - context: Session metadata used for the file name and `.md` frontmatter.
    ///   - directory: Output directory. Defaults to `~/Documents/Alembic/`.
    ///     Created if missing.
    ///   - date: Session start used for the `<yyyy-MM-dd_HHmm>` file-name stamp.
    ///     Defaults to `context.startDate`. Injectable for deterministic tests.
    ///   - writeReadableRender: When `true`, also opens a sibling `.md` file,
    ///     writes the YAML frontmatter block, and mirrors each finalized segment
    ///     as `[hh:mm:ss] source: text`.
    public init(
        context: MeetingContext,
        directory: URL? = nil,
        date: Date? = nil,
        writeReadableRender: Bool = false
    ) throws {
        let resolvedDate = date ?? context.startDate
        let dir = directory ?? TranscriptWriter.defaultDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let base = TranscriptWriter.fileBaseName(meetingName: context.nameForFile, date: resolvedDate)
        let jsonlURL = dir.appendingPathComponent(base + ".jsonl")
        self.outputURL = jsonlURL

        FileManager.default.createFile(atPath: jsonlURL.path, contents: nil)
        self.jsonlHandle = try FileHandle(forWritingTo: jsonlURL)

        if writeReadableRender {
            let mdURL = dir.appendingPathComponent(base + ".md")
            self.readableURL = mdURL
            FileManager.default.createFile(atPath: mdURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: mdURL)
            // Write frontmatter + blank separator line before any segment lines.
            let frontmatter = context.yamlFrontmatter() + "\n"
            try handle.write(contentsOf: Data(frontmatter.utf8))
            self.readableHandle = handle
            self.readableHeader = frontmatter
        } else {
            self.readableURL = nil
            self.readableHandle = nil
            self.readableHeader = nil
        }

        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        self.encoder = enc
    }

    /// Opens (creating as needed) the canonical transcript file for a session.
    ///
    /// - Parameters:
    ///   - meetingName: Human-friendly meeting name; sanitized for the file
    ///     system and embedded in the file name.
    ///   - directory: Output directory. Defaults to `~/Documents/Alembic/`.
    ///     Created if missing.
    ///   - date: Session start used for the `<yyyy-MM-dd_HHmm>` file-name stamp.
    ///     Defaults to now. Injectable for deterministic tests.
    ///   - writeReadableRender: When `true`, also opens a sibling `.md` file and
    ///     mirrors each finalized segment as `[hh:mm:ss] source: text`.
    public init(
        meetingName: String,
        directory: URL? = nil,
        date: Date = Date(),
        writeReadableRender: Bool = false
    ) throws {
        try self.init(
            context: MeetingContext(windowTitle: meetingName, startDate: date),
            directory: directory,
            date: date,
            writeReadableRender: writeReadableRender
        )
    }

    // MARK: - Appending

    /// Persists a finalized `TranscriptEvent`.
    ///
    /// Volatile events are **never** written to the canonical transcript; they
    /// are silently skipped. Empty/whitespace-only text is also skipped. The
    /// event is converted to the canonical schema via `FinalizedSegmentDTO(event:)`.
    public func append(_ event: TranscriptEvent) {
        guard event.kind == .finalized else { return }
        append(FinalizedSegmentDTO(event: event))
    }

    /// Persists a finalized segment DTO as one canonical JSONL line.
    ///
    /// The line is written as a single `write(contentsOf:)` of the full
    /// `"<json>\n"` payload and then flushed, so a crash can never leave a
    /// half-written line that corrupts earlier, already-flushed segments. Text
    /// is trimmed; empty/whitespace-only segments are skipped.
    public func append(_ dto: FinalizedSegmentDTO) {
        guard !isClosed else { return }
        guard let normalized = Self.normalized(dto) else { return }

        do {
            var line = try encoder.encode(normalized)
            line.append(0x0A) // '\n'
            // One atomic write of the complete line, then flush to disk.
            try jsonlHandle.write(contentsOf: line)
            try jsonlHandle.synchronize()

            if let readableHandle {
                let rendered = Data((TranscriptWriter.readableLine(for: normalized) + "\n").utf8)
                try readableHandle.write(contentsOf: rendered)
                try readableHandle.synchronize()
            }

            segmentCount += 1
        } catch {
            lastWriteError = error
        }
    }

    /// Re-stamps `dto` with trimmed text so disk content matches the render;
    /// `nil` for empty/whitespace-only text, which is never persisted.
    private static func normalized(_ dto: FinalizedSegmentDTO) -> FinalizedSegmentDTO? {
        let trimmed = dto.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return FinalizedSegmentDTO(
            schemaVersion: dto.schemaVersion,
            start: dto.start,
            end: dto.end,
            source: dto.source,
            text: trimmed,
            attribution: dto.attribution
        )
    }

    // MARK: - Final rewrite

    /// Replaces the `.jsonl` (and `.md`, when rendered) with `segments`,
    /// rendered exactly as ``append(_:)-(FinalizedSegmentDTO)`` would, and
    /// closes the writer. Used once, at stop, to apply final speaker labels.
    ///
    /// Each file is replaced atomically: both new versions are first written
    /// and flushed to temporary files in the same directory, then renamed over
    /// the originals, `.jsonl` first. If the process dies at any point, each
    /// file is either the complete old or the complete new version. A failure
    /// before the first rename leaves both originals. If the `.md` rename
    /// fails after the `.jsonl` one succeeded, the `.jsonl` (canonical) has
    /// the new content, the `.md` keeps the old, and the thrown
    /// ``RewriteError/readableNotUpdated(_:)`` says so. No temporary file
    /// remains after a throw.
    public func rewrite(_ segments: [FinalizedSegmentDTO]) throws {
        close()
        let lines = segments.compactMap(Self.normalized)
        var jsonl = Data()
        for dto in lines {
            jsonl.append(try encoder.encode(dto))
            jsonl.append(0x0A)
        }
        var staged: [(temp: URL, target: URL)] = []
        defer { for file in staged { try? FileManager.default.removeItem(at: file.temp) } }
        staged.append((try Self.stage(jsonl, beside: outputURL), outputURL))
        if let readableURL, let readableHeader {
            let md = readableHeader + lines.map { Self.readableLine(for: $0) + "\n" }.joined()
            staged.append((try Self.stage(Data(md.utf8), beside: readableURL), readableURL))
        }
        while let file = staged.first {
            guard rename(file.temp.path, file.target.path) == 0 else {
                // Only the `.md` can fail here after the `.jsonl` was replaced.
                if file.target != outputURL { throw RewriteError.readableNotUpdated(file.target) }
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: file.target.path])
            }
            staged.removeFirst()
        }
        segmentCount = lines.count
    }

    /// Why ``rewrite(_:)`` left the `.md` behind the `.jsonl`.
    public enum RewriteError: Error, CustomStringConvertible {
        /// The `.jsonl` was replaced but the readable `.md` at this URL could
        /// not be; it still holds the live labels.
        case readableNotUpdated(URL)

        public var description: String {
            switch self {
            case .readableNotUpdated(let url):
                return "the readable transcript \(url.lastPathComponent) could not be updated " +
                    "(it keeps the live labels; the .jsonl has the final ones)"
            }
        }
    }

    /// Writes `data` to a new temporary file next to `url` and flushes it to
    /// disk. Returns the temporary file; removes it again on a throw.
    private static func stage(_ data: Data, beside url: URL) throws -> URL {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: nil) else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: temp.path])
        }
        do {
            let handle = try FileHandle(forWritingTo: temp)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            return temp
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    // MARK: - Lifecycle

    /// Flushes and closes all open file handles. Idempotent. After `close()`,
    /// further appends are ignored.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        try? jsonlHandle.synchronize()
        try? jsonlHandle.close()
        try? readableHandle?.synchronize()
        try? readableHandle?.close()
    }

    // MARK: - Path & rendering helpers

    /// Default output directory: `~/Documents/Alembic/`.
    public static var defaultDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents")
        return docs.appendingPathComponent("Alembic", isDirectory: true)
    }

    /// Builds `<yyyy-MM-dd_HHmm>-<sanitized-meeting>` (no extension).
    static func fileBaseName(meetingName: String, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd_HHmm"
        let stamp = formatter.string(from: date)
        let safe = sanitize(meetingName)
        return safe.isEmpty ? stamp : "\(stamp)-\(safe)"
    }

    /// Makes a meeting name safe for use as a single file-name component:
    /// strips path separators and other reserved/troublesome characters,
    /// collapses whitespace runs into single hyphens, and collapses consecutive
    /// hyphens into one (so `"CI Agent - DSU"` → `CI-Agent-DSU`).
    static func sanitize(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Disallow path separators, the NUL, and a few characters that are
        // awkward across file systems. Keep it conservative and portable.
        var forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\0")
        forbidden.formUnion(.controlCharacters)
        let cleaned = String(String.UnicodeScalarView(
            trimmed.unicodeScalars.map { forbidden.contains($0) ? " " : $0 }
        ))
        // Collapse internal whitespace into single hyphens.
        let parts = cleaned.split(whereSeparator: { $0 == " " || $0 == "\t" })
        let joined = parts.joined(separator: "-")
        // Collapse consecutive hyphens and trim any leading/trailing hyphens so
        // a title like "CI Agent - DSU" (which produces "CI-Agent---DSU" above)
        // becomes the clean "CI-Agent-DSU".
        return joined
            .components(separatedBy: "-")
            .filter { !$0.isEmpty }
            .joined(separator: "-")
    }

    /// Renders a finalized segment as a human-readable line, deriving
    /// `hh:mm:ss` from the segment `start` (session-relative seconds):
    ///
    /// - With a non-empty (after trimming) `attribution.displayName`:
    ///   `[hh:mm:ss] <displayName> (<source>): text`.
    /// - Else with a non-empty `attribution.speaker`:
    ///   `[hh:mm:ss] <speaker> (<source>): text`.
    /// - Otherwise (no attribution, or no/blank name and speaker): unchanged
    ///   `[hh:mm:ss] source: text`.
    ///
    /// A blank/whitespace-only `displayName` or `speaker` is treated the same
    /// as `nil` defensively; this does not mutate the stored attribution, only
    /// the rendered string.
    static func readableLine(for dto: FinalizedSegmentDTO) -> String {
        let stamp = timestamp(from: dto.start)
        for label in [dto.attribution?.displayName, dto.attribution?.speaker] {
            if let name = label?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                return "[\(stamp)] \(name) (\(dto.source.rawValue)): \(dto.text)"
            }
        }
        return "[\(stamp)] \(dto.source.rawValue): \(dto.text)"
    }

    /// Formats session-relative seconds as zero-padded `hh:mm:ss`.
    /// Negative inputs are clamped to zero.
    ///
    /// `public` so the SwiftUI layer (menu + live transcript window) renders the
    /// exact same `hh:mm:ss` stamps as the on-disk readable `.md` render, keeping
    /// a single source of truth for elapsed/segment time formatting.
    public static func timestamp(from seconds: Double) -> String {
        let total = Int(max(0, seconds).rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }
}
