#if os(iOS) && DEBUG
import CmuxMobileModel
import CmuxMobileSupport
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-18: menus make him "chase" their options. New Task and its Task Options read the
/// Mac's folders, which follow its activity (the newest workspace's folder first), so every
/// publish of agents at work ran them again and built their menus again, open or not: Attach,
/// Agents (which stays open while agents are toggled) and the Folder menu, whose rows changed
/// order under the finger. Both read where the task runs through a snapshot (`TaskComposerRoute`).
@MainActor
@Suite(.serialized) struct TaskComposerMenusStillTests {
    /// Takes tasks with a folder, as a Mac with an agent set up does.
    @MainActor final class TaskBackend: WorkspaceCreationBackend {
        func canCreate(on macID: String) -> Bool { true }
        func options(on macID: String) -> WorkspaceCreationOptions {
            WorkspaceCreationOptions(directories: true, agents: [""], browser: true)
        }
        func create(_ request: NewWorkspaceRequest, placeholder: Workspace) async throws -> Workspace { placeholder }
    }

    private func settle(_ seconds: TimeInterval = 0.4) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func fixture() throws -> (AppStore, WorkspaceCreator, [String]) {
        let store = AppStore.mock(tabMemory: .inMemory())
        let creator = WorkspaceCreator(store: store, backend: TaskBackend(),
                                       defaults: try #require(UserDefaults(suiteName: "t116.\(UUID().uuidString)")))
        let mac = try #require(creator.taskMacs.first, "no Mac takes tasks")
        // Two workspaces in two folders on the task's Mac: agents at work in each in turn swap
        // which folder is newest, as two agents at work do.
        let busy = store.workspaces.filter { $0.macID == mac.id && !$0.directory.isEmpty }
        let ids = Array(Dictionary(grouping: busy, by: \.directory).values.compactMap(\.first?.id).prefix(2))
        try #require(ids.count == 2, "the mock Mac has fewer than two folders")
        creator.taskDraft.prompt = "Fix the login bug"
        return (store, creator, ids)
    }

    /// One publish of agents at work: `ids[tick % 2]` gets the newest activity.
    private func agentsWork(_ store: AppStore, _ ids: [String], tick: Int) throws {
        var row = try #require(store.workspace(id: ids[tick % 2]))
        row.lastActivityAt = Date().addingTimeInterval(Double(1000 + tick))
        store.updateWorkspaces(macID: row.macID, rows: [row])
    }

    private func expectStill(_ store: AppStore, _ ids: [String], _ menus: [String], _ screen: some View) throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: screen)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        settle(1.0)
        for menu in menus { #expect(MenuBuildProbe.count(menu) > 0, "\(menu) was never built") }
        let before = menus.map(MenuBuildProbe.count)
        for tick in 1 ... 20 {
            try agentsWork(store, ids, tick: tick)
            settle(0.05)
        }
        settle()
        // At most once: the first publish can settle a state the screen reads once (it was once
        // per publish before, 19 and 20 of 20).
        for (menu, built) in zip(menus, before) {
            #expect(MenuBuildProbe.count(menu) <= built + 1,
                    "\(menu) was built \(MenuBuildProbe.count(menu) - built) more times over 20 publishes of agents at work")
        }
    }

    @Test func newTaskMenusHoldStill() throws {
        let (store, creator, ids) = try fixture()
        try expectStill(store, ids, ["taskComposer.attach", "taskComposer.agents"],
                        TaskComposerScreen(creator: creator, sameNames: MacNameDisambiguation([MacDevice]()), started: { _ in }, close: {}))
    }

    @Test func taskOptionsFolderMenuHoldsStill() throws {
        let (store, creator, ids) = try fixture()
        try expectStill(store, ids, ["taskComposer.folder"],
                        TaskComposerOptionsSheet(creator: creator, sameNames: MacNameDisambiguation([MacDevice]()), sent: nil, blocker: nil))
    }

    /// The control: the Folder menu still follows a change it shows (a folder that is new on the Mac).
    @Test func aNewFolderStillReachesTheFolderMenu() throws {
        let (store, creator, ids) = try fixture()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: TaskComposerOptionsSheet(
            creator: creator, sameNames: MacNameDisambiguation([MacDevice]()), sent: nil, blocker: nil))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        settle(1.0)
        let before = MenuBuildProbe.count("taskComposer.folder")
        var row = try #require(store.workspace(id: ids[0]))
        row.directory = "~/Development/brand-new-folder"
        row.lastActivityAt = Date().addingTimeInterval(5000)
        store.updateWorkspaces(macID: row.macID, rows: [row])
        settle()
        #expect(MenuBuildProbe.count("taskComposer.folder") > before, "a new folder never reached the Folder menu")
    }
}
#endif
