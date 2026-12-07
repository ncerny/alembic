import Foundation

/// One recognized text line; `box` is normalized to the image, origin top-left.
public struct SlideTextLine: Sendable, Equatable {
    public let text: String
    public let box: CGRect

    public init(text: String, box: CGRect) {
        self.text = text
        self.box = box
    }
}

/// Title, one-line summary and word set derived from a slide's OCR lines.
public struct SlideText: Sendable, Equatable {
    public let title: String?
    public let summary: String
    public let words: Set<String>

    /// Maximum summary length before it is cut on a word boundary.
    public static let summaryLimit = 240

    /// Shapes OCR lines: the tallest line centred in the top third is the title.
    public init(lines: [SlideTextLine]) {
        let ordered = lines.sorted {
            $0.box.minY != $1.box.minY ? $0.box.minY < $1.box.minY : $0.box.minX < $1.box.minX
        }
        let titleLine = ordered
            .filter { $0.box.midY < 1.0 / 3.0 }
            .max { $0.box.height < $1.box.height } ?? ordered.first
        let title = titleLine.map { Self.collapse($0.text) }
        self.title = title

        var parts: [String] = title.map { [$0] } ?? []
        var skipped = false
        let rest = ordered.compactMap { line -> String? in
            if !skipped, line == titleLine { skipped = true; return nil }
            return line.text
        }
        let body = Self.collapse(rest.joined(separator: " "))
        if !body.isEmpty { parts.append(body) }
        self.summary = Self.truncate(parts.joined(separator: " · "), limit: Self.summaryLimit)

        self.words = Self.words(in: lines.map(\.text).joined(separator: " "))
    }

    /// Lowercased alphanumeric tokens of length 2 or more.
    public static func words(in text: String) -> Set<String> {
        let tokens = text.lowercased().split { !$0.isLetter && !$0.isNumber }
        return Set(tokens.filter { $0.count >= 2 }.map(String.init))
    }

    /// File-name slug: lowercase ASCII letters and digits joined by single hyphens.
    public static func slug(_ title: String?) -> String {
        var out = ""
        for scalar in (title ?? "").lowercased().unicodeScalars {
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
            } else if !out.isEmpty, !out.hasSuffix("-") {
                out.append("-")
            }
        }
        out = String(out.prefix(60))
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "slide" : out
    }

    private static func collapse(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let head = text.prefix(limit)
        let cut = head.lastIndex(of: " ").map { head[..<$0] } ?? head
        return cut.trimmingCharacters(in: .whitespaces) + "…"
    }
}
