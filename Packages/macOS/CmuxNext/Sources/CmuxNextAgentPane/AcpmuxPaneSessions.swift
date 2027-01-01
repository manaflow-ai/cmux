import Foundation
import CmuxNextCompat

/// The sessions this pane started or shows (b, ad349): `_acpmux/kill`, `permission_respond` and
/// `permission_group_respond` are allowed only for them. A session is the pane's when it came back
/// from the pane's own `session/new`, `acp.session.fork`, `_acpmux/handoff_start`, `_acpmux/btw` or `_acpmux/side_chat` (their replies
/// are read off the main thread), when the user opened it in this pane by a gesture (an attach made
/// with one, a click in the session list), or when the host itself opened the tab on it (restore,
/// a session link). An attach alone adds nothing; attach and watch stay open.
///
/// It also holds what the pane knows of handoffs, for the source rule
/// (``AcpmuxPaneMethods/sourceScoped``): each handoff's source session, read off the daemon's
/// replies, and the handoffs a click let the pane take from a session outside its scope.
public nonisolated final class AcpmuxPaneSessions: Sendable {
    /// The requests whose reply names a session the pane started.
    public static let starting: Set<String> = ["session/new", "chat.fix_from_link", "acp.session.fork", "_acpmux/handoff_start", "_acpmux/btw",
                                               "_acpmux/side_chat"]

    /// O(1) bounded FIFO map with O(1) removal and zero array shifts.
    private struct BoundedFIFO<Value: Sendable>: Sendable {
        private struct Node: Sendable {
            var value: Value
            var prev: String?
            var next: String?
        }

        private var nodes: [String: Node] = [:]
        private var head: String?
        private var tail: String?

        subscript(key: String) -> Value? { nodes[key]?.value }

        var values: [Value] { nodes.values.map(\.value) }

        @discardableResult
        mutating func set(_ value: Value, for key: String, maxEntries: Int) -> String? {
            if var existing = nodes[key] {
                existing.value = value
                nodes[key] = existing
                return nil
            }
            var evicted: String?
            if nodes.count >= maxEntries, let oldest = head {
                evicted = oldest
                remove(oldest)
            }
            let oldTail = tail
            nodes[key] = Node(value: value, prev: oldTail, next: nil)
            if let oldTail {
                nodes[oldTail]?.next = key
            } else {
                head = key
            }
            tail = key
            return evicted
        }

        mutating func remove(_ key: String) {
            guard let removed = nodes.removeValue(forKey: key) else { return }
            if let prev = removed.prev {
                nodes[prev]?.next = removed.next
            } else {
                head = removed.next
            }
            if let next = removed.next {
                nodes[next]?.prev = removed.prev
            } else {
                tail = removed.prev
            }
        }
    }

    private struct State {
        var sessions: Set<String> = []
        /// Raw JSON-RPC ids of the starting requests still waiting for their reply.
        var awaiting: Set<String> = []
        /// handoffId -> its source session, from the daemon's handoff records.
        var handoffSources: [String: String] = [:]
        /// The handoffs a click let the pane take from a session outside its scope.
        var ownedHandoffs: Set<String> = []
        /// Raw ids of the handoff requests still waiting for their record, and whether a click
        /// let the pane take that handoff.
        var awaitingHandoff: [String: Bool] = [:]
        /// sessionId -> the folder the daemon reported for it (bounded; ``observeFolder(_:replyTo:)``).
        var folders = BoundedFIFO<String>()
        /// sessionId -> its folder's canonical form, read off the main thread with the folder
        /// (``canonicalFolder(of:)``); an entry stands for the folder in ``folders`` named with it.
        var canonicalFolders: [String: (folder: String, canonical: String)] = [:]
        /// sessionId -> the agent acpmux reports it runs (bounded; ``observeFolder(_:replyTo:)``).
        var harnesses = BoundedFIFO<String>()
        /// sessionId -> its `session-recap` option value (`default`, `on` or `off`; bounded; ``observeRecap(_:)``).
        var recaps = BoundedFIFO<String>()
        /// Told each harness the daemon reports for a session (``onHarness(_:)``).
        var harnessObserver: (@Sendable (_ session: String, _ harness: String) -> Void)?
    }

    private let state = Mutex(State())
    private let maxCachedSessions: Int

    public init() {
        self.maxCachedSessions = 1024
    }

    init(maxCachedSessions: Int) {
        self.maxCachedSessions = max(1, maxCachedSessions)
    }

    public func add(_ session: String) { state.withLock { _ = $0.sessions.insert(session) } }

    public func contains(_ session: String) -> Bool { state.withLock { $0.sessions.contains(session) } }

    /// Whether `text` names a session of the pane, as a JSON string: a row change of the pane's own
    /// chat is never left out (``AcpmuxPaneSocket/setAsleep(_:)``). A false match only keeps a frame.
    func named(in text: String) -> Bool {
        let sessions = state.withLock { $0.sessions }
        return sessions.contains { !$0.isEmpty && text.utf8Contains("\"\($0)\"") }
    }

    /// The entries of the maps that end with a reply (tests and benches).
    var awaitingCount: (awaiting: Int, handoffs: Int) { state.withLock { ($0.awaiting.count, $0.awaitingHandoff.count) } }

    /// The pane has no session and is starting none: its chat has not begun (no prompt sent).
    public var isUnstarted: Bool { state.withLock { $0.sessions.isEmpty && $0.awaiting.isEmpty } }

    /// The folder (cwd) the daemon reported for `session`, from ``observeFolder(_:replyTo:)``.
    public func folder(of session: String) -> String? { state.withLock { $0.folders[session] } }

    /// ``folder(of:)`` in canonical form (``AcpmuxPathPolicy/canonical(_:)``), read with the folder on the
    /// socket's inbound lane (``observeFolder(_:replyTo:)``); nil when the folder does not exist. Never
    /// touches the disk: the main actor asks for it for every reply link and file open, and its realpath
    /// there waited up to 10.9 s (https://github.com/manaflow-ai/cmux/issues/79960).
    public func canonicalFolder(of session: String) -> String? {
        state.withLock { state in
            guard let folder = state.folders[session], let known = state.canonicalFolders[session], known.folder == folder else { return nil }
            return known.canonical
        }
    }

    /// Records `cwd` as `session`'s folder with its canonical form, read here: off the main thread
    /// (the socket's inbound lane), before the lock is taken.
    func setFolder(_ cwd: String, of session: String) {
        let canonical = AcpmuxPathPolicy.canonical(cwd)
        state.withLock { state in
            if let evicted = state.folders.set(cwd, for: session, maxEntries: maxCachedSessions) {
                state.canonicalFolders.removeValue(forKey: evicted)
            }
            state.canonicalFolders[session] = canonical.map { (cwd, $0) }
        }
    }

    /// Every folder (cwd) the daemon reported for sessions belonging to this pane.
    public func allFolders() -> [String] { state.withLock { $0.folders.values } }

    /// The agent acpmux reports `session` runs (its summary's `harness`, else its `family`), from
    /// ``observeFolder(_:replyTo:)``: what the tab records so its brand mark shows (cx-w4bbw).
    public func harness(of session: String) -> String? { state.withLock { $0.harnesses[session] } }

    /// Calls `observer` (off the main thread) with each session and harness a daemon reply names.
    public func onHarness(_ observer: @escaping @Sendable (_ session: String, _ harness: String) -> Void) {
        state.withLock { $0.harnessObserver = observer }
    }

    /// The replies whose result names a session and its folder: `_acpmux/attach`
    /// (`result.session.{sessionId, cwd}`) and `session/new` (`result.sessionId`,
    /// `result._meta.acpmux.cwd`). Read only from those fixed places, never from content.
    static let folderReplies: Set<String> = ["_acpmux/attach", "session/new"]

    /// The `session-recap` option value (`default`, `on` or `off`) the daemon last reported for
    /// `session`, from ``observeRecap(_:)``; nil when its agent has no session recap.
    public func recap(of session: String) -> String? { state.withLock { $0.recaps[session] } }

    /// acpmux's per-chat session recap option (claude_stdio `RECAP_OPTION`).
    public static let recapOption = "session-recap"

    /// A daemon frame that lists a session's config options (a `config_option_update` notification,
    /// or a reply carrying `configOptions` with its session): records its `session-recap` value.
    private func observeRecap(_ object: [String: Any]) {
        var session: String?
        var options: [Any]?
        if let params = object["params"] as? [String: Any], let update = params["update"] as? [String: Any],
           update["sessionUpdate"] as? String == "config_option_update" {
            session = params["sessionId"] as? String
            options = update["configOptions"] as? [Any]
        } else if let result = object["result"] as? [String: Any] {
            let holder = (result["session"] as? [String: Any]) ?? result
            session = (holder["sessionId"] as? String) ?? (result["sessionId"] as? String)
            options = (holder["configOptions"] as? [Any]) ?? (result["configOptions"] as? [Any])
        }
        guard let session, let options else { return }
        setRecap(options.lazy.compactMap { $0 as? [String: Any] }.first { $0["id"] as? String == Self.recapOption }
            .flatMap { $0["currentValue"] as? String }, of: session)
    }

    /// Records `value` as `session`'s `session-recap` option (a frame's, or a pick shown before acpmux confirms it).
    public func setRecap(_ value: String?, of session: String) {
        state.withLock { state in
            if let value {
                state.recaps.set(value, for: session, maxEntries: maxCachedSessions)
            } else {
                state.recaps.remove(session)
            }
        }
    }

    /// A daemon reply to `method`: the session folder it reports (an absolute path) and the agent
    /// the session runs.
    func observeFolder(_ object: [String: Any], replyTo method: String?) {
        guard let method, Self.folderReplies.contains(method), let result = object["result"] as? [String: Any] else { return }
        let session: [String: Any]? = method == "_acpmux/attach"
            ? result["session"] as? [String: Any]
            : ((result["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]).map { $0.merging(["sessionId": result["sessionId"] ?? NSNull()]) { _, new in new } }
        guard let id = session?["sessionId"] as? String else { return }
        if let harness = [session?["harness"], session?["family"]].lazy.compactMap({ ($0 as? String).flatMap(Self.recordable) }).first {
            let observer = state.withLock { state in
                state.harnesses.set(harness, for: id, maxEntries: maxCachedSessions)
                return state.harnessObserver
            }
            observer?(id, harness)
        }
        guard let cwd = session?["cwd"] as? String, cwd.hasPrefix("/") else { return }
        setFolder(cwd, of: id)
    }

    /// A chat on another machine: that machine's daemon attached the session its store records for
    /// the tab, and the remote wire's `_acpmux/watch` reply names it by acpmux's id (`tabSessionId`,
    /// ``RemoteAcpmuxWire``). The page opens that session (direct.ts `tabSession`) even when the tab
    /// recorded another name for it, so it is the pane's like the one the host opened the tab on.
    /// Only a remote wire's frames are read for it (``AcpmuxPaneSocket``).
    func observeTabSession(_ object: [String: Any], replyTo method: String?) {
        guard method == "_acpmux/watch", object["method"] == nil, let result = object["result"] as? [String: Any],
              let session = result["tabSessionId"] as? String, !session.isEmpty else { return }
        add(session)
    }

    /// The form of acpmux's harness the store records (cmux-tui `validate_harness`): a profile such
    /// as `providers/deepseek` by its last part (the brand catalog reads that part too), then 1 to
    /// 64 ASCII letters, digits or `_ . -`; nil otherwise, so a bind never fails on it.
    static func recordable(_ value: String) -> String? {
        let last = String(value.split(separator: "/", omittingEmptySubsequences: false).last ?? "")
        let valid = last.unicodeScalars.allSatisfy { ($0.isASCII && $0.properties.isAlphabetic) || ("0"..."9").contains($0) || "_.-".unicodeScalars.contains($0) }
        return (1...64).contains(last.utf8.count) && valid ? last : nil
    }

    /// The requests whose reply is a handoff record (`handoffId`, `source.sessionId`).
    public static let handoffRecords: Set<String> = [
        "_acpmux/handoff_prepare", "_acpmux/handoff_get", "_acpmux/handoff_draft", "_acpmux/handoff_start",
    ]

    /// The pane sent `method` with raw id `id`: track what it starts or shows. `owned`: a click
    /// let the pane take this fork or handoff (`handoff`, when the frame names one) from a session
    /// outside its scope.
    func sent(method: String, id: String?, handoff: String? = nil, owned: Bool = false) {
        guard owned || Self.starting.contains(method) || Self.handoffRecords.contains(method) else { return }
        state.withLock { state in
            if owned, let handoff { state.ownedHandoffs.insert(handoff) }
            guard let id else { return }
            if Self.starting.contains(method) { state.awaiting.insert(id) }
            if Self.handoffRecords.contains(method) { state.awaitingHandoff[id] = owned }
        }
    }

    /// The pane's scope as the `check_frame` op reads it (cmux-agent-pane-policy `check_frame_op`):
    /// its sessions, the handoffs' sources and the handoffs a click let it take.
    var checkScope: [String: Any] {
        state.withLock { state in
            ["sessions": Array(state.sessions), "handoff_sources": state.handoffSources,
             "owned_handoffs": Array(state.ownedHandoffs)]
        }
    }

    /// A daemon frame: when it answers a starting request, its sessions are the pane's; when it
    /// answers a handoff request, the pane learns the handoff's source. An error reply ends the
    /// wait too (RFD 0191 step 3), so `awaiting` and `awaitingHandoff` hold only requests in
    /// flight. `sessions`, `handoffSources` and `ownedHandoffs` have no end event the pane reads
    /// (a session or handoff stays the pane's for its life), so they are kept.
    public func observe(_ text: String) {
        guard state.withLock({ !$0.awaiting.isEmpty || !$0.awaitingHandoff.isEmpty }),
              text.utf8Contains("\"result\"") || text.utf8Contains("\"error\""),
              let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return }
        observe(object)
    }

    /// The same for a parsed daemon frame (its id already the page's).
    public func observe(_ object: [String: Any]) {
        observeRecap(object)
        guard object["method"] == nil, let id = object["id"].flatMap(AcpmuxPaneMethods.rawID),
              state.withLock({ !$0.awaiting.isEmpty || !$0.awaitingHandoff.isEmpty }) else { return }
        guard let result = object["result"] as? [String: Any] else {
            // An error reply (or one without a result): the request ended with nothing to add.
            guard object["error"] != nil || object["result"] != nil else { return }
            state.withLock { state in
                state.awaitingHandoff.removeValue(forKey: id)
                state.awaiting.remove(id)
            }
            return
        }
        let named = ["sessionId", "targetSessionId"].compactMap { result[$0] as? String }
        let handoff = result["handoffId"] as? String
        let source = (result["source"] as? [String: Any])?["sessionId"] as? String
        state.withLock { state in
            if let owned = state.awaitingHandoff.removeValue(forKey: id), let handoff {
                if let source { state.handoffSources[handoff] = source }
                if owned { state.ownedHandoffs.insert(handoff) }
            }
            guard state.awaiting.remove(id) != nil else { return }
            state.sessions.formUnion(named)
        }
    }
}
