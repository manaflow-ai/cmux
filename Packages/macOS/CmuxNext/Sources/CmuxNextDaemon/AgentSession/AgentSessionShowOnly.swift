public import Foundation
import CmuxNextCompat

/// Showing a chat of another of the person's Macs only reads it: no agent starts there and no held
/// work goes on. A daemon with `agent-session-visible-v1` is asked for just that. An older one
/// takes every attach as an open, so this side attaches only where an open has nothing to start
/// (``waits(_:)``), or when the person asks.
public nonisolated final class AgentSessionShowOnly: Sendable {
    /// Why a chat waits for the person's click.
    public enum Waits: Sendable, Equatable {
        /// No agent process runs: an open starts one.
        case asleep
        /// After a restart that Mac holds the chat's work in this folder, and an open releases it.
        case protectedFolder
        /// The state, the folder or the home folder could not be read, or the tab has only a name of the chat.
        case unknown
    }

    /// The git repository the chat's folder is in, as that Mac says.
    public enum Repository: Sendable, Equatable {
        case root(String), none, unreadable
    }

    /// What the other Mac says of a chat, read without waking it.
    public struct Facts: Sendable, Equatable {
        /// acpmux's status of the session; nil: not read.
        public var status: String?
        public var folder: String?
        /// The home folder on that Mac, never this Mac's.
        public var home: String?
        /// nil: not asked yet. It is asked last, and only where the rest lets the chat open: git
        /// must not look into a protected folder.
        public var repository: Repository?

        public init(status: String?, folder: String?, home: String?, repository: Repository? = nil) {
            (self.status, self.folder, self.home, self.repository) = (status, folder, home, repository)
        }
    }

    /// The statuses that prove a running agent process.
    static let liveStatuses = ["ready", "running", "waiting"]

    /// The one rule for an older cmux: nil opens the chat at once, else why it waits for a click.
    public static func waits(_ facts: Facts) -> Waits? {
        guard let status = facts.status else { return .unknown }
        guard liveStatuses.contains(status) else { return .asleep }
        guard let folder = parts(facts.folder), let home = parts(facts.home), !home.isEmpty else { return .unknown }
        if isProtected(folder, home: home) { return .protectedFolder }
        switch facts.repository {
        case nil, .some(.none): return nil
        case .unreadable: return .unknown
        case .root(let root):
            guard let root = parts(root) else { return .unknown }
            return isProtected(root, home: home) ? .protectedFolder : nil
        }
    }

    /// The home folder of the user whose daemon keeps its files at `path`; nil when it does not say.
    public static func home(holding path: String?) -> String? {
        guard let path, path.hasPrefix("/Users/") else { return nil }
        let names = path.split(separator: "/")
        guard names.count > 2, !names.contains(".."), names[1] != ".", names[1].lowercased() != "shared" else { return nil }
        return "/Users/\(names[1])"
    }

    /// `/`, the home folder and the folders over it, and every folder of the protected list
    /// (`ProtectedFolderEntry`, the list acpmux reads).
    private static func isProtected(_ folder: [String], home: [String]) -> Bool {
        home.starts(with: folder)
            || ProtectedFolderEntry.roots.contains { folder.starts(with: parts($0.path) ?? []) }
            || ProtectedFolderEntry.inHome.contains { folder.starts(with: home + (parts("/" + $0.path) ?? [])) }
    }

    /// The components of an absolute path, without case, `.`, `..` and extra slashes; nil when it is
    /// not absolute. The data volume's own spelling is the same folder.
    private static func parts(_ path: String?) -> [String]? {
        guard let path, path.hasPrefix("/") else { return nil }
        var parts: [String] = []
        for name in path.split(separator: "/") where name != "." {
            if name == ".." { _ = parts.popLast() } else { parts.append(name.precomposedStringWithCanonicalMapping.lowercased()) }
        }
        return parts.starts(with: ["system", "volumes", "data"]) ? Array(parts.dropFirst(3)) : parts
    }

    // MARK: One tab's

    /// The person's click: it waits for the next attach, then holds for that attach's connection.
    private struct Permission {
        var asked = false
        weak var connection: LineTransport?
    }

    private let permission = Mutex(Permission())
    /// The id of the first chat that answered for the name in the tab's record.
    private let named = Mutex<(name: String, id: String)?>(nil)
    /// The state of that Mac's chats, shared by the gates of its tabs.
    public let reads: AgentSessionShowReads
    /// The chat's tab as the live tree of its Mac has it, and the daemon run that tree is of.
    public struct Tab: Sendable {
        public let surface: UInt64
        /// The session the tab is bound to; nil: that Mac did not say one yet.
        let session: String?
        let generation: DaemonGeneration

        init(surface: UInt64, session: String?, generation: DaemonGeneration) {
            (self.surface, self.session, self.generation) = (surface, session, generation)
        }

        /// Tab `key` of the live tree of `store`; nil without one, or where it does not have the tab.
        @MainActor public init?(_ key: String, in store: DaemonStore) {
            guard store.hasLiveTree, let generation = store.generation, let tab = store.tab(idOrResource: key) else { return nil }
            self.init(surface: tab.surface.rawValue, session: tab.agentSession?.session, generation: generation)
        }
    }

    /// nil: that Mac's tree is not here, or it does not have the tab.
    private let tab: @MainActor @Sendable () -> Tab?
    /// Whether the chat's tab is on screen.
    private let isShown: @MainActor @Sendable () -> Bool
    /// Told at each attach why the chat waits, or nil: it opens.
    let report: @MainActor @Sendable (Waits?) -> Void

    public init(reads: AgentSessionShowReads = AgentSessionShowReads(), tab: @escaping @MainActor @Sendable () -> Tab?, isShown: @escaping @MainActor @Sendable () -> Bool = { true },
                report: @escaping @MainActor @Sendable (Waits?) -> Void) {
        (self.reads, self.tab, self.isShown, self.report) = (reads, tab, isShown, report)
    }

    /// The chat's tab now. Throws without a live tree that has it, or when the tree is not of daemon run `generation`.
    public func tab(on generation: DaemonGeneration? = nil) async throws -> Tab {
        guard let tab = await tab(), generation == nil || tab.generation == generation else { throw DaemonError.notConnected }
        return tab
    }

    /// acpmux's id in `session`, which can name the machine before it; nil for a name, an alias or a short form.
    static func id(in session: String) -> UUID? { session.split(separator: "/").last.flatMap { UUID(uuidString: String($0)) } }

    /// Whether chat `id` is the one the tab records as `session`. A name proves nothing: acpmux takes old ones too, and no
    /// read of an older cmux says whose it is. So its first answer counts, after the click there, and later only that chat does.
    func isChat(_ session: String, _ id: String) -> Bool {
        if let own = Self.id(in: session) { return own == Self.id(in: id) }
        return named.withLock { named in
            if let named, named.name == session { return named.id == id }
            named = (session, id)
            return true
        }
    }

    /// The person asked for the chat: the next attach opens it.
    public func open() { permission.withLock { $0.asked = true } }

    /// The permission ends: the attach failed, or the tab went off screen.
    public func close() { permission.withLock { $0 = Permission() } }

    /// Whether the person's click opens the chat on `connection`.
    func opens(on connection: LineTransport) async -> Bool {
        guard await isShown() else {
            close()
            return false
        }
        return permission.withLock { permission in
            if permission.asked { permission = Permission(connection: connection) }
            return permission.connection === connection
        }
    }
}
