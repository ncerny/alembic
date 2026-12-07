import Foundation

/// A captured Accessibility element and its subtree, with frames in global
/// screen points (top-left origin). Codable so a diagnostic can dump it.
public struct AXNodeSnapshot: Sendable, Equatable, Codable {
    public var role: String?
    public var subrole: String?
    public var identifier: String?
    public var title: String?
    public var description: String?
    public var value: String?
    public var frame: CGRect?
    public var children: [AXNodeSnapshot]

    public init(
        role: String? = nil,
        subrole: String? = nil,
        identifier: String? = nil,
        title: String? = nil,
        description: String? = nil,
        value: String? = nil,
        frame: CGRect? = nil,
        children: [AXNodeSnapshot] = []
    ) {
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.title = title
        self.description = description
        self.value = value
        self.frame = frame
        self.children = children
    }

    /// The first node in depth-first order (this node first) that satisfies `predicate`.
    func firstNode(where predicate: (AXNodeSnapshot) -> Bool) -> AXNodeSnapshot? {
        if predicate(self) { return self }
        for child in children {
            if let hit = child.firstNode(where: predicate) { return hit }
        }
        return nil
    }
}

/// Matches an Accessibility node. Every non-nil field must match; role,
/// subrole and identifier exactly, the `…Contains` fields case-insensitively.
/// A matcher with no fields set matches nothing.
public struct AXNodeMatcher: Sendable, Equatable {
    public var role: String?
    public var subrole: String?
    public var identifier: String?
    public var titleContains: String?
    public var descriptionContains: String?
    public var valueContains: String?

    public init(
        role: String? = nil,
        subrole: String? = nil,
        identifier: String? = nil,
        titleContains: String? = nil,
        descriptionContains: String? = nil,
        valueContains: String? = nil
    ) {
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.titleContains = titleContains
        self.descriptionContains = descriptionContains
        self.valueContains = valueContains
    }

    /// True when every set field matches `node`.
    public func matches(_ node: AXNodeSnapshot) -> Bool {
        let exact: [(String?, String?)] = [(role, node.role), (subrole, node.subrole), (identifier, node.identifier)]
        let contains: [(String?, String?)] = [
            (titleContains, node.title), (descriptionContains, node.description), (valueContains, node.value),
        ]
        guard (exact + contains).contains(where: { $0.0 != nil }) else { return false }
        for (want, have) in exact where want != nil {
            guard want == have else { return false }
        }
        for (want, have) in contains {
            guard let want else { continue }
            guard let have, have.localizedCaseInsensitiveContains(want) else { return false }
        }
        return true
    }
}

/// Per-app Accessibility markers that show whether someone else, or the user,
/// is sharing their screen, and which element holds the shared content.
public enum ShareMarkerCatalog {
    public struct Entry: Sendable, Equatable {
        /// Dot-delimited bundle ID prefixes, matched like `MeetingAppCatalog`.
        public var appBundlePrefixes: [String]
        /// True when the app is a browser that needs web content exposed to Accessibility.
        public var needsWebAccessibility: Bool
        public var otherSharing: [AXNodeMatcher]
        public var selfSharing: [AXNodeMatcher]
        public var surface: AXNodeMatcher?

        public init(
            appBundlePrefixes: [String],
            needsWebAccessibility: Bool,
            otherSharing: [AXNodeMatcher],
            selfSharing: [AXNodeMatcher],
            surface: AXNodeMatcher?
        ) {
            self.appBundlePrefixes = appBundlePrefixes
            self.needsWebAccessibility = needsWebAccessibility
            self.otherSharing = otherSharing
            self.selfSharing = selfSharing
            self.surface = surface
        }
    }

    /// Empty on purpose: an app is supported only once a confirmed entry is
    /// added after live calibration.
    public static let entries: [Entry] = []

    /// The entry for `bundleID` (`B == P` or `B` has prefix `P + "."`, case-insensitive).
    public static func entry(forBundleID bundleID: String) -> Entry? {
        let id = bundleID.lowercased()
        return entries.first { entry in
            entry.appBundlePrefixes.contains { prefix in
                let p = prefix.lowercased()
                return id == p || id.hasPrefix(p + ".")
            }
        }
    }

    /// Reads the share state from an app's Accessibility tree; `root`'s children are its windows.
    public static func analyze(root: AXNodeSnapshot, pid: Int32, entry: Entry) -> ShareReading {
        let isSelf = root.firstNode { node in entry.selfSharing.contains { $0.matches(node) } } != nil
        if isSelf { return .selfSharing }

        let sharingWindows = root.children.filter { window in
            window.firstNode { node in entry.otherSharing.contains { $0.matches(node) } } != nil
        }
        guard sharingWindows.count == 1, let window = sharingWindows.first, let frame = window.frame else {
            return .none
        }
        let surface = entry.surface.flatMap { matcher in window.firstNode(where: matcher.matches)?.frame }
        return .other(ShareTarget(pid: pid, windowFrame: frame, surfaceFrame: surface))
    }
}
