public import CmuxNextDaemon
public import Foundation
public import Observation
import CmuxNextCompat

/// The lineage parent this Mac recorded for a session when an agent opened its workspace
/// (`agent.openSessionWorkspace` with a caller session). The identity includes the acpmux host:
/// session ids are scoped to a daemon, so a bare id cannot safely identify a chat across hosts.
/// The daemon's lineage wins wherever it has one. Kept on this Mac, so a restored workspace nests
/// again after a relaunch.
@Observable @MainActor
public final class AgentSessionParents {
    /// Canonical identity used for persistence and lookup; hostName and harness are intentionally omitted.
    public typealias Identity = AgentSessionRef

    /// Child session -> the session whose agent opened it (acpmux's `parent` field's meaning).
    public private(set) var parents: [Identity: Identity] = [:]
    private struct OrderNode {
        var prev: Identity?
        var next: Identity?
    }

    /// The children in the order they were recorded, oldest first, so the cap drops the oldest in O(1).
    @ObservationIgnored private var orderNodes: [Identity: OrderNode] = [:]
    @ObservationIgnored private var orderHead: Identity?
    @ObservationIgnored private var orderTail: Identity?

    /// Recorded children from oldest to newest (test visibility).
    var orderedChildren: [Identity] {
        var result: [Identity] = []
        result.reserveCapacity(orderNodes.count)
        var cursor = orderHead
        while let child = cursor {
            result.append(child)
            cursor = orderNodes[child]?.next
        }
        return result
    }

    /// The most parents remembered; past it the oldest record goes.
    static let limit = 4096

    @ObservationIgnored private let defaults: UserDefaults?
    private static let key = "cmux.next.agentSession.lineageParents"

    private nonisolated struct Saved: Codable {
        var childHost: String
        var childSession: String
        var parentHost: String
        var parentSession: String
    }

    /// `defaults` nil keeps the records in memory only (tests).
    public init(defaults: UserDefaults?) {
        self.defaults = defaults
        let saved = defaults?.data(forKey: Self.key).flatMap { try? JSONCoders.decode([Saved].self, from: $0) } ?? []
        let capped = saved.suffix(Self.limit)
        orderNodes.reserveCapacity(capped.count)
        for entry in capped {
            let child = Self.identity(host: entry.childHost, session: entry.childSession)
            let parent = Self.identity(host: entry.parentHost, session: entry.parentSession)
            guard Self.valid(parent), Self.valid(child), Self.valid(parent, of: child), parents[child] == nil,
                  !Self.descends(parent, from: child, in: parents) else { continue }
            appendOrder(child)
            parents[child] = parent
        }
    }

    /// Records `parent` as `child`'s lineage parent. Nil, empty, the child itself or one of the child's
    /// own descendants (a cycle) records nothing; a later record for the same child replaces the earlier one.
    public func record(_ parent: Identity?, of child: Identity) {
        guard let parent, Self.valid(parent), Self.valid(child), Self.valid(parent, of: child), parents[child] != parent,
              !Self.descends(parent, from: child, in: parents) else { return }
        var next = parents
        unlinkOrder(child)
        while orderNodes.count >= Self.limit, let oldest = popOldestOrder() {
            next[oldest] = nil
        }
        appendOrder(child)
        next[child] = parent
        parents = next
        save()
    }

    private func unlinkOrder(_ child: Identity) {
        guard let node = orderNodes.removeValue(forKey: child) else { return }
        if let prev = node.prev {
            orderNodes[prev]?.next = node.next
        } else {
            orderHead = node.next
        }
        if let next = node.next {
            orderNodes[next]?.prev = node.prev
        } else {
            orderTail = node.prev
        }
    }

    private func appendOrder(_ child: Identity) {
        let prev = orderTail
        orderNodes[child] = OrderNode(prev: prev, next: nil)
        if let prev {
            orderNodes[prev]?.next = child
        } else {
            orderHead = child
        }
        orderTail = child
    }

    private func popOldestOrder() -> Identity? {
        guard let oldest = orderHead else { return nil }
        unlinkOrder(oldest)
        return oldest
    }

    /// Canonicalizes an ``AgentSessionRef`` to host and session only for safe cross-host lookup.
    public static func identity(host: String, session: String) -> Identity {
        Identity(host: host, session: session)
    }

    /// The identity of `caller`, the session of the agent that opened a workspace (recorded with
    /// ``record(_:of:)``), resolved only when every tab with that session (`records`) belongs to one
    /// host. Duplicate tabs on that host are the same lineage; the same id on two hosts is
    /// intentionally ambiguous.
    public static func callerIdentity(_ caller: String, in records: [AgentSessionRef]) -> Identity? {
        var host: String?
        for record in records where record.session == caller {
            if let existing = host {
                if existing != record.host { return nil }
            } else {
                host = record.host
            }
        }
        return host.map { identity(host: $0, session: caller) }
    }

    /// True when `session` is `root`'s child, a child's child, ... in `parents`.
    private static func descends(_ session: Identity, from root: Identity, in parents: [Identity: Identity]) -> Bool {
        var seen: Set<Identity> = []
        var next = parents[session]
        while let parent = next, seen.insert(parent).inserted {
            if parent == root { return true }
            next = parents[parent]
        }
        return false
    }

    private static func valid(_ identity: Identity) -> Bool {
        !identity.host.isEmpty && !(identity.session ?? "").isEmpty
    }

    /// The workspace one of whose tabs is `session`'s chat, nil when none of `workspaces` has one (or no `session`).
    public static func workspace(of session: Identity?, in workspaces: [WorkspaceModel]) -> String? {
        guard let session else { return nil }
        for workspace in workspaces {
            for screen in workspace.screens {
                for pane in screen.panes {
                    for tab in pane.tabs {
                        if let tabSession = tab.agentSession,
                           tabSession.host == session.host,
                           tabSession.session == session.session {
                            return workspace.id
                        }
                    }
                }
            }
        }
        return nil
    }

    private static func valid(_ parent: Identity, of child: Identity) -> Bool {
        parent != child
    }

    private func save() {
        guard let defaults else { return }
        var entries: [Saved] = []
        entries.reserveCapacity(orderNodes.count)
        var cursor = orderHead
        while let child = cursor {
            if let parent = parents[child], let childSession = child.session, let parentSession = parent.session {
                entries.append(Saved(childHost: child.host, childSession: childSession,
                                     parentHost: parent.host, parentSession: parentSession))
            }
            cursor = orderNodes[child]?.next
        }
        if let data = try? JSONCoders.encode(entries) { defaults.set(data, forKey: Self.key) }
    }
}
