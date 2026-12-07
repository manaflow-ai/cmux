import Foundation

/// The workspaces one ``SidebarRowFeed/recording(_:)`` named: its rows and its listings.
struct RecordedNames {
    var rows: [WorkspaceID] = []
    var listings: [WorkspaceID] = []
}

/// One machine's sections, mapped once and reused by later passes (`RemoteSectionCache`, hang-watch 0f505ea121): what
/// they named, and naming it again so `fill` keeps those rows and listings.
extension SidebarRowFeed {
    /// What a pass named for one machine's sections: its rows (each entry and the revision the sections hold) and its
    /// listings (each answer the sections reflect). ``renew(_:)`` names them again for a later pass that reuses them.
    public struct Renewal {
        fileprivate var rows: [(id: WorkspaceID, entry: ObjectIdentifier, revision: UInt64)] = []
        fileprivate var listings: [(id: WorkspaceID, value: Bool)] = []
        public init() {}
    }

    /// Maps the remote machines' stale sections before the rows pass, outside its tracking (``RemoteSectionCache/refresh(feed:)``).
    /// `passTracked`: whether the pass after it runs tracked (`SidebarSameTurn.observe`'s `prepare`).
    public func refreshRemoteSections(passTracked: Bool = true) { remoteSections.refresh(feed: self, passTracked: passTracked) }

    /// The structural pass's number: moves with every ``beginPass(inputs:)``.
    public var passNumber: UInt64 { pass }

    /// Whether this pass's by-value inputs differ from the last pass's (true from `beginPass` to the next `fill`):
    /// sections mapped with the old inputs must map again.
    public var passInputsChanged: Bool { inputsChanged }

    /// The structural pass observes the listing flips here, once, apart from any machine's sections.
    public func observeListingFlips() { _ = listingFlips.epoch }

    /// Runs `body` (one machine's sections, under that machine's own observation) and returns what it named. The
    /// listing flips are not read inside: a flip of one workspace must not make every machine's sections stale (the
    /// pass reads them, ``observeListingFlips()``).
    public func recording<T>(_ body: () -> T) -> (T, Renewal) {
        let outer = recorded
        recorded = RecordedNames()
        let value = body()
        let names = recorded ?? RecordedNames()
        recorded = outer
        recorded?.rows += names.rows
        recorded?.listings += names.listings
        var renewal = Renewal()
        renewal.rows = names.rows.compactMap { id in entries[id].map { (id, ObjectIdentifier($0), $0.namedRevision) } }
        renewal.listings = names.listings.compactMap { id in listings[id].map { (id, $0.value) } }
        return (value, renewal)
    }

    /// Names again, for this pass, the rows and listings `renewal` recorded, so `fill` keeps them and patches each
    /// row mapped since the sections were made. False, and nothing named, when the sections no longer hold: a row
    /// the feed forgot (or made again), or a listing that went stale or whose answer flipped. The caller maps them again.
    public func renew(_ renewal: Renewal) -> Bool {
        for listing in renewal.listings {
            guard let held = listings[listing.id] ?? parkedListings[listing.id], !held.stale, held.value == listing.value else { return false }
        }
        for row in renewal.rows {
            guard let entry = entries[row.id] ?? parkedEntries[row.id], ObjectIdentifier(entry) == row.entry, !entry.unmapped else { return false }
        }
        for listing in renewal.listings {
            (listings[listing.id] ?? unparkedListing(listing.id))?.pass = pass
        }
        for row in renewal.rows {
            guard let entry = entries[row.id] ?? unparkedEntry(row.id) else { continue }
            named.append(row.id)
            entry.pass = pass
            entry.namedRevision = row.revision
        }
        recorded?.rows += renewal.rows.map(\.id)
        recorded?.listings += renewal.listings.map(\.id)
        return true
    }
}
