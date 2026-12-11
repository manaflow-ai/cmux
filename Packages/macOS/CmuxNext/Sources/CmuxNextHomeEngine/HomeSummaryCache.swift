import CmuxHomeCore
import CmuxNextCompat
import CmuxNextDaemon

/// The Home rows of the local owner's heads (`mapping.summary`), kept per conversation so an
/// inbox read maps only the heads that changed (RFD 0226 slice 8: a `derived` op answered from a
/// Swift cache). Each inbox read was one JSON encode, one `cmux_home_call` and one decode per
/// listed conversation, on the main actor (`HomeStore` awaits `inbox()`, and
/// `NonisolatedNonsendingByDefault` runs it there). A head is compared by value, and the Chief
/// name is compared with it, so a cached row is the row the rules answer for that input. An
/// inbox read keeps only the conversations it lists, so the cache holds at most one row per
/// conversation of the newest read and the single heads seen since.
nonisolated final class HomeSummaryCache: Sendable {
    private struct Entry {
        var head: CmuxNextDaemon.ConversationSummary
        var chiefName: String
        var row: CmuxHomeCore.ConversationSummary
    }

    private struct State {
        var rows: [String: Entry] = [:]
        var bridgeCalls = 0
    }

    private let state = Mutex(State())
    private let map: @Sendable (CmuxNextDaemon.ConversationSummary, String) -> CmuxHomeCore.ConversationSummary?
    private let chiefName: @Sendable () -> String

    /// - Parameters:
    ///   - chiefName: The Chief's name the rules put on the Chief's head; a change maps every head again.
    ///   - map: One Rust mapping; nil uses a fallback for this read only.
    init(chiefName: @escaping @Sendable () -> String = { HomeStrings.chiefName },
                map: @escaping @Sendable (CmuxNextDaemon.ConversationSummary, String) -> CmuxHomeCore.ConversationSummary?
                    = HomeCoreMapping.mappedSummary) {
        self.chiefName = chiefName
        self.map = map
    }

    /// How many heads this cache has handed to the rules (one `cmux_home_call` each). An instance
    /// count, so a bench reads its own (HomeSummaryCacheTests).
    var bridgeCalls: Int { state.withLock { $0.bridgeCalls } }

    /// Every head of an inbox read as its Home row, in order. Heads equal to the ones read before
    /// (same Chief name) make no Rust call; conversations the read no longer lists are dropped.
    func rows(_ heads: [CmuxNextDaemon.ConversationSummary]) -> [CmuxHomeCore.ConversationSummary] {
        let chief = chiefName()
        let known = state.withLock { $0.rows }
        var next: [String: Entry] = [:]
        next.reserveCapacity(heads.count)
        var crossed = 0
        let rows = heads.map { head -> CmuxHomeCore.ConversationSummary in
            if let entry = known[head.id], entry.chiefName == chief, entry.head == head {
                next[head.id] = entry
                return entry.row
            }
            crossed += 1
            guard let row = map(head, chief) else { return HomeCoreMapping.fallbackSummary(head) }
            next[head.id] = Entry(head: head, chiefName: chief, row: row)
            return row
        }
        state.withLock {
            $0.rows = next
            $0.bridgeCalls += crossed
        }
        return rows
    }

    /// One head (an owner event's) as its Home row; an unchanged head makes no Rust call.
    func row(_ head: CmuxNextDaemon.ConversationSummary) -> CmuxHomeCore.ConversationSummary {
        let chief = chiefName()
        if let entry = state.withLock({ $0.rows[head.id] }), entry.chiefName == chief, entry.head == head {
            return entry.row
        }
        let row = map(head, chief)
        state.withLock {
            if let row {
                $0.rows[head.id] = Entry(head: head, chiefName: chief, row: row)
            }
            $0.bridgeCalls += 1
        }
        return row ?? HomeCoreMapping.fallbackSummary(head)
    }
}
