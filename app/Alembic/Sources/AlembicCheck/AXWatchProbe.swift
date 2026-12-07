import Foundation
import ApplicationServices
import AppKit

/// Live diagnostic:
/// `swift run AlembicCheck ax-watch <bundle-prefix> [--window-title <substring>] [--seconds <n>]
///  [--interval <seconds>] [--attr <AXAttributeName>]... [--out <dir>] [--max-visits <n>]`
///
/// Snapshots the Accessibility tree of a meeting app's windows repeatedly and
/// records what changes between snapshots, so a live call shows WHERE the app
/// exposes "this participant is speaking" (an attribute that flips, or a node
/// that appears and disappears) and which ancestor carries the participant's
/// name. `ax-dump` takes a single snapshot and cannot show an indicator
/// toggling.
///
/// Writes `baseline.txt`, `changes.txt` and `summary.txt` to a gitignored
/// scratch folder (default `app/Alembic/.ax-watch-scratch/<timestamp>/`).
/// Output contains real participant names and on-screen text: never commit or
/// share it.
///
/// Requires the terminal running it to be trusted for Accessibility.
enum AXWatchProbe {

    // MARK: - Pure model (no AX calls; exercised by the check suite)

    struct Node: Equatable {
        /// Stable for the run: assigned from the element's CFEqual/CFHash identity.
        let id: Int
        let parentID: Int?
        let depth: Int
        /// Readable role path, e.g. `AXWindow[0]/AXGroup[2]/AXButton[0]`.
        /// Sibling indexes can shift between snapshots; `id` does not.
        let path: String
        let attributes: [String: String]
    }

    struct Snapshot: Equatable {
        /// Seconds since the watch started.
        let time: Double
        /// Walk (depth-first) order.
        let nodes: [Node]
        var truncated = false
    }

    struct Event: Equatable {
        enum Kind: Equatable {
            case added(attributes: [String: String])
            case removed
            case changed(attribute: String, old: String?, new: String?)
        }
        let time: Double
        let nodeID: Int
        let path: String
        let kind: Kind
    }

    struct RankedNode: Equatable {
        let id: Int
        let path: String
        let changeCount: Int
        let attributeCounts: [String: Int]
    }

    struct Churn: Equatable {
        let parentPath: String
        let added: Int
        let removed: Int
    }

    static let standardAttributes = [
        "AXRole", "AXSubrole", "AXRoleDescription", "AXTitle", "AXDescription",
        "AXValue", "AXHelp", "AXSelected", "AXFocused", "AXEnabled",
        "AXDOMIdentifier", "AXDOMClassList",
    ]

    /// Events turning `old` into `new`, keyed by node id (never by path, so a
    /// sibling inserted before a node does not make it look changed).
    static func diff(from old: Snapshot, to new: Snapshot) -> [Event] {
        let oldByID = Dictionary(old.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let newIDs = Set(new.nodes.map(\.id))
        var events: [Event] = []
        for node in new.nodes {
            guard let before = oldByID[node.id] else {
                events.append(Event(time: new.time, nodeID: node.id, path: node.path,
                                    kind: .added(attributes: node.attributes)))
                continue
            }
            for name in orderedNames(Set(before.attributes.keys).union(node.attributes.keys)) {
                let was = before.attributes[name], now = node.attributes[name]
                if was != now {
                    events.append(Event(time: new.time, nodeID: node.id, path: node.path,
                                        kind: .changed(attribute: name, old: was, new: now)))
                }
            }
        }
        for node in old.nodes where !newIDs.contains(node.id) {
            events.append(Event(time: new.time, nodeID: node.id, path: node.path, kind: .removed))
        }
        return events
    }

    /// Nodes ordered by number of attribute-change events (ties: lower id first).
    static func rankByChanges(_ events: [Event], limit: Int) -> [RankedNode] {
        var byID: [Int: RankedNode] = [:]
        for event in events {
            guard case .changed(let attribute, _, _) = event.kind else { continue }
            let prior = byID[event.nodeID]
            var counts = prior?.attributeCounts ?? [:]
            counts[attribute, default: 0] += 1
            byID[event.nodeID] = RankedNode(id: event.nodeID, path: event.path,
                                            changeCount: (prior?.changeCount ?? 0) + 1,
                                            attributeCounts: counts)
        }
        return Array(byID.values.sorted {
            $0.changeCount != $1.changeCount ? $0.changeCount > $1.changeCount : $0.id < $1.id
        }.prefix(limit))
    }

    /// Parent role paths under which nodes were added/removed most often.
    static func rankByChurn(_ events: [Event], limit: Int) -> [Churn] {
        var counts: [String: (added: Int, removed: Int)] = [:]
        for event in events {
            let parent = event.path.split(separator: "/").dropLast().joined(separator: "/")
            switch event.kind {
            case .added: counts[parent, default: (0, 0)].added += 1
            case .removed: counts[parent, default: (0, 0)].removed += 1
            case .changed: continue
            }
        }
        return Array(counts.map { Churn(parentPath: $0.key, added: $0.value.added, removed: $0.value.removed) }
            .sorted {
                let l = $0.added + $0.removed, r = $1.added + $1.removed
                return l != r ? l > r : $0.parentPath < $1.parentPath
            }
            .prefix(limit))
    }

    /// Standard attributes first in their fixed order, then the rest sorted.
    static func orderedNames<S: Sequence>(_ names: S) -> [String] where S.Element == String {
        let set = Set(names)
        return standardAttributes.filter(set.contains) + set.subtracting(standardAttributes).sorted()
    }

    /// Values are compared in full; only this text form clips them.
    static func render(_ attributes: [String: String]) -> String {
        orderedNames(attributes.keys).map { "\($0)=\"\(clip(attributes[$0]!))\"" }.joined(separator: " ")
    }

    // MARK: - Live glue (AX IPC; not pure-testable)

    /// Hashable by the element's own CFEqual/CFHash identity.
    private struct ElementKey: Hashable {
        let element: AXUIElement
        static func == (lhs: ElementKey, rhs: ElementKey) -> Bool { CFEqual(lhs.element, rhs.element) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
    }

    /// Set from the SIGINT handler, read by the watch loop.
    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        var isSet: Bool { lock.withLock { stopped } }
        func set() { lock.withLock { stopped = true } }
    }

    private static let usage = "usage: swift run AlembicCheck ax-watch <bundle-prefix> [--window-title <substring>] [--seconds <n>] [--interval <seconds>] [--attr <AXAttributeName>]... [--out <dir>] [--max-visits <n>]"

    private static func fail(_ message: String) -> Never {
        print("ax-watch: \(message)")
        exit(1)
    }

    static func run(arguments: [String]) async {
        var bundlePrefix: String?
        var windowTitle: String?
        var seconds = 60.0
        var interval = 0.5
        var extraAttributes: [String] = []
        var outArg: String?
        var maxVisits = 20_000
        let maxDepth = 100

        var iterator = arguments.makeIterator()
        func value(_ flag: String) -> String {
            guard let v = iterator.next() else { fail("\(flag) requires a value\n\(usage)") }
            return v
        }
        while let arg = iterator.next() {
            switch arg {
            case "--window-title": windowTitle = value(arg).lowercased()
            case "--seconds":
                guard let n = Double(value(arg)), n.isFinite, n > 0 else { fail("--seconds must be a finite positive number") }
                seconds = n
            case "--interval":
                guard let n = Double(value(arg)), n.isFinite, n >= 0 else { fail("--interval must be a finite non-negative number") }
                interval = n
            case "--attr": extraAttributes.append(value(arg))
            case "--out": outArg = value(arg)
            case "--max-visits":
                guard let n = Int(value(arg)), n > 0 else { fail("--max-visits must be a positive integer") }
                maxVisits = n
            default:
                if arg.hasPrefix("--") { fail("unrecognized flag \"\(arg)\"\n\(usage)") }
                if let bundlePrefix { fail("multiple bundle-prefix arguments (\"\(bundlePrefix)\" and \"\(arg)\")\n\(usage)") }
                bundlePrefix = arg
            }
        }
        guard let bundlePrefix else { fail("a bundle prefix is required\n\(usage)") }

        // Output path: same privacy policy as frame-dump — outside the repo,
        // or under a gitignored diagnostics directory.
        let cwd = FileManager.default.currentDirectoryPath
        let packageRoot = FrameDumpProbe.packageRoot(startingAt: cwd) ?? cwd
        let repoRoot = FrameDumpProbe.gitRoot(startingAt: packageRoot) ?? packageRoot
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        formatter.timeZone = TimeZone(identifier: "UTC")
        let outPath = FrameDumpProbe.canonicalizePath(
            outArg ?? packageRoot + "/.ax-watch-scratch/" + formatter.string(from: Date()), cwd: cwd)
        guard FrameDumpProbe.isPathAllowed(outPath, repoRoot: repoRoot,
                                           gitignorePatterns: ["app/Alembic/.ax-watch-scratch/"]) else {
            fail("--out \(outArg ?? outPath) is inside the repository and not gitignored; use --out <path outside the repo> or a path under app/Alembic/.ax-watch-scratch/")
        }

        guard AXIsProcessTrusted() else {
            print("""
            ax-watch: this process is not trusted for Accessibility.
            Grant your terminal app access in System Settings → Privacy & Security → Accessibility, then re-run.
            """)
            exit(1)
        }

        let prefix = bundlePrefix.lowercased()
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier?.lowercased().hasPrefix(prefix) ?? false
        }
        guard !apps.isEmpty else { fail("no running app matches bundle prefix \"\(bundlePrefix)\"") }

        // Directories this run creates, deepest first, so an empty first
        // snapshot can remove them again (rmdir never removes a non-empty one).
        var createdDirs: [String] = []
        var missing = outPath
        while !missing.isEmpty, missing != "/", !FileManager.default.fileExists(atPath: missing) {
            createdDirs.append(missing)
            missing = (missing as NSString).deletingLastPathComponent
        }
        do {
            try FileManager.default.createDirectory(atPath: outPath, withIntermediateDirectories: true)
        } catch {
            fail("could not create output directory \(outPath): \(error)")
        }
        print("""
        ⚠️  This tool captures real participant names and on-screen text.
            Never commit or share files under \(outPath).
        """)

        // Electron apps expose web content to AX only once asked. Chrome rejects this
        // attribute (unsupported) but exposed web content without it when tested.
        var manualResults: [(pid: pid_t, result: String)] = []
        var enabledByUs: [pid_t] = []
        for app in apps {
            let pid = app.processIdentifier
            let axApp = AXUIElementCreateApplication(pid)
            var current: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, "AXManualAccessibility" as CFString, &current) == .success,
               (current as? Bool) == true {
                manualResults.append((pid, "already on"))
                continue
            }
            let err = AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            if err == .success {
                enabledByUs.append(pid)
                manualResults.append((pid, "set by ax-watch (restored on exit)"))
            } else {
                manualResults.append((pid, "not set (AXError \(err.rawValue))"))
            }
        }
        let restorePIDs = enabledByUs
        func restoreManualAccessibility() {
            for pid in restorePIDs {
                _ = AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid),
                                             "AXManualAccessibility" as CFString, kCFBooleanFalse)
            }
        }

        // Ctrl-C ends the watch early; output is still written and the
        // attribute restored on the normal path below.
        let stop = StopFlag()
        signal(SIGINT, SIG_IGN)
        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        sigint.setEventHandler { stop.set() }
        sigint.resume()

        let attributeNames = standardAttributes + extraAttributes.filter { !standardAttributes.contains($0) }
        let requestNames = (attributeNames + [kAXChildrenAttribute as String]) as CFArray
        var ids: [ElementKey: Int] = [:]

        func snapshot(time: Double) -> Snapshot {
            var nodes: [Node] = []
            var truncated = false

            func walk(_ element: AXUIElement, parentID: Int?, depth: Int, parentPath: String?, index: Int) {
                guard nodes.count < maxVisits else { truncated = true; return }
                guard depth <= maxDepth else { return }
                let key = ElementKey(element: element)
                let id: Int
                if let known = ids[key] { id = known } else { id = ids.count + 1; ids[key] = id }

                var values: CFArray?
                _ = AXUIElementCopyMultipleAttributeValues(
                    element, requestNames, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
                let array = (values as? [AnyObject]) ?? []
                var attributes: [String: String] = [:]
                for (i, name) in attributeNames.enumerated() where i < array.count {
                    if let rendered = renderValue(array[i]) { attributes[name] = rendered }
                }
                let path = (parentPath.map { $0 + "/" } ?? "") + "\(attributes["AXRole"] ?? "?")[\(index)]"
                nodes.append(Node(id: id, parentID: parentID, depth: depth, path: path, attributes: attributes))

                let children = array.count > attributeNames.count
                    ? (array[attributeNames.count] as? [AXUIElement]) ?? [] : []
                for (i, child) in children.enumerated() {
                    walk(child, parentID: id, depth: depth + 1, parentPath: path, index: i)
                    if truncated { return }
                }
            }

            for app in apps {
                let axApp = AXUIElementCreateApplication(app.processIdentifier)
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
                      let windows = value as? [AXUIElement] else { continue }
                for (index, window) in windows.enumerated() {
                    if let windowTitle {
                        var title: CFTypeRef?
                        _ = AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title)
                        guard ((title as? String) ?? "").lowercased().contains(windowTitle) else { continue }
                    }
                    walk(window, parentID: nil, depth: 0, parentPath: nil, index: index)
                    if truncated { break }
                }
                if truncated { break }
            }
            return Snapshot(time: time, nodes: nodes, truncated: truncated)
        }

        print("ax-watch: watching \(bundlePrefix) for \(Int(seconds))s; Ctrl-C to stop early.")
        let started = ProcessInfo.processInfo.systemUptime
        var baseline: Snapshot?
        var previous: Snapshot?
        var events: [Event] = []
        var lastKnown: [Int: Node] = [:]
        var walkDurations: [Double] = []
        var truncatedCount = 0
        var lastProgress = 0.0

        while !stop.isSet, ProcessInfo.processInfo.systemUptime - started < seconds {
            let walkStart = ProcessInfo.processInfo.systemUptime
            let snap = snapshot(time: walkStart - started)
            let walkEnd = ProcessInfo.processInfo.systemUptime
            if previous == nil, snap.nodes.isEmpty {
                restoreManualAccessibility()
                for dir in createdDirs { rmdir(dir) }
                fail("no window of the matched app(s) was walked"
                     + (windowTitle.map { "; no window title contains \"\($0)\" (check --window-title)" } ?? "; the app(s) expose no Accessibility windows")
                     + ". Nothing written.")
            }
            walkDurations.append(walkEnd - walkStart)
            if snap.truncated { truncatedCount += 1 }
            if let previous { events += diff(from: previous, to: snap) } else { baseline = snap }
            for node in snap.nodes { lastKnown[node.id] = node }
            previous = snap

            if walkEnd - started - lastProgress >= 5 {
                lastProgress = walkEnd - started
                print(String(format: "ax-watch: [%5.1fs] %d snapshot(s), %d node(s), last walk %.0f ms",
                             lastProgress, walkDurations.count, snap.nodes.count, (walkEnd - walkStart) * 1000))
            }
            // `--interval` spaces snapshot STARTS; a slow walk just runs back to back.
            // The wait never runs past the `--seconds` deadline.
            while !stop.isSet, ProcessInfo.processInfo.systemUptime < min(walkStart + interval, started + seconds) {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        sigint.cancel()
        restoreManualAccessibility()

        // MARK: Output

        let mean = walkDurations.isEmpty ? 0 : walkDurations.reduce(0, +) / Double(walkDurations.count)
        var summary = """
        ax-watch summary — \(bundlePrefix) — \(Date())
        window filter: \(windowTitle.map { "title contains \"\($0)\"" } ?? "all windows")
        pids: \(apps.map { "\($0.processIdentifier) (\($0.bundleIdentifier ?? "?"))" }.joined(separator: ", "))
        AXManualAccessibility (restored on normal exit and Ctrl-C if ax-watch set it):

        """
        for entry in manualResults { summary += "  pid \(entry.pid): \(entry.result)\n" }
        summary += String(format: "snapshots: %d; walk mean %.0f ms, max %.0f ms\n",
                          walkDurations.count, mean * 1000, (walkDurations.max() ?? 0) * 1000)
        summary += "truncated snapshots (hit --max-visits \(maxVisits)): \(truncatedCount)"
        summary += truncatedCount > 0 ? " — nodes past the cut show up as spurious removed/added events\n" : "\n"
        summary += "events: \(events.count)\n"

        summary += "\n=== Top 40 nodes by attribute-change events ===\n"
        for ranked in rankByChanges(events, limit: 40) {
            let counts = orderedNames(ranked.attributeCounts.keys)
                .map { "\($0)×\(ranked.attributeCounts[$0]!)" }.joined(separator: ", ")
            summary += "\n#\(ranked.id) \(ranked.path) — \(ranked.changeCount) change(s): \(counts)\n"
            if let node = lastKnown[ranked.id] {
                summary += "  last seen: \(render(node.attributes))\n"
            }
            var ancestorID = lastKnown[ranked.id]?.parentID
            var shown = 0
            while let id = ancestorID, let ancestor = lastKnown[id], shown < 3 {
                let label = ["AXTitle", "AXDescription"].compactMap { name in
                    ancestor.attributes[name].map { "\(name)=\"\(clip($0))\"" }
                }
                if !label.isEmpty {
                    summary += "  ancestor #\(ancestor.id) \(ancestor.attributes["AXRole"] ?? "?"): \(label.joined(separator: " "))\n"
                    shown += 1
                }
                ancestorID = ancestor.parentID
            }
        }

        summary += "\n=== Parent paths by nodes added/removed ===\n"
        for churn in rankByChurn(events, limit: 40) {
            summary += "  +\(churn.added) -\(churn.removed)  \(churn.parentPath.isEmpty ? "<window root>" : churn.parentPath)\n"
        }

        var baselineText = "ax-watch baseline — \(bundlePrefix)\n"
        for node in baseline?.nodes ?? [] {
            baselineText += String(format: "%6d ", node.id) + String(repeating: "  ", count: node.depth)
                + render(node.attributes) + "\n"
        }
        if baseline?.truncated == true { baselineText += "[truncated: reached --max-visits \(maxVisits)]\n" }

        var changesText = ""
        for event in events {
            let head = String(format: "%8.2fs #%d %@", event.time, event.nodeID, event.path)
            switch event.kind {
            case .added(let attributes): changesText += "\(head) added \(render(attributes))\n"
            case .removed: changesText += "\(head) removed\n"
            case .changed(let attribute, let old, let new):
                changesText += "\(head) \(attribute): \"\(old ?? "<none>")\" -> \"\(new ?? "<none>")\"\n"
            }
        }

        do {
            try baselineText.write(toFile: outPath + "/baseline.txt", atomically: true, encoding: .utf8)
            try changesText.write(toFile: outPath + "/changes.txt", atomically: true, encoding: .utf8)
            try summary.write(toFile: outPath + "/summary.txt", atomically: true, encoding: .utf8)
        } catch {
            fail("could not write output to \(outPath): \(error)")
        }
        print("ax-watch: \(walkDurations.count) snapshot(s), \(events.count) event(s); written to \(outPath)")
        print("⚠️  Sensitive data warning: files under \(outPath) contain real participant names and on-screen text — never commit or share them.")
    }

    /// Full string (newlines flattened) for a bool, number, string or string
    /// array; nil for missing/error/unsupported values. Never clipped, so a
    /// change anywhere in a long value is still a change.
    private static func renderValue(_ value: AnyObject) -> String? {
        let cf = value as CFTypeRef
        let type = CFGetTypeID(cf)
        if type == CFStringGetTypeID() {
            let s = value as! String
            return s.isEmpty ? nil : flatten(s)
        }
        if type == CFBooleanGetTypeID() { return (value as! Bool) ? "true" : "false" }
        if type == CFNumberGetTypeID() { return (value as! NSNumber).stringValue }
        if type == CFArrayGetTypeID(), let strings = value as? [String] {
            return strings.isEmpty ? nil : flatten("[" + strings.joined(separator: ",") + "]")
        }
        return nil
    }

    private static func flatten(_ s: String) -> String {
        s.replacingOccurrences(of: "\n", with: "\\n")
    }

    /// For text output only (baseline.txt, summary.txt, added events).
    private static func clip(_ s: String, max: Int = 200) -> String {
        s.count <= max ? s : String(s.prefix(max)) + "…"
    }
}
