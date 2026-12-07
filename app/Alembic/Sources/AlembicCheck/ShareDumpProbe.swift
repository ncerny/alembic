import AlembicKit
import AppKit
import Foundation

/// Live diagnostic: `swift run AlembicCheck share-dump <bundle-prefix> [--web]
/// [--max-nodes <n>] [--out <path>]`. Writes the app's Accessibility snapshot as
/// JSON for share-marker calibration. Needs Accessibility.
enum ShareDumpProbe {
    static func run(arguments: [String]) async {
        var prefix: String?, web = false, maxNodes = 4000, out: String?
        var iterator = arguments.makeIterator()
        while let arg = iterator.next() {
            switch arg {
            case "--web": web = true
            case "--max-nodes": maxNodes = iterator.next().flatMap(Int.init) ?? maxNodes
            case "--out": out = iterator.next()
            default:
                guard prefix == nil, !arg.hasPrefix("--") else { fail("unexpected argument \"\(arg)\"") }
                prefix = arg
            }
        }
        guard let prefix = prefix?.lowercased() else { fail("a bundle prefix is required, e.g. com.microsoft.teams2") }
        guard AccessibilityAuthorization.isTrusted() else {
            fail("""
            this process is not trusted for Accessibility.
            Grant your terminal app access in System Settings → Privacy & Security → Accessibility, then re-run.
            """)
        }
        guard let app = NSWorkspace.shared.runningApplications.first(where: { app in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier?.lowercased() else { return false }
            return id == prefix || id.hasPrefix(prefix + ".")
        }) else { fail("no running app matches bundle prefix \"\(prefix)\"") }

        let snapshot = ShareAccessibilitySnapshot.capture(
            pid: app.processIdentifier, webAccessibility: web, maxNodes: maxNodes, timeBudget: 30)
        let destination = out ?? defaultPath()
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: destination).deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(snapshot.root).write(to: URL(fileURLWithPath: destination))
        } catch {
            fail("could not write \(destination): \(error)")
        }
        print("share-dump: \(app.bundleIdentifier ?? prefix) pid \(app.processIdentifier); written to \(destination)")
        if !snapshot.complete {
            print("share-dump: the snapshot is partial (node cap \(maxNodes), time budget, depth limit, or a failed read); a higher --max-nodes helps only with the node cap")
        }
        print("⚠️  Sensitive data warning: this file may contain real meeting participant names and on-screen text — do not commit or share it.")
    }

    /// `<packageRoot>/.frame-dump-scratch/share-dump-<UTC timestamp>.json` (gitignored).
    private static func defaultPath() -> String {
        let cwd = FileManager.default.currentDirectoryPath
        let root = FrameDumpProbe.packageRoot(startingAt: cwd) ?? cwd
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        formatter.timeZone = TimeZone(identifier: "UTC")
        return root + "/.frame-dump-scratch/share-dump-" + formatter.string(from: Date()) + ".json"
    }

    private static func fail(_ message: String) -> Never {
        print("share-dump: \(message)")
        exit(1)
    }
}
