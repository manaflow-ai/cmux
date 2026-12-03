import Foundation
import Testing
@testable import CmuxMobileModel

/// The group edits a refusal rolls back, and to what: the group the Mac holds (an earlier edit it
/// accepted, or the group shown before this run of quick taps), never an earlier tap it refused too.
/// The rule #66704 wrote into the Rust ledger, on the Swift `PendingGroupEdits` of this tree.
@Suite struct PendingGroupEditsTests {
    let open = MacWorkspaceGroup(id: "grp_p", name: "Pressure agents", color: "blue")
    var closed: MacWorkspaceGroup {
        var group = open
        group.isCollapsed = true
        return group
    }
    let at = Date(timeIntervalSince1970: 0)

    func row(_ id: String, _ group: MacWorkspaceGroup?) -> Workspace {
        var workspace = Workspace(id: id, macID: "m", title: id, directory: "~", tabs: [],
                                  lastActivityAt: Date(timeIntervalSince1970: 0))
        workspace.group = group
        return workspace
    }

    func group(_ id: String) -> MacWorkspaceGroup { MacWorkspaceGroup(id: id, name: id) }

    @Test func onlyTheLatestEditIsRefused() {
        var edits = PendingGroupEdits()
        let early = edits.begin(["a", "b"], group: nil)
        let late = edits.begin(["b"], group: group("g"))
        let shown = group("s")
        let earlyBack = edits.refused([row("a", shown), row("b", shown)], generation: early)
        #expect(earlyBack == ["a": shown] as [String: MacWorkspaceGroup?])
        // `b`'s earlier tap was refused too: the Mac still holds what showed before it.
        let lateBack = edits.refused([row("b", nil)], generation: late)
        #expect(lateBack == ["b": shown] as [String: MacWorkspaceGroup?])
        #expect(edits.isEmpty)
    }

    /// Eight quick folder taps (collapse, expand, ...), all refused when their channel closed
    /// (2026-11-28): the folder goes back to what the Mac holds, open, not to the seventh tap,
    /// closed, which the Mac never took either.
    @Test func quickTapsAllRefusedGoBackToTheMacsGroup() {
        var edits = PendingGroupEdits()
        let members = ["a", "b"]
        var shown = open
        var taps: [(Int, [Workspace])] = []
        for tap in 0..<8 {
            let next = tap % 2 == 0 ? closed : open
            taps.append((edits.begin(members, group: next), members.map { row($0, shown) }))
            shown = next
        }
        var last: [String: MacWorkspaceGroup?] = [:]
        for (generation, before) in taps {
            edits.sent(members, generation: generation, at: at)
            last = edits.refused(before, generation: generation)
        }
        #expect(last == ["a": open, "b": open] as [String: MacWorkspaceGroup?])
        #expect(edits.isEmpty)
    }

    /// The Mac took the first tap and refused a later one: the refusal goes back to the accepted group.
    @Test func aRefusedTapAfterAnAcceptedOneGoesBackToTheAcceptedOne() {
        var edits = PendingGroupEdits()
        let first = edits.begin(["a"], group: closed)
        let second = edits.begin(["a"], group: open)
        let third = edits.begin(["a"], group: closed)
        edits.sent(["a"], generation: first, at: at)
        edits.answered(["a"], generation: first, at: at)
        edits.sent(["a"], generation: second, at: at)
        edits.answered(["a"], generation: second, at: at)
        edits.sent(["a"], generation: third, at: at)
        // The row before the third tap showed the second (open), which the Mac took.
        #expect(edits.refused([row("a", open)], generation: third) == ["a": open] as [String: MacWorkspaceGroup?])

        // Accepted, then a later edit of the same run refused: back to the accepted group, though the
        // row before the refused edit showed another tap.
        let accepted = edits.begin(["b"], group: closed)
        let lost = edits.begin(["b"], group: open)
        let refused = edits.begin(["b"], group: closed)
        edits.answered(["b"], generation: accepted, at: at)
        #expect(edits.refused([row("b", closed)], generation: lost).isEmpty)
        #expect(edits.refused([row("b", open)], generation: refused) == ["b": closed] as [String: MacWorkspaceGroup?])
        #expect(edits.isEmpty)
    }

    /// An edit that began after an answered one (still held until a refresh shows it) goes back to
    /// the answered group when refused.
    @Test func aRefusedEditAfterAnAnsweredHeldOneGoesBackToIt() {
        var edits = PendingGroupEdits()
        let first = edits.begin(["a"], group: closed)
        edits.sent(["a"], generation: first, at: at)
        edits.answered(["a"], generation: first, at: at)
        let second = edits.begin(["a"], group: nil)
        edits.sent(["a"], generation: second, at: at)
        #expect(edits.refused([row("a", closed)], generation: second) == ["a": closed] as [String: MacWorkspaceGroup?])
    }

    /// No group is a value to go back to: a refused move into a group returns the row to none.
    @Test func aRefusalCanGoBackToNoGroup() {
        var edits = PendingGroupEdits()
        let moved = edits.begin(["a"], group: open)
        let back = edits.refused([row("a", nil)], generation: moved)
        #expect(back.keys.sorted() == ["a"])
        #expect(back["a"] == .some(nil))
        #expect(edits.isEmpty)
    }
}
