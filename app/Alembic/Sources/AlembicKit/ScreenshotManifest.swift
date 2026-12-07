import Foundation

/// One line of `screenshots.jsonl`. Nil fields are omitted from the JSON.
public struct ScreenshotManifestEvent: Sendable, Codable, Equatable {
    public enum Kind: String, Sendable, Codable {
        case kept, same, build, notKeptCap, blank
    }

    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let id: String
    public let at: Double
    public let kind: Kind
    public let n: Int?
    public let file: String?
    public let sameAs: Int?
    public let title: String?
    public let summary: String?
    public let width: Int?
    public let height: Int?

    public init(
        schemaVersion: Int = ScreenshotManifestEvent.currentSchemaVersion,
        id: String, at: Double, kind: Kind,
        n: Int? = nil, file: String? = nil, sameAs: Int? = nil,
        title: String? = nil, summary: String? = nil,
        width: Int? = nil, height: Int? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.at = at
        self.kind = kind
        self.n = n
        self.file = file
        self.sameAs = sameAs
        self.title = title
        self.summary = summary
        self.width = width
        self.height = height
    }
}

/// Errors from recording a manifest event.
public enum ScreenshotManifestError: Error, Equatable {
    /// A `kept` or `build` decision was recorded without JPEG data.
    case missingImage
    /// A `build` named a slide that was never kept in this folder.
    case unknownSlide(Int)
}

/// Writes one session's slide folder: JPEGs, `screenshots.jsonl` and
/// `screenshots.md`. The folder is created on the first kept slide; events
/// before that are dropped. The first event starts a fresh `screenshots.jsonl`.
public struct ScreenshotManifest: Sendable {
    public let folder: URL
    public private(set) var events: [ScreenshotManifestEvent] = []
    private var files: [Int: String] = [:]

    public var jsonlURL: URL { folder.appendingPathComponent("screenshots.jsonl") }
    public var markdownURL: URL { folder.appendingPathComponent("screenshots.md") }

    public init(folder: URL) {
        self.folder = folder
    }

    /// Records one deduper decision at session time `at`. `kept` and `build`
    /// need `jpeg`. Returns the written event, or nil when it was dropped.
    @discardableResult
    public mutating func record(
        _ decision: SlideDeduper.Decision,
        at: Double,
        title: String?,
        summary: String,
        jpeg: Data? = nil,
        width: Int? = nil,
        height: Int? = nil
    ) throws -> ScreenshotManifestEvent? {
        if case .kept = decision {} else if events.isEmpty { return nil }

        let id = String(format: "s%04d", events.count + 1)
        let text = summary.isEmpty ? nil : summary
        let event: ScreenshotManifestEvent
        switch decision {
        case .kept(let n), .build(let n):
            guard let jpeg else { throw ScreenshotManifestError.missingImage }
            let file: String
            if case .kept = decision {
                file = String(format: "%02d-", n) + SlideText.slug(title) + ".jpg"
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } else {
                guard let existing = files[n] else { throw ScreenshotManifestError.unknownSlide(n) }
                file = existing
            }
            try jpeg.write(to: folder.appendingPathComponent(file), options: .atomic)
            files[n] = file
            let isKept = if case .kept = decision { true } else { false }
            event = ScreenshotManifestEvent(
                id: id, at: at, kind: isKept ? .kept : .build, n: n, file: file,
                title: title, summary: text, width: width, height: height)
        case .same(let n):
            event = ScreenshotManifestEvent(id: id, at: at, kind: .same, sameAs: n, title: title, summary: text)
        case .notKeptCap:
            event = ScreenshotManifestEvent(id: id, at: at, kind: .notKeptCap, title: title, summary: text)
        case .blank:
            event = ScreenshotManifestEvent(id: id, at: at, kind: .blank)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var line = try encoder.encode(event)
        line.append(0x0A)
        if events.isEmpty {
            try Data().write(to: jsonlURL)
        } else if !FileManager.default.fileExists(atPath: jsonlURL.path) {
            FileManager.default.createFile(atPath: jsonlURL.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: jsonlURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
        try handle.synchronize()

        events.append(event)
        try Data(markdown().utf8).write(to: markdownURL, options: .atomic)
        return event
    }

    /// The full `screenshots.md` text for the events written so far.
    public func markdown() -> String {
        var lines = [
            "Screenshots for `\(folder.lastPathComponent)`. Times are h:mm:ss from the session start.",
            "",
            "## Screenshots",
            "",
        ]
        for e in events {
            let status: String
            switch e.kind {
            case .kept: status = "**kept: \(e.file ?? "")**."
            case .same: status = "same as \(Self.index(e.sameAs))."
            case .build: status = "same as \(Self.index(e.n)) (fuller build)."
            case .notKeptCap: status = "not kept (cap)."
            case .blank: status = "blank."
            }
            let summary = e.kind == .blank ? "" : (e.summary ?? "")
            let tail = summary.isEmpty ? "" : " " + summary
            lines.append("- \(Self.clock(e.at)) `\(e.id)` \(status)\(tail)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Formats session seconds as `h:mm:ss` with unpadded hours.
    public static func clock(_ seconds: Double) -> String {
        let total = Int(max(0, seconds).rounded(.down))
        return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    private static func index(_ n: Int?) -> String {
        String(format: "%02d", n ?? 0)
    }
}
