import CmuxNextAgentActivity
import CmuxNextAgentLanes
import CmuxNextSidebar
import Foundation
import Testing

/// A sidebar row reads the person's marks on its chats (its chip and its Done pill, by the read mark): a mark that
/// changes names its session, and a write that leaves a session's marks as they were names nothing.
@MainActor @Suite struct AgentPriorityMarksRowChangesTests {
    static func lane(_ id: String, since: TimeInterval = 1_000) -> AgentActivityLane {
        AgentActivityLane(id: id, name: id, title: "Agent", peer: nil, parent: nil, state: .idle,
                          since: Date(timeIntervalSince1970: since), error: nil, harness: "claude")
    }

    @Test func aMarkNamesItsSessionAndTheSameMarkAgainNothing() {
        let probe = RowChangesProbe(), marks = AgentPriorityMarks(defaults: nil, rows: probe.rows)
        let now = Date(timeIntervalSince1970: 2_000)
        #expect(probe.took { marks.markRead(Self.lane("s-1")) } == ["session:s-1"])
        #expect(probe.took { marks.markRead(Self.lane("s-1")) }.isEmpty)
        // The chat moved on: the mark is another one.
        #expect(probe.took { marks.markRead(Self.lane("s-1", since: 1_500)) } == ["session:s-1"])
        #expect(probe.took { marks.snooze(Self.lane("s-2"), now: now) } == ["session:s-2"])
        #expect(probe.took { marks.snooze(Self.lane("s-2"), now: now) }.isEmpty)
        #expect(probe.took { marks.togglePin("s-3") } == ["session:s-3"])
        #expect(probe.took { marks.togglePin("s-3") } == ["session:s-3"])
        #expect(marks.state.pinned.isEmpty)
        #expect(probe.took { marks.archive("s-4") } == ["session:s-4"])
        #expect(probe.took { marks.archive("s-4") }.isEmpty)
        #expect(probe.took { marks.unarchive("s-4") } == ["session:s-4"])
        #expect(probe.took { marks.unarchive("s-4") }.isEmpty)
    }

    /// The folds and the filter are the Priority view's own: no workspace row reads them.
    @Test func theFoldsAndTheFilterNameNoSession() {
        let probe = RowChangesProbe(), marks = AgentPriorityMarks(defaults: nil, rows: probe.rows)
        let named = probe.took {
            marks.setCollapsed(true)
            marks.setArchivedOpen(true)
            marks.setFilter(.all)
        }
        #expect(named.isEmpty && probe.alls.isEmpty)
        #expect(marks.state.collapsed && marks.state.archivedOpen)
    }

    @Test func aDragNamesTheSessionsWhosePlaceChanged() {
        let probe = RowChangesProbe(), marks = AgentPriorityMarks(defaults: nil, rows: probe.rows)
        #expect(probe.took { marks.place("b", in: ["b", "a", "c"]) } == ["session:b"])
        #expect(probe.took { marks.place("b", in: ["b", "a", "c"]) }.isEmpty)
        // c goes above b: b, placed before, keeps the place it shows at now, which is another one.
        #expect(probe.took { marks.place("c", in: ["c", "b", "a"]) } == ["session:b", "session:c"])
        #expect(probe.reports.count == 1)
        #expect(marks.state.placed == ["c": 0, "b": 1])
    }

    @Test func aPruneNamesTheSessionsWhoseMarksWent() {
        let probe = RowChangesProbe(), marks = AgentPriorityMarks(defaults: nil, rows: probe.rows)
        marks.markRead(Self.lane("kept"))
        marks.markRead(Self.lane("gone-read"))
        marks.togglePin("gone-pinned")
        marks.archive("kept")
        #expect(probe.took { marks.prune(keeping: ["kept", "unmarked"]) } == ["session:gone-pinned", "session:gone-read"])
        #expect(probe.reports.count == 1)
        #expect(probe.took { marks.prune(keeping: ["kept", "unmarked"]) }.isEmpty)
        #expect(marks.state.read.keys.sorted() == ["kept"] && marks.state.archived == ["kept"])
    }
}
