import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// A group folded or opened by its header while a model change waits under the pointer (the calm hold,
/// `SidebarListView.showModelChange`): the fold shows on the rows the list drew, and the change keeps waiting.
///
/// The fold is spliced into the layout the list shows (`SidebarListView.foldGroup`). The list read the group from the
/// model, which already holds the change that waits, and two things went wrong:
/// - The change left the group's count of members as it was (one row joined it as another left): the rule spliced the
///   model's members into rows from before the change. The row that joined is listed a second time, its one view at
///   the new place and the old place drawn empty, and the row that left is listed nowhere, until the pointer leaves.
/// - The change moved the count (a row moved in, or out): the rule refused the splice, and the list laid out every
///   row with motion, which showed the waiting change under the pointer at a click on one header.
///
/// Each case moves rows by `SidebarModel.setSections` with the pointer over the rows, then folds a group: by a click
/// on its header (the user's: `noteUserIntent`, then `toggleCollapse`, as `SidebarListView.mouseUp` does), or as
/// another client's fold arrives (`setGroupCollapsed` alone). After each fold it checks: the change still waits; the
/// fold laid out no full list (`list_reloads_full`) and was spliced from the list's own copy of the group
/// (`group_folds_as_drawn`); no row key is listed twice; the key index and the row views agree with the rows
/// (`ReloadEquivHarness.verify`); and the list shows a full layout of the sections from before the change, with the
/// fold and the row patches since. Then the pointer leaves and the list must show the model.
/// One line per check: `EQUIV-FOLD-HELD case=... held=... full=N as_drawn=N twice=N result=pass|FAIL`.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5)))
struct SidebarFoldWhileChangeWaitsTests {
    typealias Place = ReloadEquivDoc.Place

    /// One case's list, the document as the list drew it, and the options it drew with.
    @MainActor struct Case {
        let name: String
        let h: ReloadEquivHarness
        /// The document as the list draws it while the change waits: the one from before the change, with the folds
        /// and the row patches since.
        var before: ReloadEquivDoc
        let options: SidebarLayoutOptions
        let motion: Bool?
        /// What the last fold counted: the reloads that laid out every row, and the folds spliced from the list's
        /// own copy of the group.
        var counted = (full: 0, asDrawn: 0)

        /// A list of 200 workspaces at rest, with Reduce Motion on: a fold shows in one step.
        init(_ name: String, seed: UInt64) async {
            self.name = name
            motion = Motion.reduceMotionOverride
            Motion.reduceMotionOverride = true
            h = ReloadEquivHarness(rows: 200, seed: seed)
            await h.warmUp()
            before = h.doc
            // As `checkLayout`: the options the list lays out with. Reading them writes nothing in the model: a
            // collapsed group keeps no member's row, so there is no kept set a read could forget.
            options = h.list.options(includeGap: true)
        }

        func end() {
            h.pointerOverRows = false
            h.window.close()
            Motion.reduceMotionOverride = motion
        }

        /// The first folded group with several members, and the first open group of its section with rows to spare.
        var groups: (folded: Place, open: Place)? {
            guard let folded = h.doc.groups({ $0.isCollapsed && $0.parent == nil && $0.workspaces.count > 1 }).first,
                  let open = h.doc.groups({ !$0.isCollapsed && $0.parent == nil && $0.workspaces.count > 4 })
                  .first(where: { $0.section == folded.section }) else { return nil }
            return (folded, open)
        }

        /// The pointer is over the rows and the document's change is set: true when the list holds it.
        func setUnderThePointer() -> Bool {
            h.pointerOverRows = true
            h.set()
            h.sidebar.renderNow()
            return h.list.holdsModelChange
        }

        /// Folds or opens the group at `place` (`was`: its place in the document from before the change): the user's
        /// click on its header, or (`byUser` false) a fold nobody in this window asked for.
        mutating func click(_ place: Place, was: Place, byUser: Bool = true) -> Bool {
            guard let id = h.doc.group(at: place)?.id, let collapsed = h.model.group(id)?.isCollapsed else { return false }
            // The counters are the process's; nothing else runs on the main actor between these two reads.
            _ = SidebarPerfCounters.report(reset: true)
            if byUser {
                h.model.noteUserIntent()
                h.model.send(.toggleCollapse(.group(id)))
            } else {
                _ = h.model.setGroupCollapsed(id, !collapsed)
            }
            h.sidebar.renderNow()
            let report = SidebarPerfCounters.report(reset: true)
            counted = (report["list_reloads_full"] ?? 0, report["group_folds_as_drawn"] ?? 0)
            let folded = h.model.group(id)?.isCollapsed ?? collapsed
            h.doc.updateGroup(at: place) { $0.isCollapsed = folded }
            before.updateGroup(at: was) { $0.isCollapsed = folded }
            return true
        }

        /// A new title for the workspace at `place` (`was`: its place in the document from before the change), as a
        /// row patch (`SidebarModel.patchWorkspaces`): no row moves and none changes height.
        mutating func retitle(_ place: Place, was: Place) -> Bool {
            guard var ws = h.doc.workspace(at: place), before.workspace(at: was)?.id == ws.id else { return false }
            ws.title += " renamed"
            h.doc.setWorkspace(ws, at: place)
            before.setWorkspace(ws, at: was)
            return h.model.patchWorkspaces([ws])
        }

        /// What is wrong with the list now, at `stage`. `folded`: the stage is a fold, which must have been spliced
        /// from the list's own copy of the group and must have laid out no full list.
        func check(_ stage: String, folded: Bool = true) async -> [String] {
            var failures: [String] = []
            let keys = h.list.displayed.rows.map(\.key)
            let twice = keys.count - Set(keys).count
            if twice > 0 { failures.append("\(stage): \(twice) row key(s) listed twice in the shown layout") }
            let held = h.list.holdsModelChange
            if !held { failures.append("\(stage): the change no longer waits: it showed under the pointer") }
            if folded, counted.full > 0 { failures.append("\(stage): the fold laid out every row (list_reloads_full \(counted.full))") }
            if folded, counted.asDrawn != 1 {
                failures.append("\(stage): the fold was not spliced from the list's own copy of the group (group_folds_as_drawn \(counted.asDrawn))")
            }
            // The index and the views; and, when nothing waits, a full layout of the model's sections.
            if let failure = await h.verify(stage) { failures.append(failure) }
            if held {
                // The check's layout shares no cache with the list, nor with an earlier check (a row was patched since).
                var fresh = options
                fresh.rowContents = RowContentCache()
                fresh.listRules = RustReplyCache<ListRule, ListReply>()
                let drawn = SidebarLayout.make(sections: before.sections, metrics: h.list.metrics, options: fresh)
                if let difference = h.difference(h.list.displayed, drawn, name: "the rows from before the change, as they are drawn now") {
                    failures.append("\(stage): \(difference)")
                }
            }
            print("EQUIV-FOLD-HELD case=\(name) stage=\"\(stage)\" held=\(held) full=\(folded ? "\(counted.full)" : "-") "
                + "as_drawn=\(folded ? "\(counted.asDrawn)" : "-") rows=\(keys.count) twice=\(twice) result=\(failures.isEmpty ? "pass" : "FAIL")")
            for failure in failures { print("EQUIV-FOLD-HELD FAIL case=\(name) \(failure)") }
            return failures
        }

        /// The pointer leaves the rows: the list shows the model.
        func letGo() async -> String? {
            h.pointerOverRows = false
            h.list.releaseHeldModelChangeIfPointerLeft()
            h.render()
            let failure = await h.verify("after the pointer left")
            print("EQUIV-FOLD-HELD case=\(name) stage=\"after the pointer left\" held=\(h.list.holdsModelChange) "
                + "result=\(failure == nil ? "pass" : "FAIL")")
            if let failure { print("EQUIV-FOLD-HELD FAIL case=\(name) \(failure)") }
            return failure
        }

        /// The change is set under the pointer and waits, and the list still shows the rows it drew: the control,
        /// before any fold, by this suite's own reference. False (recorded) when the control itself fails.
        func waits() async -> Bool {
            #expect(setUnderThePointer(), "the change waits while the pointer is over the rows")
            let control = await check("while the change waits", folded: false)
            if !control.isEmpty { Issue.record("CONTROL (not the fold): \(control.joined(separator: "\n"))") }
            return control.isEmpty
        }
    }

    /// Moves a late member of the open group (past the first rows, which carry the Cmd-1...9 marks) to the folded one.
    static func moveMember(_ c: Case, from open: Place, to folded: Place) -> Bool {
        let count = c.h.doc.group(at: open)?.workspaces.count ?? 0
        guard count > 4, let moved = c.h.doc.removeWorkspace(at: Place(section: open.section, node: open.node, member: count - 2)) else {
            return false
        }
        c.h.doc.updateGroup(at: folded) { $0.workspaces.insert(moved, at: 0) }
        return true
    }

    /// As `moveMember`, and a member of the folded group goes to the open one in the moved row's place: each group
    /// holds as many rows as before.
    static func swapMembers(_ c: Case, _ open: Place, _ folded: Place) -> Bool {
        let count = c.h.doc.group(at: open)?.workspaces.count ?? 0
        guard count > 4, (c.h.doc.group(at: folded)?.workspaces.count ?? 0) > 1,
              let joins = c.h.doc.removeWorkspace(at: Place(section: open.section, node: open.node, member: count - 2)),
              let leaves = c.h.doc.removeWorkspace(at: Place(section: folded.section, node: folded.node, member: 1)) else { return false }
        c.h.doc.updateGroup(at: folded) { $0.workspaces.insert(joins, at: 0) }
        c.h.doc.updateGroup(at: open) { $0.workspaces.insert(leaves, at: count - 2) }
        return true
    }

    // The wrong rows: the group's count is as it was, so the rule spliced the model's members into the rows drawn.
    @Test func aGroupOpenedWhileOneRowJoinsItAndAnotherLeavesDrawsEachRowOnce() async {
        var c = await Case("joins_and_leaves_folded", seed: 0x5EED_F021)
        defer { c.end() }
        guard let (folded, open) = c.groups, Self.swapMembers(c, open, folded) else {
            Issue.record("the fixture has no folded group beside an open one")
            return
        }
        guard await c.waits() else { return }
        // The header of the folded group is clicked: it opens with the members the list drew it with.
        let opened = c.click(folded, was: folded)
        #expect(opened, "the folded group is in the document")
        var failures = await c.check("opened while the change waits")
        // And the open group, which the model holds with the other row, folds and opens with its own.
        let folds = c.click(open, was: open)
        failures += await c.check("the other group folded while the change waits")
        let opens = c.click(open, was: open)
        #expect(folds && opens, "the open group is in the document")
        failures += await c.check("the other group opened again while the change waits")
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
        let after = await c.letGo()
        #expect(after == nil, "\(after ?? "")")
    }

    // The count moved: the rule refused, and the click showed the waiting change with a layout of every row.
    @Test func aGroupOpenedWhileAMemberMovesIntoItStillWaits() async {
        var c = await Case("member_into_folded", seed: 0x5EED_F01D)
        defer { c.end() }
        guard let (folded, open) = c.groups, Self.moveMember(c, from: open, to: folded) else {
            Issue.record("the fixture has no folded group beside an open one")
            return
        }
        guard await c.waits() else { return }
        let opened = c.click(folded, was: folded)
        #expect(opened, "the folded group is in the document")
        let failures = await c.check("opened while the move waits")
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
        let after = await c.letGo()
        #expect(after == nil, "\(after ?? "")")
    }

    @Test func aGroupOpenedWhileATopLevelRowMovesIntoItStillWaits() async {
        var c = await Case("top_level_into_folded", seed: 0x5EED_F01E)
        defer { c.end() }
        let active = c.h.model.activeWorkspaceID
        // The last top-level row above the folded group: past the first rows, which carry the Cmd-1...9 marks.
        guard let (folded, _) = c.groups,
              let loose = c.h.doc.looseRows().last(where: { place in
                  guard place.section == folded.section, place.node < folded.node, let ws = c.h.doc.workspace(at: place) else { return false }
                  return ws.id != active && !ws.isArchived
              }),
              let moved = c.h.doc.removeWorkspace(at: loose) else {
            Issue.record("the fixture has no top-level row above a folded group")
            return
        }
        // The row left a node before the group's: the group's node is one up in the document now.
        let group = Place(section: folded.section, node: folded.node - 1)
        c.h.doc.updateGroup(at: group) { $0.workspaces.insert(moved, at: 0) }
        guard await c.waits() else { return }
        let opened = c.click(group, was: folded)
        #expect(opened, "the folded group is in the document")
        let failures = await c.check("opened while the move waits")
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
        let after = await c.letGo()
        #expect(after == nil, "\(after ?? "")")
    }

    @Test func aGroupOpenedByAnotherClientWhileAMemberMovesIntoItStillWaits() async {
        var c = await Case("member_into_folded_by_another", seed: 0x5EED_F020)
        defer { c.end() }
        guard let (folded, open) = c.groups, Self.moveMember(c, from: open, to: folded) else {
            Issue.record("the fixture has no folded group beside an open one")
            return
        }
        guard await c.waits() else { return }
        // The fold arrives as another client's does: no click in this window.
        let opened = c.click(folded, was: folded, byUser: false)
        #expect(opened, "the folded group is in the document")
        let failures = await c.check("opened by another client while the move waits")
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
        let after = await c.letGo()
        #expect(after == nil, "\(after ?? "")")
    }

    @Test func aGroupFoldedAndOpenedWhileItsMemberLeavesStillWaits() async {
        var c = await Case("fold_and_open_source", seed: 0x5EED_F01F)
        defer { c.end() }
        guard let (folded, open) = c.groups, Self.moveMember(c, from: open, to: folded) else {
            Issue.record("the fixture has no folded group beside an open one")
            return
        }
        guard await c.waits() else { return }
        // The open group, which the model already holds without the row, is folded and opened again.
        let folds = c.click(open, was: open)
        var failures = await c.check("folded while the move waits")
        let opens = c.click(open, was: open)
        #expect(folds && opens, "the open group is in the document")
        failures += await c.check("opened again while the move waits")
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
        let after = await c.letGo()
        #expect(after == nil, "\(after ?? "")")
    }

    // A row the waiting change moved one place down in its group is patched: the list's own copy of the group, which
    // lists it at the old place, takes the patch, so the fold that draws the row again draws its new title.
    @Test func aMemberPatchedWhileAChangeWaitsKeepsItsNewTitleThroughAFold() async {
        var c = await Case("patched_then_folded", seed: 0x5EED_F022)
        defer { c.end() }
        guard let (folded, open) = c.groups, let count = c.h.doc.group(at: open)?.workspaces.count, count > 6,
              let moved = c.h.doc.removeWorkspace(at: Place(section: folded.section, node: folded.node, member: 0)) else {
            Issue.record("the fixture has no folded group beside an open one")
            return
        }
        // A member of the folded group goes to the top of the open one: every member of the open group is one down.
        c.h.doc.updateGroup(at: open) { $0.workspaces.insert(moved, at: 0) }
        guard await c.waits() else { return }
        func member(_ index: Int) -> (now: Place, was: Place) {
            (Place(section: open.section, node: open.node, member: index + 1), Place(section: open.section, node: open.node, member: index))
        }
        // One member is patched while its row is drawn, another while the group is folded.
        let (first, second) = (member(count - 2), member(count - 3))
        let patched = c.retitle(first.now, was: first.was)
        var failures = await c.check("a member patched while the move waits", folded: false)
        let folds = c.click(open, was: open)
        failures += await c.check("folded while the move waits")
        let patchedFolded = c.retitle(second.now, was: second.was)
        #expect(patched && patchedFolded, "the model takes the patches in place")
        let opens = c.click(open, was: open)
        #expect(folds && opens, "the open group is in the document")
        failures += await c.check("opened again, both members patched")
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
        let after = await c.letGo()
        #expect(after == nil, "\(after ?? "")")
    }
}
