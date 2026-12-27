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
        /// The state, the folder or the home folder could not be read.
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
    /// The state of that Mac's chats, shared by the gates of its tabs.
    public let reads: AgentSessionShowReads
    /// Whether the chat's tab is on screen.
    private let isShown: @MainActor @Sendable () -> Bool
    /// Told at each attach why the chat waits, or nil: it opens.
    let report: @MainActor @Sendable (Waits?) -> Void

    public init(reads: AgentSessionShowReads = AgentSessionShowReads(), isShown: @escaping @MainActor @Sendable () -> Bool = { true },
                report: @escaping @MainActor @Sendable (Waits?) -> Void) {
        (self.reads, self.isShown, self.report) = (reads, isShown, report)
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
