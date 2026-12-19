public import Foundation
import Observation

/// The chats a chat on another machine started there (its sub-sessions and `acpmux new` chats), as
/// that machine's daemon listed them for the chat's attachment (`agent-session-children-v1`,
/// ``RemoteAcpmuxWire``): each child's parent, so the sidebar's session tree nests them
/// (`SidebarSessionTreeFeed`) and the chat's Subagents rows open them (``AgentPaneSideChat``).
/// Only what a daemon answered is noted, never what a page sent. The links are what that
/// machine's acpmux reports, not proof of who started what: `spawnedBy` there is a tag any process
/// of its user can set.
@MainActor @Observable
public final class RemoteAgentSessionLinks {
    public static let shared = RemoteAgentSessionLinks()

    /// Child session -> the session that started it for legacy callers that have one daemon.
    public private(set) var parents: [String: String] = [:]
    /// Child session -> parent, scoped by the owning remote daemon host. A host that reported (even an
    /// empty list) has a map here and never reads ``parents``.
    public private(set) var parentsByHost: [String: [String: String]] = [:]
    /// The other host keys of the same daemon (a tab's `install:<id>` and the daemon's store
    /// `registry:<id>`), both ways, so a lookup keyed by one finds a tab keyed by the other.
    public private(set) var hostAliases: [String: Set<String>] = [:]

    /// The most children remembered (the list starts again past it).
    static let limit = 4096

    public init() {}

    /// Extracts `(child, parent)` session pairs from summary dictionaries off the main actor so
    /// ``RemoteAcpmuxWire`` does not serialize and re-parse summaries to cross actor isolation.
    nonisolated static func pairs(from summaries: [[String: Any]]) -> [(child: String, parent: String)] {
        var result: [(child: String, parent: String)] = []
        result.reserveCapacity(summaries.count)
        for summary in summaries {
            guard let child = summary["sessionId"] as? String, !child.isEmpty,
                  let parent = (summary["startedBy"] as? String) ?? (summary["spawnedBy"] as? String),
                  !parent.isEmpty, parent != child else { continue }
            result.append((child, parent))
        }
        return result
    }

    /// Notes the parent of each summary (`sessionId` with `startedBy`, else `spawnedBy`).
    /// A host-qualified note keeps identical ids from separate remote daemons distinct.
    public func note(_ summaries: [[String: Any]], host: String? = nil) {
        notePairs(Self.pairs(from: summaries), host: host)
    }

    /// Notes pre-extracted `(child, parent)` session pairs for `host`.
    func notePairs(_ pairs: [(child: String, parent: String)], host: String? = nil) {
        var parents: [String: String]
        if let host { parents = parentsByHost[host] ?? [:] } else { parents = self.parents }
        for (child, parent) in pairs {
            guard !child.isEmpty, !parent.isEmpty, parent != child else { continue }
            if parents.count >= Self.limit, parents[child] == nil { parents.removeAll() }
            parents[child] = parent
        }
        if let host {
            if parentsByHost[host] != parents { parentsByHost[host] = parents }
        } else if parents != self.parents {
            self.parents = parents
        }
    }

    /// Notes `a` and `b` as host keys of one daemon.
    public func noteAliases(_ a: String, _ b: String) {
        guard a != b, !a.isEmpty, !b.isEmpty, hostAliases[a]?.contains(b) != true else { return }
        hostAliases[a, default: []].insert(b)
        hostAliases[b, default: []].insert(a)
    }

    /// The parent recorded by one daemon. A host-qualified query reads only that host's map (nothing
    /// until that daemon reports); the unqualified legacy map serves only a hostless query (a route
    /// with no host, whose wire noted its links there), so another daemon's reused ids never leak in.
    public func parent(of child: String, host: String? = nil) -> String? {
        links(host)[child]
    }

    /// The links one daemon's queries read: `host`'s own map (empty until it reports), or for no host
    /// the unqualified legacy map.
    public func links(_ host: String?) -> [String: String] {
        guard let host else { return parents }
        return parentsByHost[host] ?? [:]
    }

    /// Records a child returned by a trusted remote fork operation. The daemon's fork response is
    /// the source of truth here; unlike a guessed session id it is safe to use when opening the
    /// child in that machine's store.
    public func noteFork(_ child: String, parent: String, host: String? = nil) {
        guard !child.isEmpty, !parent.isEmpty, child != parent else { return }
        if let host {
            var parents = parentsByHost[host] ?? [:]
            parents[child] = parent
            parentsByHost[host] = parents
        } else {
            var parents = self.parents
            parents[child] = parent
            self.parents = parents
        }
    }

    /// True when `session` descends from `root` (a child, or a child's child, ...).
    public func descends(_ session: String, from root: String, host: String? = nil) -> Bool {
        var seen: Set<String> = []
        let links = links(host)
        var next = links[session]
        while let parent = next, seen.insert(parent).inserted {
            if parent == root { return true }
            next = links[parent]
        }
        return false
    }
}
