import AppKit
import ApplicationServices
import Foundation

/// Bounded breadth-first Accessibility snapshots of one app. Synchronous IPC:
/// call off the main actor.
public enum ShareAccessibilitySnapshot {
    private static let attributes: [String] = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute, kAXTitleAttribute,
        kAXDescriptionAttribute, kAXValueAttribute, kAXPositionAttribute, kAXSizeAttribute,
    ]

    /// The app's snapshot; its children are the app's windows. `webAccessibility`
    /// sets `AXManualAccessibility` first so browsers expose web content. At
    /// `maxNodes` or past `timeBudget` seconds the walk stops and returns the
    /// partial tree; `complete` is false then, after a failed read, and when a subtree was cut at `maxDepth`.
    public static func capture(
        pid: Int32, webAccessibility: Bool, maxNodes: Int = 4000, maxDepth: Int = 60, timeout: Float = 0.25,
        timeBudget: TimeInterval = 1.0
    ) -> (root: AXNodeSnapshot, complete: Bool) {
        let deadline = ContinuousClock.now + .seconds(timeBudget)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        if webAccessibility {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }

        var readsOK = true
        var nodes = [AXNodeSnapshot(role: kAXApplicationRole)]
        var childIndices: [[Int]] = [[]]
        var queue: [(element: AXUIElement, index: Int, depth: Int)] =
            elements(app, kAXWindowsAttribute, &readsOK).map { ($0, 0, 1) }
        var head = 0
        var cutAtDepth = false
        while head < queue.count, nodes.count < maxNodes, ContinuousClock.now < deadline {
            let (element, parent, depth) = queue[head]
            head += 1
            AXUIElementSetMessagingTimeout(element, timeout)
            let index = nodes.count
            nodes.append(node(element, &readsOK))
            childIndices.append([])
            childIndices[parent].append(index)
            let children = elements(element, kAXChildrenAttribute, &readsOK)
            if depth < maxDepth {
                queue += children.map { ($0, index, depth + 1) }
            } else if !children.isEmpty {
                cutAtDepth = true
            }
        }
        // Children always have larger indices than their parent, so build bottom-up.
        for index in nodes.indices.reversed() {
            nodes[index].children = childIndices[index].map { nodes[$0] }
        }
        return (nodes[0], readsOK && head == queue.count && !cutAtDepth)
    }

    private static func elements(_ element: AXUIElement, _ attribute: String, _ readsOK: inout Bool) -> [AXUIElement] {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        if ![.success, .noValue, .attributeUnsupported].contains(error) { readsOK = false }
        guard error == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    private static func node(_ element: AXUIElement, _ readsOK: inout Bool) -> AXNodeSnapshot {
        var raw: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &raw)
        if ![.success, .noValue, .attributeUnsupported].contains(error) { readsOK = false }
        guard error == .success,
              let values = raw as? [AnyObject], values.count == attributes.count else { return AXNodeSnapshot() }
        let strings = values.map { $0 as? String }
        var frame: CGRect?
        var origin = CGPoint.zero, size = CGSize.zero
        if axValue(values[6], .cgPoint, &origin), axValue(values[7], .cgSize, &size) {
            frame = CGRect(origin: origin, size: size)
        }
        return AXNodeSnapshot(
            role: strings[0], subrole: strings[1], identifier: strings[2], title: strings[3],
            description: strings[4], value: strings[5], frame: frame)
    }

    private static func axValue<T>(_ object: AnyObject, _ type: AXValueType, _ out: inout T) -> Bool {
        guard CFGetTypeID(object) == AXValueGetTypeID() else { return false }
        let value = object as! AXValue
        return AXValueGetType(value) == type && AXValueGetValue(value, type, &out)
    }
}

/// Reads another participant's share state from a meeting app's Accessibility tree.
public struct ShareAccessibilityReader: ShareReadingSource {
    public let bundleID: String
    public let entry: ShareMarkerCatalog.Entry

    public init(bundleID: String, entry: ShareMarkerCatalog.Entry) {
        self.bundleID = bundleID
        self.entry = entry
    }

    /// `.none` when Alembic is not trusted for Accessibility, the app is not
    /// running, or the walk was cut short (a marker it missed could change the reading).
    public func read() async -> ShareReading {
        guard AccessibilityAuthorization.isTrusted(), let pid = appPID() else { return .none }
        let snapshot = ShareAccessibilitySnapshot.capture(pid: pid, webAccessibility: entry.needsWebAccessibility)
        guard snapshot.complete else { return .none }
        return ShareMarkerCatalog.analyze(root: snapshot.root, pid: pid, entry: entry)
    }

    /// The regular (windowed) app whose bundle ID matches the entry, preferring `bundleID`.
    private func appPID() -> Int32? {
        let apps = NSWorkspace.shared.runningApplications.filter { app in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier?.lowercased() else { return false }
            return entry.appBundlePrefixes.contains { prefix in
                let p = prefix.lowercased()
                return id == p || id.hasPrefix(p + ".")
            }
        }
        let app = apps.first { $0.bundleIdentifier == bundleID } ?? apps.first
        return app?.processIdentifier
    }
}
