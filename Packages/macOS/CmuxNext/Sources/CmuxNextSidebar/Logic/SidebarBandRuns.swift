import Foundation

// THE BAND IN DOCUMENT ORDER: a band section (Pinned, a custom section) draws its items in a block row and its
// groups as list rows. With one block for all the items, every pinned workspace drew above every pinned group,
// whatever the document said: a pinned workspace dropped after the last pinned group showed up above the groups,
// and a pinned group could not show between two pinned workspaces (Aziz 2026-12-07, "placed after the final pinned
// item"). The band is cut into runs instead: the items that sit between two groups in the document's order, which
// the projection gives as `order` (the ids of the band's top-level items and groups together). Each run draws in
// a block row of its own, at its place among the groups' rows.
//
// The leading run keeps the section's id as its block's key, so a band with no group between its items is one
// block under the key it always had. A run that follows a group is keyed by the section and that group: moving
// an item from one run to another changes no key, so both blocks keep their views and the item slides. Only the
// group it follows being pinned, unpinned or moved gives a run another key.

extension SidebarModel {
    /// The top-level groups each document section lists rows of in this window, by section id: where a band's
    /// items are cut into runs (`SidebarBandRuns.cut`).
    var bandGroups: [String: Set<String>] {
        var groups: [String: Set<String>] = [:]
        for section in sections {
            guard case let .custom(custom) = section.kind else { continue }
            for case let .group(group) in section.nodes where group.parent == nil {
                groups[custom.id, default: []].insert(group.id.rawValue)
            }
        }
        return groups
    }

    /// Each band section's items and groups in document order, by section id (`SidebarDocProjection.bandOrder`).
    var bandOrders: [String: [String]] { docDrag?.document?.shown?.bandOrder ?? [:] }
}

/// One band section's items, cut into the runs between its groups.
nonisolated struct SidebarBandRuns: Hashable, Sendable {
    /// The items of one block row.
    struct Run: Hashable, Sendable {
        /// The block's key (`SidebarRowKey.block`).
        var key: String
        /// The group whose rows this run draws under; nil for the run that leads the section.
        var after: String?
        var items: [String]
    }

    /// The document section.
    var section: String
    /// The leading run first (it is there when it holds nothing too: the section's header and its drop zone are
    /// its block's), then each run that holds an item, in the document's order.
    var runs: [Run]
    /// The section's rows in the document's order: the items its blocks draw and its groups that list rows here.
    var sequence: [String]

    private static let separator = "|after:"

    /// The key of the block that draws `section`'s run under `group` (nil: the leading run).
    static func key(section: String, after group: String?) -> String {
        group.map { section + separator + $0 } ?? section
    }

    /// The document section a block's key names.
    static func section(ofKey key: String) -> String {
        key.range(of: separator).map { String(key[..<$0.lowerBound]) } ?? key
    }

    /// The group a block's key says its run follows; nil for a leading run.
    static func group(ofKey key: String) -> String? {
        key.range(of: separator).map { String(key[$0.upperBound...]) }
    }

    /// `items` (the section's items as its block draws them, in order) cut where one of `groups` (the section's
    /// top-level groups that list rows here) sits between two of them in `order`.
    ///
    /// An item `order` does not name (one the client places, a pending add) stays with the item before it. A
    /// group that lists no rows here (another window's, another space's) cuts nothing: the items around it are
    /// one run. No `order` (a projection made before the field): one run, as before.
    init(section: String, items: [String], groups: Set<String>, order: [String]) {
        self.section = section
        let shown = Set(items)
        // The group each ordered item follows.
        var follows: [String: String] = [:]
        var last: String?
        var anchors: [String] = []
        for id in order {
            if groups.contains(id) {
                last = id
                anchors.append(id)
            } else if shown.contains(id), let last {
                follows[id] = last
            }
        }
        let ordered = Set(order)
        var byAnchor: [String: [String]] = [:]
        var leading: [String] = []
        var previous: String?
        for id in items {
            let anchor = ordered.contains(id) ? follows[id] : previous
            if let anchor { byAnchor[anchor, default: []].append(id) } else { leading.append(id) }
            previous = anchor
        }
        runs = [Run(key: section, after: nil, items: leading)]
        sequence = leading
        for anchor in anchors {
            sequence.append(anchor)
            guard let items = byAnchor[anchor], !items.isEmpty else { continue }
            runs.append(Run(key: Self.key(section: section, after: anchor), after: anchor, items: items))
            sequence += items
        }
    }

    /// The run that draws `item`.
    func run(of item: String) -> Run? {
        runs.first { $0.items.contains(item) }
    }

    // A RUN IN LINES: a dragged group's places are the gaps between the list's top-level blocks, and a run of pinned
    // workspaces is one block, so a group had no place between two of them (user 2026-12-07: "reorder the pinned
    // rows amongst each other in any way i want"). While a group is dragged the list cuts each run of item rows
    // into lines: the run's first item keeps the run's block, and every later item draws alone in a block of its
    // own right under it (`SidebarListBlocks.lined`).
    private static let linePrefix = "line:"

    /// The key of the block that draws `item` of `section` alone. It follows the key's form for a run after a
    /// group, with a name no group has: the layout places such a run under the run before it.
    static func lineKey(section: String, item: String) -> String {
        key(section: section, after: linePrefix + item)
    }

    /// Whether `key` is a line's (``lineKey(section:item:)``).
    static func isLine(_ key: String) -> Bool {
        group(ofKey: key)?.hasPrefix(linePrefix) == true
    }

    /// These runs with each run of two items or more cut into lines: the first item in the run's own block, each
    /// later one alone under its own key, in order. The section's sequence stays.
    var lined: SidebarBandRuns {
        var cut = self
        cut.runs = runs.flatMap { run -> [Run] in
            guard run.items.count > 1, !Self.isLine(run.key) else { return [run] }
            let lines = run.items.dropFirst().map { item in
                Run(key: Self.lineKey(section: section, item: item), after: Self.linePrefix + item, items: [item])
            }
            return [Run(key: run.key, after: run.after, items: [run.items[0]])] + lines
        }
        return cut
    }

    /// The keys of the runs after the leading one, in order (`SidebarLayoutOptions.blockRuns`).
    var laterKeys: [String] { runs.dropFirst().map(\.key) }

    /// `shown` (the document sections the list draws) as the list's block entries, by block key: one per section,
    /// and for a band whose groups sit between its items one per run, each the section with that run's items.
    /// `orders`: each band's items and groups in document order (`SidebarDocProjection.bandOrder`); `groups`: the
    /// top-level groups that list rows here, by section. `bands` holds only the sections cut into more than one
    /// run: a band with no group between its items is the one entry under its own id it always was.
    static func cut(_ shown: [LayoutSection], orders: [String: [String]], groups: [String: Set<String>])
        -> (sections: [String: LayoutSection], bands: [String: SidebarBandRuns]) {
        var sections: [String: LayoutSection] = [:], bands: [String: SidebarBandRuns] = [:]
        for section in shown {
            let id = section.id.rawValue
            guard sections[id] == nil else { continue }
            sections[id] = section
            guard section.content == .items, let order = orders[id], let listed = groups[id], !listed.isEmpty else { continue }
            let band = SidebarBandRuns(section: id, items: section.items.map(\.id.rawValue), groups: listed, order: order)
            guard band.runs.count > 1 else { continue }
            let items = Dictionary(section.items.map { ($0.id.rawValue, $0) }, uniquingKeysWith: { first, _ in first })
            for run in band.runs {
                var part = section
                part.items = run.items.compactMap { items[$0] }
                // The section's header is the leading run's.
                if run.after != nil { part.showsTitle = false }
                sections[run.key] = part
            }
            bands[id] = band
        }
        return (sections, bands)
    }
}
