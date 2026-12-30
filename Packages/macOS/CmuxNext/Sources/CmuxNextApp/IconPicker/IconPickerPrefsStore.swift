import CmuxNextCompat; import CmuxNextDaemon; import CmuxNextSettings; import Foundation

/// The page's JSON (CmuxNextSettings) and the daemon's wire JSON (CmuxNextDaemon) are two types.
private typealias PageJSON = CmuxNextSettings.JSONValue
private typealias WireJSON = CmuxNextDaemon.JSONValue

/// The icon picker's recents and skin tone (coordinator D3): one document in
/// the home session's personal projection `icon-picker.prefs`, so every
/// window and every client of the account share it. The page validates the
/// shape (recents.ts decodePrefs); this store keeps it, loads it on connect
/// and merges on a revision conflict (``IconPickerPrefs/merge(_:_:)``).
@MainActor
final class IconPickerPrefsStore {
    nonisolated static let subject = "icon-picker.prefs"
    nonisolated static let schemaVersion: UInt32 = 1

    /// Nil in tests: the document then lives in memory only.
    private weak var services: AppServices?
    private(set) var document: CmuxNextSettings.JSONValue = .null
    private var revision: UInt64?; private var loaded = false
    init(services: AppServices?) { self.services = services }

    /// Loads the document once (the first picker open); later opens use the copy in memory.
    func load() {
        guard !loaded, let services else { return }
        loaded = true
        services.daemon.send("icon-picker-prefs-load") { [weak self] connection in
            let stored = try await connection.frontendProjection(subject: Self.subject)
            let revision = stored.projectionRevision
            let theirs: PageJSON? = stored.schemaVersion == Self.schemaVersion ? Self.page(stored.projection) : nil
            await MainActor.run {
                guard let self else { return }
                self.revision = revision
                if let theirs, theirs != .null { self.document = IconPickerPrefs.merge(theirs, self.document) }
            }
        }
    }

    func save(_ next: CmuxNextSettings.JSONValue) {
        document = next
        let revision = revision
        guard let services, let wire = Self.wire(next) else { return }
        services.daemon.send("icon-picker-prefs-save") { [weak self] connection in
            do {
                let stored = try await connection.putFrontendProjection(subject: Self.subject, schemaVersion: Self.schemaVersion,
                                                                        projection: wire, expectedRevision: revision)
                await MainActor.run { self?.revision = stored.projectionRevision }
            } catch DaemonError.command(_, let message, _, _, _) where message.contains("revision conflict") {
                let current = try await connection.frontendProjection(subject: Self.subject)
                let merged = IconPickerPrefs.merge(Self.page(current.projection) ?? .null, next)
                guard let mergedWire = Self.wire(merged) else { return }
                let stored = try await connection.putFrontendProjection(subject: Self.subject, schemaVersion: Self.schemaVersion,
                                                                        projection: mergedWire, expectedRevision: current.projectionRevision)
                await MainActor.run {
                    self?.document = merged
                    self?.revision = stored.projectionRevision
                }
            }
        }
    }
}

extension IconPickerPrefsStore {
    nonisolated static func wire(_ value: CmuxNextSettings.JSONValue) -> CmuxNextDaemon.JSONValue? {
        switch value { case .array, .object: convertToWire(value); default: nil }
    }
    nonisolated static func page(_ value: CmuxNextDaemon.JSONValue) -> CmuxNextSettings.JSONValue? { convertToPage(value) }
    private nonisolated static func convertToWire(_ value: PageJSON) -> WireJSON? {
        switch value {
        case .null: return .null; case .bool(let b): return .bool(b)
        case .number(let n): return n.isFinite ? .number(n) : nil; case .string(let s): return .string(s)
        case .array(let items):
            var out: [WireJSON] = []; out.reserveCapacity(items.count)
            for item in items { guard let c = convertToWire(item) else { return nil }; out.append(c) }; return .array(out)
        case .object(let members):
            var out = [String: WireJSON](minimumCapacity: members.count)
            for (k, v) in members { guard let c = convertToWire(v) else { return nil }; out[k] = c }; return .object(out)
        }
    }
    private nonisolated static func convertToPage(_ value: WireJSON) -> PageJSON? {
        switch value {
        case .null: return .null; case .bool(let b): return .bool(b)
        case .number(let n): return n.isFinite ? .number(n) : nil; case .string(let s): return .string(s)
        case .array(let items):
            var out: [PageJSON] = []; out.reserveCapacity(items.count)
            for item in items { guard let c = convertToPage(item) else { return nil }; out.append(c) }; return .array(out)
        case .object(let members):
            var out = [String: PageJSON](minimumCapacity: members.count)
            for (k, v) in members { guard let c = convertToPage(v) else { return nil }; out[k] = c }; return .object(out)
        }
    }
}

/// The prefs document's merge rule, as plain values (unit tested).
nonisolated enum IconPickerPrefs {
    /// `ours` and `theirs` combined: every recent of both, each with the larger
    /// count and the later use; ours wins the skin tone and the symbol rendering
    /// mode (`symbolMode`, kept when only theirs has it). At most 36 recents
    /// (the page's MAX_RECENTS), most recent first.
    static func merge(_ theirs: CmuxNextSettings.JSONValue, _ ours: CmuxNextSettings.JSONValue) -> CmuxNextSettings.JSONValue {
        let a = theirs["recents"]?.arrayValue ?? [], b = ours["recents"]?.arrayValue ?? []
        var byKey = [String: (count: Double, last: Double)](minimumCapacity: a.count + b.count)
        func ingest(_ list: [CmuxNextSettings.JSONValue]) {
            for entry in list {
                guard case .object(let m) = entry, case .string(let k)? = m["key"], case .number(let c)? = m["count"], case .number(let l)? = m["last"] else { continue }
                if let old = byKey[k] { byKey[k] = (max(old.count, c), max(old.last, l)) } else { byKey[k] = (max(0, c), max(0, l)) }
            }
        }
        ingest(a); ingest(b)
        var top: [(key: String, count: Double, last: Double)] = []
        top.reserveCapacity(min(byKey.count, 36))
        for (k, v) in byKey {
            let item = (key: k, count: v.count, last: v.last)
            if top.count == 36 {
                let w = top[35]
                guard item.last > w.last || (item.last == w.last && item.key < w.key) else { continue }
                top.removeLast()
            }
            var idx = top.count
            while idx > 0, (item.last > top[idx - 1].last || (item.last == top[idx - 1].last && item.key < top[idx - 1].key)) { idx -= 1 }
            top.insert(item, at: idx)
        }
        var recents: [CmuxNextSettings.JSONValue] = []; recents.reserveCapacity(top.count)
        for item in top { recents.append(.object(["key": .string(item.key), "count": .number(item.count), "last": .number(item.last)])) }
        var merged = [String: CmuxNextSettings.JSONValue](minimumCapacity: 3)
        merged["tone"] = ours["tone"] ?? theirs["tone"] ?? .number(0); merged["recents"] = .array(recents)
        if let mode = ours["symbolMode"] ?? theirs["symbolMode"] { merged["symbolMode"] = mode }
        return .object(merged)
    }
}
