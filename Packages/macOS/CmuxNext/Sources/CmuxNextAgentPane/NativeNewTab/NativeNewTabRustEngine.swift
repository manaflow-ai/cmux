internal import CCmuxHomeFFI
internal import CmuxNextCompat
import Foundation

/// Swift FFI bridge to Rust's `cmux-home-rules::newtab` search, filtering, ranking, and intent engine
/// (`newtab.install`, `newtab.query`, `newtab.rank`, `newtab.drop`).
///
/// The snapshot is normalized and indexed once in Rust via `newtab.install`. Each keystroke then sends
/// only `{ session, query, kind, limit, emptyLimit }` (~60 bytes) via `newtab.query` and maps the compact
/// `RowRef` indices back to ``NativeNewTabRow`` values, keeping Swift a thin presentation layer.
///
/// If the linked `CCmuxAppFFI` binary does not yet include the `newtab.*` ops (`CMUX_HOME_ERR_UNKNOWN_OP`),
/// the engine falls back cleanly to ``NativeNewTabRanker`` so package tests against an older pin stay green.
@MainActor
final class NativeNewTabRustEngine {
    struct QueryResult: Equatable {
        var rows: [NativeNewTabRow]
        var resolvedKind: AgentPaneTabKind
    }

    private struct SnapshotKey: Equatable {
        var omnibar: AgentPaneOmnibar
        var sources: NativeNewTabSources
    }

    private struct SnapshotRefs {
        var tabs: [AgentPaneOmnibar.Tab]
        var workspaces: [AgentPaneOmnibar.Workspace]
        var history: [AgentPaneOmnibar.Page]
        var bookmarks: [AgentPaneOmnibar.Page]
        var actions: [AgentPaneOmnibar.Action]
        var chats: [AgentPaneDeviceChat]
    }

    /// Releases the Rust session handle deterministically when dropped, even from nonisolated `deinit`.
    private final class SessionHandle: Sendable {
        private let state = Mutex<UInt64?>(nil)

        var id: UInt64? {
            get { state.withLock { $0 } }
            set { state.withLock { $0 = newValue } }
        }

        func clear() {
            let previous = state.withLock { id -> UInt64? in
                defer { id = nil }
                return id
            }
            if let previous { Self.drop(previous) }
        }

        deinit {
            if let previous = state.withLock({ $0 }) { Self.drop(previous) }
        }

        private nonisolated static func drop(_ session: UInt64) {
            let body = Data("{\"session\":\(session)}".utf8)
            var out = CmuxHomeBytes(ptr: nil, len: 0)
            _ = "newtab.drop".withCString { opPointer in
                body.withUnsafeBytes { raw in
                    cmux_home_call(opPointer, raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count, &out)
                }
            }
            cmux_home_bytes_free(out)
        }
    }

    private nonisolated struct InstallPayload: Encodable {
        struct Tab: Encodable {
            var id: String
            var title: String
            var detail: String?
            var workspace: String?
        }
        struct Workspace: Encodable {
            var id: String
            var name: String
            var detail: String?
        }
        struct Page: Encodable {
            var url: String
            var title: String
        }
        struct Action: Encodable {
            var id: String
            var title: String
            var keywords: [String]
        }
        struct Chat: Encodable {
            var key: String
            var title: String
            var updatedAt: Double
        }
        struct Agent: Encodable {
            var id: String
            var name: String
        }

        var tabs: [Tab]
        var workspaces: [Workspace]
        var history: [Page]
        var bookmarks: [Page]
        var actions: [Action]
        var chats: [Chat]
        var folders: [String]
        var agents: [Agent]
        var defaultAgent: String?
        var home: String?
        var uses: [String: Double]

        init(omnibar: AgentPaneOmnibar, sources: NativeNewTabSources) {
            self.tabs = omnibar.tabs.map { Tab(id: $0.id, title: $0.title, detail: $0.detail, workspace: $0.workspace) }
            self.workspaces = omnibar.workspaces.map { Workspace(id: $0.id, name: $0.name, detail: $0.detail) }
            self.history = omnibar.history.map { Page(url: $0.url, title: $0.title ?? "") }
            self.bookmarks = omnibar.bookmarks.map { Page(url: $0.url, title: $0.title ?? "") }
            self.actions = omnibar.actions.map { Action(id: $0.id, title: $0.title, keywords: $0.keywords) }
            self.chats = sources.chats.map {
                Chat(key: $0.key, title: $0.title ?? "", updatedAt: ($0.updatedAt.timeIntervalSince1970 * 1000).rounded())
            }
            self.folders = sources.folders
            self.agents = sources.agents.map { Agent(id: $0.id, name: $0.name) }
            self.defaultAgent = sources.defaultAgent
            self.home = sources.home
            self.uses = omnibar.uses
        }
    }

    private nonisolated struct InstallReply: Decodable {
        var session: UInt64
    }

    private nonisolated struct QueryPayload: Encodable {
        var session: UInt64
        var query: String
        var kind: String
        var limit: Int
        var emptyLimit: Int
    }

    private nonisolated struct QueryReply: Decodable {
        struct RowRef: Decodable {
            var kind: String
            var text: String?
            var index: Int?
            var harness: String?
            var agent: String?
            var folder: String?
        }
        var rows: [RowRef]
        var resolvedKind: String
    }

    private let sessionHandle = SessionHandle()
    private var installedKey: SnapshotKey?
    private var snapshotRefs: SnapshotRefs?
    private var rustUnavailable = false
    private let fallbackRanker: NativeNewTabRanker

    init(fallbackRanker: NativeNewTabRanker = NativeNewTabRanker()) {
        self.fallbackRanker = fallbackRanker
    }

    /// Frees any active indexed snapshot in Rust (called when the overlay closes or the model resets).
    func dropSession() {
        sessionHandle.clear()
        installedKey = nil
        snapshotRefs = nil
    }

    /// Queries the Rust engine for `text` and `kind` against `(omnibar, sources)`.
    /// Re-installs the Rust index only when `(omnibar, sources)` changes.
    func query(
        text: String,
        kind: AgentPaneTabKind,
        omnibar: AgentPaneOmnibar,
        sources: NativeNewTabSources,
        limit: Int? = nil,
        emptyLimit: Int? = nil,
        rust: Bool = true
    ) -> QueryResult {
        let effectiveLimit = limit ?? fallbackRanker.limit
        let effectiveEmptyLimit = emptyLimit ?? fallbackRanker.emptyLimit
        if rustUnavailable || !rust {
            return fallbackQuery(text: text, kind: kind, omnibar: omnibar, sources: sources,
                                 limit: effectiveLimit, emptyLimit: effectiveEmptyLimit)
        }

        let key = SnapshotKey(omnibar: omnibar, sources: sources)
        let installedFresh: Bool
        if installedKey != key || sessionHandle.id == nil {
            guard install(key: key) else {
                return fallbackQuery(text: text, kind: kind, omnibar: omnibar, sources: sources,
                                     limit: effectiveLimit, emptyLimit: effectiveEmptyLimit)
            }
            installedFresh = true
        } else {
            installedFresh = false
        }

        guard let session = sessionHandle.id, let refs = snapshotRefs else {
            return fallbackQuery(text: text, kind: kind, omnibar: omnibar, sources: sources,
                                 limit: effectiveLimit, emptyLimit: effectiveEmptyLimit)
        }

        switch runQuery(session: session, text: text, kind: kind, limit: effectiveLimit, emptyLimit: effectiveEmptyLimit) {
        case .ok(let reply):
            return Self.materialize(reply, refs: refs)
        case .invalid where !installedFresh:
            // FIFO-evicted session: re-install once and retry.
            if install(key: key), let fresh = sessionHandle.id, let freshRefs = snapshotRefs,
               case .ok(let reply) = runQuery(session: fresh, text: text, kind: kind, limit: effectiveLimit, emptyLimit: effectiveEmptyLimit) {
                return Self.materialize(reply, refs: freshRefs)
            }
            return fallbackQuery(text: text, kind: kind, omnibar: omnibar, sources: sources,
                                 limit: effectiveLimit, emptyLimit: effectiveEmptyLimit)
        case .unknownOp:
            rustUnavailable = true
            dropSession()
            return fallbackQuery(text: text, kind: kind, omnibar: omnibar, sources: sources,
                                 limit: effectiveLimit, emptyLimit: effectiveEmptyLimit)
        case .invalid, .error:
            return fallbackQuery(text: text, kind: kind, omnibar: omnibar, sources: sources,
                                 limit: effectiveLimit, emptyLimit: effectiveEmptyLimit)
        }
    }

    // MARK: - Rust FFI calls

    private func install(key: SnapshotKey) -> Bool {
        sessionHandle.clear()
        let payload = InstallPayload(omnibar: key.omnibar, sources: key.sources)
        guard let encoded = try? JSONEncoder().encode(payload) else { return false }
        let (status, data) = Self.callFFI("newtab.install", body: encoded)
        if status == CMUX_HOME_ERR_UNKNOWN_OP {
            rustUnavailable = true
            return false
        }
        guard status == CMUX_HOME_OK,
              let reply = try? JSONDecoder().decode(InstallReply.self, from: data) else {
            return false
        }
        sessionHandle.id = reply.session
        installedKey = key
        snapshotRefs = SnapshotRefs(
            tabs: key.omnibar.tabs,
            workspaces: key.omnibar.workspaces,
            history: key.omnibar.history,
            bookmarks: key.omnibar.bookmarks,
            actions: key.omnibar.actions,
            chats: key.sources.chats
        )
        return true
    }

    private enum QueryOutcome {
        case ok(QueryReply)
        case invalid
        case unknownOp
        case error
    }

    private func runQuery(
        session: UInt64,
        text: String,
        kind: AgentPaneTabKind,
        limit: Int,
        emptyLimit: Int
    ) -> QueryOutcome {
        let request = QueryPayload(session: session, query: text, kind: kind.rawValue, limit: limit, emptyLimit: emptyLimit)
        guard let encoded = try? JSONEncoder().encode(request) else { return .error }
        let (status, data) = Self.callFFI("newtab.query", body: encoded)
        switch status {
        case CMUX_HOME_OK:
            guard let reply = try? JSONDecoder().decode(QueryReply.self, from: data) else { return .error }
            return .ok(reply)
        case CMUX_HOME_ERR_UNKNOWN_OP:
            return .unknownOp
        case CMUX_HOME_ERR_INVALID:
            return .invalid
        default:
            return .error
        }
    }

    private nonisolated static func callFFI(_ op: String, body: Data) -> (Int32, Data) {
        var out = CmuxHomeBytes(ptr: nil, len: 0)
        let status: Int32 = bridgeCall("home." + op) {
            op.withCString { opPointer in
                body.withUnsafeBytes { raw in
                    cmux_home_call(opPointer, raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count, &out)
                }
            }
        }
        BridgeByteMeter.record(op, sent: body.count, received: out.len)
        defer { cmux_home_bytes_free(out) }
        guard status == CMUX_HOME_OK, let ptr = out.ptr, out.len > 0 else {
            return (status, Data())
        }
        return (status, Data(bytes: ptr, count: out.len))
    }

    private static func materialize(_ reply: QueryReply, refs: SnapshotRefs) -> QueryResult {
        var rows: [NativeNewTabRow] = []
        rows.reserveCapacity(reply.rows.count)
        for item in reply.rows {
            switch item.kind {
            case "ask":
                if let text = item.text { rows.append(.ask(text)) }
            case "run":
                if let text = item.text { rows.append(.run(text)) }
            case "open":
                if let text = item.text { rows.append(.open(text)) }
            case "tab":
                if let idx = item.index, refs.tabs.indices.contains(idx) { rows.append(.tab(refs.tabs[idx])) }
            case "workspace":
                if let idx = item.index, refs.workspaces.indices.contains(idx) { rows.append(.workspace(refs.workspaces[idx])) }
            case "page":
                if let idx = item.index, refs.history.indices.contains(idx) { rows.append(.page(refs.history[idx])) }
            case "bookmark":
                if let idx = item.index, refs.bookmarks.indices.contains(idx) { rows.append(.bookmark(refs.bookmarks[idx])) }
            case "action":
                if let idx = item.index, refs.actions.indices.contains(idx) { rows.append(.action(refs.actions[idx])) }
            case "chat":
                if let idx = item.index, refs.chats.indices.contains(idx) { rows.append(.chat(refs.chats[idx])) }
            case "start":
                if let harness = item.harness, let agent = item.agent, let folder = item.folder {
                    rows.append(.start(NativeNewTabStart(harness: harness, agent: agent, folder: folder)))
                }
            default:
                break
            }
        }
        let resolved = AgentPaneTabKind(rawValue: reply.resolvedKind) ?? .agent
        return QueryResult(rows: rows, resolvedKind: resolved)
    }

    private func fallbackQuery(
        text: String,
        kind: AgentPaneTabKind,
        omnibar: AgentPaneOmnibar,
        sources: NativeNewTabSources,
        limit: Int,
        emptyLimit: Int
    ) -> QueryResult {
        var ranker = fallbackRanker
        ranker.limit = limit
        ranker.emptyLimit = emptyLimit
        let rows = ranker.rows(for: text, kind: kind, omnibar: omnibar, sources: sources)
        return QueryResult(rows: rows, resolvedKind: kind)
    }
}
