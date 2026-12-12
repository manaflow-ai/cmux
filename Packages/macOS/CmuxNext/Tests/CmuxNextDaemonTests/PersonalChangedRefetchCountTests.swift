import Foundation
import Testing
@testable import CmuxNextDaemon

/// Spamming Cmd-N in a large session was slow: each new workspace's personal row moved `personal_revision`, and each
/// `personal-changed` made the store refetch all of `list-personal` (1.17 to 1.22 MB per reply in a session of a few
/// thousand workspaces, decoded and compared whole, then the workspaces re-sorted). The daemon now sends the rows that
/// changed with the event (`delta`, cmux-tui `mux/personal/delta.rs`), and the store applies them in place.
///
/// Counted, never timed: the `list-personal` refetches a run of Cmd-N asks for (a batch the store answers with
/// `.personal`). The fallbacks still refetch: an event without rows (an older daemon, a change too big to carry) and
/// one whose base is not the state the store holds.
@MainActor @Suite struct PersonalChangedRefetchCountTests {
    static let session = "s-local"
    static let presses = 20

    /// A loaded store whose personal state holds `count` workspaces at personal revision `revision`.
    static func store(count: Int, revision: UInt64) -> DaemonStore {
        let store = DaemonStore()
        var tree = DaemonTree(workspaceRevision: 1)
        tree.personal = PersonalState(revision: revision, workspaces: (0..<count).map {
            PersonalWorkspace(sessionID: session, workspaceKey: WorkspaceKey(rawValue: "ws-\($0)"), index: $0)
        })
        store.apply(snapshot: tree)
        return store
    }

    /// The `personal-changed` line the daemon sends when Cmd-N's workspace `key` takes the top row.
    static func placedAtTop(_ key: String, revision: UInt64, base: UInt64?) -> DaemonEvent {
        var event: [String: Any] = ["event": "personal-changed", "personal_revision": revision]
        if let base {
            let row: [String: Any] = ["session_id": session, "workspace_key": key, "index": 0, "group": NSNull(),
                                      "browser_profile_id": NSNull(), "theme": NSNull(), "remote_localhost": NSNull()]
            event["delta"] = ["base_revision": base, "workspaces": ["at": 0, "remove": 0, "insert": [row]]]
        }
        let line = (try? JSONSerialization.data(withJSONObject: event)) ?? Data()
        return DaemonEvent.decode(name: "personal-changed", line: line)
    }

    @Test func aRunOfCmdNRefetchesNothingAndEndsOnTheDaemonsOrder() {
        let store = Self.store(count: 2_000, revision: 40)
        var refetches = 0
        var expected = (0..<2_000).map { "ws-\($0)" }
        for press in 1...Self.presses {
            let key = "new-\(press)"
            let revision = UInt64(40 + press)
            let event = Self.placedAtTop(key, revision: revision, base: revision - 1)
            if store.apply(batch: [DaemonEventEnvelope(sequence: UInt64(press), event: event)]) == .personal { refetches += 1 }
            expected.insert(key, at: 0)
        }
        #expect(refetches == 0, "\(refetches) list-personal refetches for \(Self.presses) Cmd-N")
        #expect(store.personal.revision == UInt64(40 + Self.presses))
        #expect(store.personal.workspaces.map(\.workspaceKey.rawValue) == expected)
        #expect(store.personal.workspaces.map(\.index) == Array(0..<expected.count), "an index is not its position")
        // Nothing waits for a refetch: a waiter on the last change runs now.
        #expect(store.appliedSequence == UInt64(Self.presses))
    }

    /// TRY-7 (12-10): the store refetched for every event of a burst once one refetch was in flight, because a delta
    /// waited for the store to have no refetch owed. A fixed 20-Cmd-N window then sent as many `list-personal` as
    /// before. Rows on the state the store holds apply whatever a refetch in flight will bring.
    @Test func aRefetchInFlightDoesNotTurnEveryLaterEventIntoARefetch() {
        let store = Self.store(count: 2_000, revision: 40)
        store.personalRefetch.inFlight = true
        var refetches = 0
        for press in 1...Self.presses {
            let revision = UInt64(40 + press)
            let event = Self.placedAtTop("new-\(press)", revision: revision, base: revision - 1)
            if store.apply(batch: [DaemonEventEnvelope(sequence: UInt64(press), event: event)]) == .personal { refetches += 1 }
        }
        #expect(refetches == 0, "\(refetches) list-personal refetches for \(Self.presses) Cmd-N behind one refetch in flight")
        #expect(store.personal.revision == UInt64(40 + Self.presses))
    }

    /// TRY-7 (12-10): the sidebar layout service read `sidebar_layout.get` on every move of `personal.revision`, so
    /// each applied Cmd-N delta cost a request the refetch it replaced never did. A row change cannot change the
    /// layout (it is not in `list-personal`); only a personal change without rows can.
    @Test func cmdNRowsDoNotWakeTheLayoutAndALayoutChangeDoes() {
        let store = Self.store(count: 200, revision: 40)
        let layoutBefore = store.personal.layoutRevision
        for press in 1...Self.presses {
            let revision = UInt64(40 + press)
            let event = Self.placedAtTop("new-\(press)", revision: revision, base: revision - 1)
            _ = store.apply(batch: [DaemonEventEnvelope(sequence: UInt64(press), event: event)])
        }
        #expect(store.personal.layoutRevision == layoutBefore, "a Cmd-N row moved the layout signal")
        // `sidebar_layout.update`: personal-changed whose delta has no rows.
        let line = Data(#"{"event":"personal-changed","personal_revision":61,"delta":{"base_revision":60}}"#.utf8)
        let event = DaemonEvent.decode(name: "personal-changed", line: line)
        #expect(store.apply(batch: [DaemonEventEnvelope(sequence: 21, event: event)]) == .none)
        #expect(store.personal.layoutRevision == 61)
    }

    /// A refetch reply read before the rows deltas applied meanwhile is older than the store: it must not step it back.
    @Test func aRefetchReplyOlderThanAppliedRowsIsStale() {
        var refetch = PersonalRefetch()
        refetch.heldDelta(through: 45)
        #expect(refetch.isStale(44))
        #expect(!refetch.isStale(45))
        #expect(!refetch.isStale(46))
    }

    @Test func anEventWithoutRowsStillRefetches() {
        let store = Self.store(count: 10, revision: 5)
        let event = Self.placedAtTop("new", revision: 6, base: nil)
        #expect(store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: event)]) == .personal)
        #expect(store.personal.revision == 5)
    }

    @Test func rowsOnAnotherBaseRefetchAndChangeNothing() {
        let store = Self.store(count: 10, revision: 5)
        let event = Self.placedAtTop("new", revision: 8, base: 7)
        #expect(store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: event)]) == .personal)
        #expect(store.personal.workspaces.count == 10)
        #expect(store.personal.revision == 5)
    }

    @Test func rowsOnAChangeTheStoreHasNotSeenRefetchToo() {
        let store = Self.store(count: 10, revision: 5)
        let first = Self.placedAtTop("a", revision: 6, base: nil)
        let second = Self.placedAtTop("b", revision: 7, base: 6)
        #expect(store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: first)]) == .personal)
        #expect(store.apply(batch: [DaemonEventEnvelope(sequence: 2, event: second)]) == .personal)
        #expect(store.personal.revision == 5)
    }
}
