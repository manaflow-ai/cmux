#if os(iOS) && DEBUG
import CmuxMobileModel
import CmuxMobileSupport
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-18: menus make him "chase" their options. The Workspaces list's inline task
/// composer re-runs on each letter typed, and its folder chip listed the Mac's recent folders,
/// which agents at work reorder several times a second; its attach, model, effort, Mac and folder
/// menus were built inline in it, so each letter and each publish rebuilt them under the finger.
/// They are built again now only when what they show changes (`InlineComposerMenus`).
@MainActor
@Suite(.serialized) struct InlineComposerMenusStillTests {
    private static let menus = ["attach", "agent", "folder"]

    private func settle(_ seconds: TimeInterval = 0.4) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// This test's composer's menus only: other suites' composers count under their own creators.
    private func counts(_ creator: WorkspaceCreator) -> [String: Int] {
        let prefix = InlineTaskComposer.probe(creator)
        return Dictionary(uniqueKeysWithValues: Self.menus.map { ($0, MenuBuildProbe.count("\(prefix).\($0)")) })
    }

    /// The inline composer, open (as a tap opens it: its menus drawn), on the mock Macs; its agents load.
    private func openComposer(expanded: Bool = true) throws -> (AppStore, WorkspaceCreator, UIWindow) {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        try #require(creator.taskMac(for: creator.taskDraft) != nil, "the mock has no Mac that takes tasks")
        let composer = InlineTaskComposer(creator: creator, sameNames: MacNameDisambiguation(creator.availableMacs),
                                          composeOpen: false, expanded: .constant(expanded))
        let controller = UIHostingController(rootView: composer)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        settle(1.5)
        // Opening ends when the row stops running (a first frame can land late on a busy simulator):
        // the counts start from there.
        let place = "\(InlineTaskComposer.probe(creator)).place"
        var last = -1
        for _ in 0 ..< 20 where MenuBuildProbe.count(place) != last {
            last = MenuBuildProbe.count(place)
            settle(0.3)
        }
        return (store, creator, window)
    }

    @Test func typingAndAgentsAtWorkDoNotRebuildItsMenus() throws {
        let (store, creator, window) = try openComposer()
        defer { window.isHidden = true }
        let before = counts(creator)
        let placeBefore = MenuBuildProbe.count("\(InlineTaskComposer.probe(creator)).place")
        for (name, count) in before {
            try #require(count > 0, "the open composer never built its \(name) menu")
        }
        let mac = try #require(store.workspace(id: "ws-web")?.macID)
        // The folder the task starts in is the one the chip showed when it opened.
        let folder = creator.taskFolder(for: creator.taskDraft, on: mac)
        for tick in 1 ... 20 {
            creator.taskDraft.prompt += "x"
            var row = try #require(store.workspace(id: tick % 2 == 0 ? "ws-web" : "ws-ghostty"))
            row.lastActivityAt = Date().addingTimeInterval(Double(tick))
            store.updateWorkspaces(macID: mac, rows: [row])
            settle(0.05)
        }
        settle()
        #expect(creator.taskFolder(for: creator.taskDraft, on: mac) == folder,
                "the task's folder moved with the Mac's activity while the composer was open")
        // The Mac and folder row's own runs, to tell a rebuilt row from a menu rebuilt under it.
        let place = MenuBuildProbe.count("\(InlineTaskComposer.probe(creator)).place") - placeBefore
        let seen = InlineComposerPlaceMenus.seen[InlineTaskComposer.probe(creator), default: []].suffix(3)
        for (name, count) in counts(creator) {
            #expect(count == before[name],
                    "\(name) was built \(count - before[name, default: 0]) more times over 20 letters typed and 20 publishes of agents at work (the Mac and folder row ran \(place) more times; its last models: \(seen.joined(separator: " | ")))")
        }
    }

    /// At rest the capsule leads with + (Aziz, 2026-12-21: in place of the agent's mark), the same
    /// attach menu: built there, and as still under agents at work; an attachment updates it.
    @Test func theCapsulesPlusIsBuiltAtRestAndHoldsStill() throws {
        let (store, creator, window) = try openComposer(expanded: false)
        defer { window.isHidden = true }
        let attach = "\(InlineTaskComposer.probe(creator)).attach"
        let built = MenuBuildProbe.count(attach)
        try #require(built > 0, "the capsule at rest has no attach menu")
        #expect(MenuBuildProbe.count("\(InlineTaskComposer.probe(creator)).agent") == 0, "the model menu is the open card's")
        let mac = try #require(store.workspace(id: "ws-web")?.macID)
        for tick in 1 ... 20 {
            var row = try #require(store.workspace(id: tick % 2 == 0 ? "ws-web" : "ws-ghostty"))
            row.lastActivityAt = Date().addingTimeInterval(Double(tick))
            store.updateWorkspaces(macID: mac, rows: [row])
            settle(0.05)
        }
        settle()
        #expect(MenuBuildProbe.count(attach) == built, "agents at work rebuilt the capsule's + menu")
    }

    /// What a menu shows still updates it: picking another agent rebuilds the model menu.
    @Test func aPickRebuildsTheModelMenu() throws {
        let (_, creator, window) = try openComposer()
        defer { window.isHidden = true }
        let agent = "\(InlineTaskComposer.probe(creator)).agent"
        let built = MenuBuildProbe.count(agent)
        try #require(built > 0, "the open composer never built its model menu")
        creator.taskDraft.picks = [TaskAgentPick(harness: "codex", name: "Codex", family: "codex")]
        settle()
        #expect(MenuBuildProbe.count(agent) > built, "the pick changed the chip and the model menu was not built again")
    }
}
#endif
