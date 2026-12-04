#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// The Subagents list's rows compare equal only when a redraw would draw the same thing: a finished
/// subagent's row is skipped when nothing about it changed, and a running one's never is, because
/// its elapsed time comes from the clock (it froze while that subagent waited on a long tool call
/// and the others streamed).
@MainActor
@Suite struct SubagentListRowRedrawTests {
    static func row(_ agent: AgentSubagent, depth: Int = 0) -> SubagentListRow {
        SubagentListRow(agent: agent, depth: depth) { _ in }
    }

    @Test func aRunningRowRedrawsWithEachChangeOfTheList() {
        let running = AgentSubagent(id: "a", parent: nil, name: "Explore", state: .running,
                                    startedAt: Date(timeIntervalSince1970: 1_000))
        #expect(Self.row(running) != Self.row(running))
    }

    @Test func aFinishedRowRedrawsOnlyWhenItChanges() {
        var done = AgentSubagent(id: "a", parent: nil, name: "Explore", state: .completed,
                                 startedAt: Date(timeIntervalSince1970: 1_000))
        done.endedAt = Date(timeIntervalSince1970: 1_060)
        #expect(Self.row(done) == Self.row(done))
        #expect(Self.row(done) != Self.row(done, depth: 1))
        var renamed = done
        renamed.name = "Explore the transport"
        #expect(Self.row(done) != Self.row(renamed))
    }
}
#endif
