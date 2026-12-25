public import Foundation
import CmuxNextCompat
import CCmuxPaletteRankerFFI

/// Errors raised while loading or invoking the shared palette ranker.
public enum PaletteRankerBridgeError: Error, LocalizedError, Sendable {
    /// The Rust ranker could not allocate its handle.
    case runtimeUnavailable
    /// The shared ranker refused a request.
    case runtimeFailed(String)
    /// The ranker returned a value that is not a ranked-section payload.
    case invalidResult

    public var errorDescription: String? {
        switch self {
        case .runtimeUnavailable:
            "the shared palette ranker could not be created"
        case .runtimeFailed(let message):
            "the shared palette ranker failed: \(message)"
        case .invalidResult:
            "the shared palette ranker returned an invalid result"
        }
    }
}

/// Thin native caller of the shared Rust ranker (cmux-tui/crates/cmux-palette-ranker, linked
/// through CCmuxAppFFI).
///
/// A bridge owns one ranker handle and is safe to use from the actor that owns it. The palette
/// keeps ranking inputs and rendering in Swift; scoring, frecency and tie-breaking live in Rust.
public final class PaletteRankerBridge {
    // crash-allow: the handle is serialized by each owning actor or Mutex-protected ranker.
    nonisolated(unsafe) private let handle: OpaquePointer
    /// The index version whose entries the ranker holds: a keystroke on the same index sends only
    /// the query, not 2,000 entries to encode and parse again.
    // crash-allow: serialized with `handle` by the owning actor.
    nonisolated(unsafe) private var installedVersion: Int?
    /// The ``FrecencyStore/revision`` whose history the ranker holds: a keystroke names it and does
    /// not send (and the ranker does not parse) the whole history again.
    // crash-allow: serialized with `handle` by the owning actor.
    nonisolated(unsafe) private var installedHistoryRevision: Int64?

    /// Creates a bridge with its own ranker handle.
    nonisolated public init() throws {
        guard let handle = cmux_palette_ranker_new() else { throw PaletteRankerBridgeError.runtimeUnavailable }
        self.handle = handle
    }

    nonisolated deinit {
        cmux_palette_ranker_free(handle)
    }

    /// Ranks a palette index through the shared ranker.
    nonisolated public func rank(
        index: PaletteSearchIndex,
        version: Int? = nil,
        query: String,
        sectionOrders: [Int],
        frecency: FrecencyStore,
        now: Date,
        showsRecent: Bool,
        keepsSectionOrder: Bool = false,
        ranksPrefixFirst: Bool = false,
        recentLimit: Int = 5,
        rowLimit: Int = 400,
        highlightLimit: Int = 60,
        settings: PaletteRankSettings = PaletteRankSettings(),
        sendsHistory: Bool = false,
        sectionNames: [[String]]? = nil
    ) throws -> [PaletteRankedSection] {
        if let version, version != installedVersion { try install(index.entries, version: version) }
        let history = sendsHistory ? nil : try installHistory(frecency)
        return try invoke(PaletteRankerBridgeRequest(
            operation: "rank",
            entries: version == nil ? index.entries.map(PaletteRankerBridgeEntry.init) : nil,
            version: version,
            query: query,
            sectionOrders: sectionOrders,
            frecency: history == nil ? PaletteRankerBridgeFrecency(frecency, query: query) : nil,
            historyRevision: history,
            now: now.timeIntervalSinceReferenceDate,
            showsRecent: showsRecent,
            keepsSectionOrder: keepsSectionOrder,
            ranksPrefixFirst: ranksPrefixFirst,
            recentLimit: recentLimit,
            aliases: settings.aliases.isEmpty ? nil : settings.aliases,
            pins: nil,
            pinnedSectionIndex: nil,
            rowLimit: rowLimit,
            highlightLimit: highlightLimit,
            sectionNames: sectionNames
        ))
    }

    /// Ranks an empty palette query through the shared ranker.
    ///
    /// - Parameter version: The snapshot identifier of `entries`. With one, the entries go to the
    ///   ranker once per version (`cmux_palette_ranker_install`), shared with the typed queries of the
    ///   same snapshot; without one, every call sends them all.
    nonisolated public func rankEmpty(
        entries: [PaletteSearchEntry],
        version: Int? = nil,
        sectionOrders: [Int],
        frecency: FrecencyStore,
        now: Date,
        showsRecent: Bool,
        recentLimit: Int = 5,
        settings: PaletteRankSettings = PaletteRankSettings(),
        pinnedSectionIndex: Int? = nil
    ) throws -> [PaletteRankedSection] {
        if let version, version != installedVersion { try install(entries, version: version) }
        let history = try installHistory(frecency)
        return try invoke(PaletteRankerBridgeRequest(
            operation: "rankEmpty",
            entries: version == nil ? entries.map(PaletteRankerBridgeEntry.init) : nil,
            version: version,
            query: nil,
            sectionOrders: sectionOrders,
            frecency: nil,
            historyRevision: history,
            now: now.timeIntervalSinceReferenceDate,
            showsRecent: showsRecent,
            keepsSectionOrder: false,
            ranksPrefixFirst: false,
            recentLimit: recentLimit,
            aliases: nil,
            pins: settings.pins.isEmpty ? nil : settings.pins,
            pinnedSectionIndex: pinnedSectionIndex,
            rowLimit: 400,
            highlightLimit: 60
        ))
    }

    /// Sends `frecency` to the ranker once per ``FrecencyStore/revision`` (all its learned picks: the
    /// ranker reads the ones each query starts with) and returns the revision a request names.
    nonisolated private func installHistory(_ frecency: FrecencyStore) throws -> Int64 {
        if frecency.revision == installedHistoryRevision { return frecency.revision }
        let data = try JSONCoders.encode(PaletteRankerBridgeFrecency(installing: frecency))
        let code = data.withUnsafeBytes { bytes in
            cmux_palette_ranker_install_history(handle, frecency.revision, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
        guard code == CMUX_PALETTE_RANKER_OK else {
            installedHistoryRevision = nil
            throw PaletteRankerBridgeError.runtimeFailed("the history was refused (\(code))")
        }
        installedHistoryRevision = frecency.revision
        return frecency.revision
    }

    /// Sends `entries` to the ranker once for `version`.
    nonisolated private func install(_ entries: [PaletteSearchEntry], version: Int) throws {
        let data = try JSONCoders.encode(entries.map(PaletteRankerBridgeEntry.init))
        let code = data.withUnsafeBytes { bytes in
            cmux_palette_ranker_install(handle, Int64(version), bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
        guard code == CMUX_PALETTE_RANKER_OK else {
            installedVersion = nil
            throw PaletteRankerBridgeError.runtimeFailed("entries were refused (\(code))")
        }
        installedVersion = version
    }

    /// The search filter in `query` (`in:tabs`, `-in:history`) for a page's `sectionNames`, read by the
    /// shared ranker (cmux-palette-ranker `filter`), for the searches the page runs beside the ranker
    /// (contributed agent chats) so they keep and drop the same sections.
    nonisolated public func filter(query: String, sectionNames: [[String]]) throws -> PaletteQueryFilter {
        let body = try call(PaletteRankerBridgeRequest(
            operation: "filter", entries: nil, version: nil, query: query, sectionOrders: [], frecency: nil,
            historyRevision: nil, now: 0, showsRecent: false, keepsSectionOrder: false, ranksPrefixFirst: false,
            recentLimit: 0, aliases: nil, pins: nil, pinnedSectionIndex: nil, rowLimit: 0, highlightLimit: 0,
            sectionNames: sectionNames))
        do {
            return try JSONCoders.decode(PaletteQueryFilter.self, from: body)
        } catch {
            throw PaletteRankerBridgeError.runtimeFailed("invalid filter JSON: \(error)")
        }
    }

    nonisolated private func invoke(_ request: PaletteRankerBridgeRequest) throws -> [PaletteRankedSection] {
        let body = try call(request)
        do {
            let sections = try JSONCoders.decode([PaletteRankerBridgeSection].self, from: body)
            return sections.map { section in
                PaletteRankedSection(
                    sectionIndex: section.sectionIndex,
                    rows: section.rows.map { row in
                        PaletteRankedRow(index: row.index, score: row.score, highlights: row.highlights)
                    }
                )
            }
        } catch {
            throw PaletteRankerBridgeError.runtimeFailed("invalid result JSON: \(error)")
        }
    }

    /// Sends one request and copies the answer's bytes.
    nonisolated private func call(_ request: PaletteRankerBridgeRequest) throws -> Data {
        let data = try JSONCoders.encode(request)
        var response: UnsafePointer<UInt8>?
        var responseLength = 0
        let code = data.withUnsafeBytes { bytes in
            cmux_palette_ranker_rank(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &response, &responseLength)
        }
        guard let response else { throw PaletteRankerBridgeError.invalidResult }
        // The bytes stay valid until the next call on this handle: copy them now.
        let body = Data(bytes: response, count: responseLength)
        guard code == CMUX_PALETTE_RANKER_OK else {
            throw PaletteRankerBridgeError.runtimeFailed(String(decoding: body, as: UTF8.self))
        }
        return body
    }
}

/// A query's search filter as the shared ranker reads it (cmux-palette-ranker `filter::QueryFilter`).
nonisolated public struct PaletteQueryFilter: Decodable, Sendable, Equatable {
    /// The query without its filter tokens.
    public var rest: String
    /// Section indexes to keep; empty keeps every section not excluded.
    public var include: [Int]
    /// Section indexes to drop.
    public var exclude: [Int]
    /// Whether the query had a filter token.
    public var applied: Bool

    /// Whether rows of section `index` pass.
    public func allows(_ index: Int) -> Bool {
        (include.isEmpty || include.contains(index)) && !exclude.contains(index)
    }
}
