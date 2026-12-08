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
        for anchor in anchors {
            guard let items = byAnchor[anchor], !items.isEmpty else { continue }
            runs.append(Run(key: Self.key(section: section, after: anchor), after: anchor, items: items))
        }
    }

    /// The run that draws `item`.
    func run(of item: String) -> Run? {
        runs.first { $0.items.contains(item) }
    }
}
