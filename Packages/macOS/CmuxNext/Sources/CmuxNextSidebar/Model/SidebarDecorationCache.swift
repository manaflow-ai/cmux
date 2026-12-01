public import CmuxNextDesign

/// Each row's decorated copy (`cmux.sidebar.rows/1`), kept across structural passes (RFD 0226 section 5, item 3).
/// A pass used to re-decorate every listed row whenever any decoration existed: O(N) `decorated(by:)` calls per pass.
/// Here a row whose input is unchanged reuses its copy while the decorations version holds; a new version re-decorates
/// only the rows whose id or `title:` key is among the entries that changed. The output equals
/// `SidebarSection.decorated(_:_:)` for the same input (SidebarDecorationCacheCostTests checks it as the oracle).
public final class SidebarDecorationCache {
    private struct Entry {
        var input: SidebarWorkspace
        var output: SidebarWorkspace
    }

    private var entries: [WorkspaceID: Entry] = [:]
    private var version: Int?
    private var decorations: [String: SidebarRowDecoration] = [:]
    /// `decorated(by:)` calls made so far: the bench's count of the work a pass did.
    public private(set) var decorateCalls = 0

    public init() {}

    /// `sections` with each workspace row decorated by `decorations`, whose version is `version` (the service bumps it
    /// on each change, so equal versions mean equal decorations).
    public func decorated(_ sections: [SidebarSection], _ decorations: [String: SidebarRowDecoration], version: Int) -> [SidebarSection] {
        guard !decorations.isEmpty else {
            entries = [:]
            self.version = version
            self.decorations = [:]
            return sections
        }
        // Nil: every row is current unless its input changed. A set: the keys whose entry changed since the last pass.
        let changed: Set<String>?
        let redoAll: Bool
        if self.version == version {
            changed = nil
            redoAll = false
        } else if self.decorations.isEmpty {
            changed = nil
            redoAll = true
        } else {
            changed = Self.changedKeys(self.decorations, decorations)
            redoAll = false
        }
        self.version = version
        self.decorations = decorations
        var next: [WorkspaceID: Entry] = [:]
        next.reserveCapacity(entries.count)
        func row(_ ws: SidebarWorkspace) -> SidebarWorkspace {
            if !redoAll, let entry = entries[ws.id] ?? next[ws.id], entry.input == ws,
               !(changed.map { $0.contains(ws.id.rawValue) || $0.contains("title:" + ws.title) } ?? false) {
                next[ws.id] = entry
                return entry.output
            }
            decorateCalls += 1
            let output = ws.decorated(by: decorations)
            next[ws.id] = Entry(input: ws, output: output)
            return output
        }
        let result = sections.map { section in
            var section = section
            section.nodes = section.nodes.map { node in
                switch node {
                case let .workspace(ws): .workspace(row(ws))
                case let .group(group):
                    .group({ var group = group; group.workspaces = group.workspaces.map(row); return group }())
                case .item: node
                }
            }
            return section
        }
        entries = next
        return result
    }

    /// The keys present in either map whose entry differs: O(old + new entries), never O(rows).
    static func changedKeys(_ old: [String: SidebarRowDecoration], _ new: [String: SidebarRowDecoration]) -> Set<String> {
        var keys = Set<String>()
        for (key, value) in new where old[key] != value { keys.insert(key) }
        for key in old.keys where new[key] == nil { keys.insert(key) }
        return keys
    }
}
