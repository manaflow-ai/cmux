public import Foundation
public import Observation

extension AgentTurnStateStore {
    /// One chat that carries acpmux's `archived` tag: what the sidebar's Archived or Done fold lists.
    public nonisolated struct ArchivedChat: Hashable, Sendable {
        public var id: String
        public var title: String
        public var cwd: String?
        /// When it was archived (Unix ms); nil when the tag holds no time.
        public var archivedAtMs: UInt64?
        /// Why it was settled (`"merged"`, `"closed"`, `"idle"`, `"manual"`); nil for a plain Archive.
        public var settledReason: String?
        /// The watch that reported it (``AgentTurnStateStore/localSource`` or a mirrored acpmux's host).
        public var source: String

        public init(id: String, title: String, cwd: String? = nil, archivedAtMs: UInt64? = nil,
                    settledReason: String? = nil, source: String = AgentTurnStateStore.localSource) {
            self.id = id
            self.title = title
            self.cwd = cwd
            self.archivedAtMs = archivedAtMs
            self.settledReason = settledReason
            self.source = source
        }

        public var isSettled: Bool { settledReason != nil }
    }

    /// The archived chats by session id, kept as each session's facts arrive (one write per archive,
    /// unarchive or rename of an archived chat, never a walk over every session). Its own observable, so a
    /// reader of the archived chats redraws only when they change.
    @Observable @MainActor
    public final class ArchivedChats {
        public private(set) var byID: [String: ArchivedChat] = [:]

        public init() {}

        public var count: Int { byID.count }
        public var settledCount: Int { byID.values.count(where: \.isSettled) }
        public var plainArchivedCount: Int { byID.values.count { !$0.isSettled } }

        public func contains(_ id: String) -> Bool { byID[id] != nil }
        public func isSettled(_ id: String) -> Bool { byID[id]?.isSettled == true }

        /// Sets or removes one chat; writes only a change.
        public func set(_ id: String, _ chat: ArchivedChat?) {
            guard byID[id] != chat else { return }
            byID[id] = chat
        }

        /// The archived chats, newest archive first (an unknown time last, then by title): `limit` of them.
        public func newest(limit: Int) -> [ArchivedChat] {
            Self.sorted(byID.values, limit: limit)
        }

        /// Settled chats (`settledReason != nil`), newest first.
        public func newestSettled(limit: Int) -> [ArchivedChat] {
            Self.sorted(byID.values.filter(\.isSettled), limit: limit)
        }

        /// Plain archived chats (`settledReason == nil`), newest first.
        public func newestPlainArchived(limit: Int) -> [ArchivedChat] {
            Self.sorted(byID.values.filter { !$0.isSettled }, limit: limit)
        }

        private static func sorted<S: Sequence>(_ items: S, limit: Int) -> [ArchivedChat] where S.Element == ArchivedChat {
            Array(items.sorted { a, b in
                if a.archivedAtMs != b.archivedAtMs { return (a.archivedAtMs ?? 0) > (b.archivedAtMs ?? 0) }
                return a.title.localizedStandardCompare(b.title) == .orderedAscending
            }.prefix(max(0, limit)))
        }
    }
}
