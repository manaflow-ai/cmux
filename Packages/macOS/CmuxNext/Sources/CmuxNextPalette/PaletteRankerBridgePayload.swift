import Foundation

nonisolated struct PaletteRankerBridgeEntry: Encodable, Sendable {
    let title: String
    let keywords: [String]
    let subtitle: String?
    let accessory: String?
    let rankBias: Int
    let frecencyKey: String?
    let isEnabled: Bool
    let isVisibleWhenQueryEmpty: Bool
    let queryPrefix: String?
    let hidesWhenTyping: Bool
    let sectionIndex: Int
    let typingSectionIndex: Int?
    let actionID: String?
    let demoted: Bool
    let hasShortcut: Bool
    let keycaps: [String]
    let suggestedRank: Int?
    let suggestedSectionIndex: Int?
    let entersScope: Bool
    let handles: [String]
    let aliases: [String]

    init(_ entry: PaletteSearchEntry) {
        title = entry.title
        keywords = entry.keywords
        subtitle = entry.subtitle
        accessory = entry.accessory
        rankBias = entry.rankBias
        frecencyKey = entry.frecencyKey
        isEnabled = entry.isEnabled
        isVisibleWhenQueryEmpty = entry.isVisibleWhenQueryEmpty
        queryPrefix = entry.queryPrefix
        hidesWhenTyping = entry.hidesWhenTyping
        sectionIndex = entry.sectionIndex
        typingSectionIndex = entry.typingSectionIndex
        actionID = entry.actionID
        demoted = entry.demoted
        hasShortcut = entry.hasShortcut
        keycaps = entry.keycaps
        suggestedRank = entry.suggestedRank
        suggestedSectionIndex = entry.suggestedSectionIndex
        entersScope = entry.entersScope
        handles = entry.handles
        aliases = entry.aliases
    }
}

nonisolated struct PaletteRankerBridgeFrecencyEntry: Encodable {
    let score: Double
    let lastUsed: Double
}

nonisolated struct PaletteRankerBridgeFrecency: Encodable {
    let entries: [String: PaletteRankerBridgeFrecencyEntry]
    let halfLife: Double
    let capacity: Int
    let picks: [PaletteRankerBridgePick]
    let pickHalfLife: Double
    let hidden: [String]

    init(entries: [String: PaletteRankerBridgeFrecencyEntry], halfLife: Double, capacity: Int,
         picks: [PaletteRankerBridgePick], pickHalfLife: Double, hidden: [String]) {
        self.entries = entries
        self.halfLife = halfLife
        self.capacity = capacity
        self.picks = picks
        self.pickHalfLife = pickHalfLife
        self.hidden = hidden
    }

    /// `query` nil sends no learned picks (the empty query); otherwise only the
    /// picks whose start begins the query go (the ranker reads no others), so
    /// a keystroke never carries the whole history.
    init(_ store: FrecencyStore, query: String? = nil) {
        entries = store.entries.mapValues { entry in
            PaletteRankerBridgeFrecencyEntry(score: entry.score, lastUsed: entry.lastUsed.timeIntervalSinceReferenceDate)
        }
        halfLife = store.halfLife
        capacity = store.capacity
        let normalized = query.map(Self.normalized) ?? ""
        picks = store.picks.filter { !normalized.isEmpty && normalized.hasPrefix($0.prefix) }.map { pick in
            PaletteRankerBridgePick(prefix: pick.prefix, key: pick.key, score: pick.score,
                                    lastUsed: pick.lastUsed.timeIntervalSinceReferenceDate, last: pick.isLast)
        }
        pickHalfLife = store.pickHalfLife
        hidden = store.hidden.sorted()
    }

    /// The whole history the ranker holds for a revision: every learned pick, since each query
    /// reads its own starts' picks from it.
    init(installing store: FrecencyStore) {
        entries = store.entries.mapValues { entry in
            PaletteRankerBridgeFrecencyEntry(score: entry.score, lastUsed: entry.lastUsed.timeIntervalSinceReferenceDate)
        }
        halfLife = store.halfLife
        capacity = store.capacity
        picks = store.picks.map { pick in
            PaletteRankerBridgePick(prefix: pick.prefix, key: pick.key, score: pick.score,
                                    lastUsed: pick.lastUsed.timeIntervalSinceReferenceDate, last: pick.isLast)
        }
        pickHalfLife = store.pickHalfLife
        hidden = store.hidden.sorted()
    }

    /// The query as learned picks key it (the daemon's rule, palette_usage.rs
    /// `normalized_query`): white space collapsed, lowercased.
    static func normalized(_ query: String) -> String {
        query.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }
}
