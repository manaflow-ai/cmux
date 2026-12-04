import Foundation
import Testing
@testable import CmuxMobileModel

/// A workspace group's fold is this phone's own (Aziz, 2026-12-04: "ensure that workspace group
/// collapsing / expanding doesn't do the same to the Mac, they're independent and are just modes of
/// viewing the same data"). Collapsing or expanding on the phone sends nothing and can't fail, so
/// it never shows a "Couldn't expand …" toast. The Mac's fold never changes the phone's, and the
/// phone's survives a relaunch.
@MainActor
@Suite struct WorkspaceGroupFoldsTests {
    typealias Recorder = WorkspaceGroupCreatorTests.Recorder

    let red = MacWorkspaceGroup(id: "grp_r", name: "Red", color: "red")

    private func rows(mac: String, group: MacWorkspaceGroup?) -> [Workspace] {
        ["a", "b", "c"].enumerated().map { index, id in
            var ws = Workspace(id: id, macID: mac, title: id.uppercased(), directory: "~", tabs: [], lastActivityAt: Date())
            ws.sidebarIndex = index
            if id != "a" { ws.group = group }
            return ws
        }
    }

    private func setup(folds: WorkspaceGroupFolds = .inMemory()) -> (AppStore, WorkspaceCreator, Recorder, String) {
        let store = AppStore.mock(tabMemory: .inMemory(), groupFolds: folds)
        let now = Date(timeIntervalSince1970: 1_000)
        store.now = { now }
        let mac = store.activeTeam!.macs.first { $0.isOnline }!
        store.workspaces = rows(mac: mac.id, group: red)
        let recorder = Recorder()
        recorder.known = [red]
        let defaults = UserDefaults(suiteName: "folds-\(UUID().uuidString)")!
        return (store, WorkspaceCreator(store: store, backend: recorder, defaults: defaults), recorder, mac.id)
    }

    private func ws(_ store: AppStore, _ id: String) -> Workspace { store.workspaces.first { $0.id == id }! }

    /// The Mac's rows with `red` folded as the Mac holds it (`collapsed`), through the whole list
    /// (`replaceWorkspaces`) or the live path (`updateWorkspaces`).
    private func macSends(_ store: AppStore, mac: String, collapsed: Bool, live: Bool) {
        var group = red
        group.isCollapsed = collapsed
        let rows = store.workspaces.filter { $0.macID == mac }.map { ws -> Workspace in
            var ws = ws
            if ws.group?.id == red.id { ws.group = group }
            return ws
        }
        if live { store.updateWorkspaces(macID: mac, rows: rows) } else { store.replaceWorkspaces(macID: mac, with: rows) }
    }

    /// Collapse and expand show at once and send nothing, so even with the Mac's channel closed
    /// nothing fails and nothing is said (the "Couldn't expand …" toast).
    @Test func aFoldStaysOnThisPhoneAndCannotFail() async {
        let (store, creator, recorder, mac) = setup()
        recorder.fail = "daemon channel closed"
        var failures: [String] = []
        creator.onManageFailure = { _, what, _ in failures.append(what) }
        creator.setGroupCollapsed(red, on: mac, true)
        #expect(ws(store, "b").group?.isCollapsed == true && ws(store, "c").group?.isCollapsed == true)
        await creator.settle()
        creator.setGroupCollapsed(ws(store, "b").group!, on: mac, false)
        await creator.settle()
        #expect(ws(store, "b").group?.isCollapsed == false && ws(store, "c").group?.isCollapsed == false)
        creator.setAllGroupsCollapsed(on: mac, true)
        creator.collapseOtherGroups(keeping: ws(store, "b").group!, on: mac)
        await creator.settle()
        #expect(recorder.calls.isEmpty, "a fold went to the Mac: \(recorder.calls)")
        #expect(failures.isEmpty, "a fold said it failed: \(failures)")
    }

    /// The Mac folds or opens the group in its sidebar: the phone keeps its own fold, through the
    /// whole list and the live path alike, however long after the phone's tap settled.
    @Test(arguments: [false, true]) func theMacsFoldNeverChangesThePhones(live: Bool) async {
        let (store, creator, _, mac) = setup()
        var now = Date(timeIntervalSince1970: 1_000)
        store.now = { now }
        creator.setGroupCollapsed(red, on: mac, true)
        await creator.settle()
        macSends(store, mac: mac, collapsed: false, live: live)
        #expect(ws(store, "b").group?.isCollapsed == true, "the Mac's open group opened the phone's")
        now += 3_600
        macSends(store, mac: mac, collapsed: false, live: live)
        #expect(ws(store, "b").group?.isCollapsed == true)

        creator.setGroupCollapsed(ws(store, "b").group!, on: mac, false)
        await creator.settle()
        now += 3_600
        macSends(store, mac: mac, collapsed: true, live: live)
        #expect(ws(store, "b").group?.isCollapsed == false, "the Mac's fold folded the phone's group")
        #expect(ws(store, "c").group?.isCollapsed == false)
    }

    /// A color edit the Mac refuses goes back to the Mac's group under the fold the phone shows
    /// now: a fold made while the edits were out stays, and a refusal that changes nothing else
    /// says nothing.
    @Test func aRefusedEditKeepsTheFoldAndSaysNothingForIt() async {
        let (store, creator, recorder, mac) = setup()
        recorder.holds = true
        recorder.fail = "daemon channel closed"
        var failures: [String] = []
        creator.onManageFailure = { _, what, _ in failures.append(what) }
        creator.setGroupColor(red, on: mac, .blue)
        creator.setGroupColor(ws(store, "b").group!, on: mac, .red)
        creator.setGroupCollapsed(ws(store, "b").group!, on: mac, true)
        for _ in 0..<2 {
            await recorder.waitHeld(1)
            recorder.held.removeFirst().resume()
        }
        await creator.settle()
        #expect(ws(store, "b").group?.color == "red")
        #expect(ws(store, "b").group?.isCollapsed == true && ws(store, "c").group?.isCollapsed == true, "the refusal opened the fold")
        #expect(failures.isEmpty, "a refusal that changed nothing said so: \(failures)")
    }

    /// A group this phone has never seen starts as the Mac shows it (the classic app's rule,
    /// `MobileWorkspaceGroupCollapseStore`), and keeps that when the Mac later changes its own.
    @Test func aNewGroupStartsAsTheMacShowsIt() {
        let (store, _, _, mac) = setup()
        var folded = MacWorkspaceGroup(id: "grp_new", name: "New", color: "blue", isCollapsed: true)
        var list = store.workspaces.filter { $0.macID == mac }
        list[0].group = folded
        store.replaceWorkspaces(macID: mac, with: list)
        #expect(ws(store, "a").group?.isCollapsed == true)
        #expect(ws(store, "b").group?.isCollapsed == false, "Red, seen open first, folded")

        folded.isCollapsed = false
        list = store.workspaces.filter { $0.macID == mac }
        list[0].group = folded
        store.replaceWorkspaces(macID: mac, with: list)
        #expect(ws(store, "a").group?.isCollapsed == true, "the Mac's later change reached the phone")
    }

    /// An empty group's header (the Mac lists the group, no row holds it) shows the phone's fold
    /// too: the Mac's until the phone folds or opens it.
    @Test func anEmptyGroupsHeaderShowsThePhonesFold() {
        let (store, creator, recorder, mac) = setup()
        recorder.known = [red, MacWorkspaceGroup(id: "grp_e", name: "Empty", color: "blue", isCollapsed: true)]
        #expect(creator.emptyGroups(on: mac).map(\.isCollapsed) == [true])
        store.groupFolds.set(macID: mac, groupID: "grp_e", collapsed: false)
        #expect(creator.emptyGroups(on: mac).map(\.isCollapsed) == [false], "the Mac's fold showed over the phone's")
    }

    /// Kill and relaunch: the next launch's store shows the fold the phone chose, whatever the
    /// Mac's list says.
    @Test func aFoldSurvivesARelaunch() {
        let defaults = UserDefaults(suiteName: "folds-relaunch-\(UUID().uuidString)")!
        let (store, creator, _, mac) = setup(folds: WorkspaceGroupFolds(defaults: defaults))
        creator.setGroupCollapsed(red, on: mac, true)
        #expect(ws(store, "b").group?.isCollapsed == true)

        let relaunched = AppStore.mock(tabMemory: .inMemory(), groupFolds: WorkspaceGroupFolds(defaults: defaults))
        relaunched.replaceWorkspaces(macID: mac, with: rows(mac: mac, group: red))
        #expect(relaunched.workspaces.first { $0.id == "b" }?.group?.isCollapsed == true)
        #expect(relaunched.workspaces.first { $0.id == "c" }?.group?.isCollapsed == true)
    }

    /// Two Macs can name a group the same: each Mac's group folds on its own.
    @Test func foldsAreKeptPerMac() {
        let folds = WorkspaceGroupFolds.inMemory()
        folds.set(macID: "m1", groupID: "grp_r", collapsed: true)
        var list = rows(mac: "m1", group: red) + rows(mac: "m2", group: red)
        folds.apply(to: &list)
        #expect(list.filter { $0.macID == "m1" && $0.group != nil }.allSatisfy { $0.group?.isCollapsed == true })
        #expect(list.filter { $0.macID == "m2" && $0.group != nil }.allSatisfy { $0.group?.isCollapsed == false })
        #expect(folds.isCollapsed(macID: "m2", groupID: "grp_r") == false)
    }
}
