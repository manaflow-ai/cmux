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
    private static let menus = ["attach", "agent", "mac", "folder"]

    private func settle(_ seconds: TimeInterval = 0.4) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// This test's composer's menus only: other suites' composers count under their own creators.
    private func counts(_ creator: WorkspaceCreator) -> [String: Int] {
        let prefix = InlineTaskComposer.probe(creator)
        return Dictionary(uniqueKeysWithValues: Self.menus.map { ($0, MenuBuildProbe.count("\(prefix).\($0)")) })
    }

    /// The inline composer, open (as a tap opens it: its menus drawn), on the mock Macs; its agents load.
    private func openComposer() throws -> (AppStore, WorkspaceCreator, UIWindow) {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        try #require(creator.taskMac(for: creator.taskDraft) != nil, "the mock has no Mac that takes tasks")
        let composer = InlineTaskComposer(creator: creator, sameNames: MacNameDisambiguation(creator.availableMacs),
                                          composeOpen: false, expanded: .constant(true))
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

    /// The attach, model and effort menus' view is the same bytes for two equal readings, each worked out
    /// anew as a letter typed does: SwiftUI can compare the bytes instead of asking `==`, and then built
    /// the menus again on every letter (2 of 6 runs of the test above, 2026-12-24).
    @Test func equalReadingsGiveTheMenusTheSameBytes() {
        func model(_ title: String) -> InlineComposerMenusModel {
            let levels = ["low", "high"].map { AgentSettingChoice(id: $0, name: $0.capitalized) }
            return InlineComposerMenusModel(
                agents: .idle, sending: false, photosFull: false, filesFull: false, pasteboardHasImages: false,
                attachmentSummary: "", chipTitle: title, startModels: ["claude": title, "codex": title],
                effort: .init(levels: levels, current: "high", title: "High"))
        }
        func bytes(_ view: InlineComposerMenus) -> [UInt8] { withUnsafeBytes(of: view) { Array($0) } }
        let kept = InlineComposerMenusModel.Kept()
        let actions = InlineComposerMenuActions()
        let first = InlineComposerMenus(reading: kept.reading(model("A model with a long name")), actions: actions)
        let again = InlineComposerMenus(reading: kept.reading(model("A model with a long name")), actions: actions)
        #expect(bytes(first) == bytes(again), "an equal reading gave the menus different bytes")
        let changed = InlineComposerMenus(reading: kept.reading(model("Another model")), actions: actions)
        #expect(bytes(first) != bytes(changed) && first != changed, "a changed reading did not reach the menus")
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

    /// The device picker stays in the open composer whatever the team's Macs are doing: one Mac,
    /// several, or all but one offline (Aziz, 2026-12-22: it was gone with one Mac online).
    @Test func theDevicePickerIsThereWithOneSeveralAndOfflineMacs() throws {
        for (online, only) in [(["mac-studio"], true), (["mac-studio", "mbp"], false), (["mac-studio"], false)] {
            let store = AppStore.mock()
            store.teams[0].macs = store.teams[0].macs.filter { !only || $0.id == "mac-studio" }.map {
                var mac = $0
                mac.isOnline = online.contains(mac.id)
                return mac
            }
            let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
            let composer = InlineTaskComposer(creator: creator, sameNames: MacNameDisambiguation(creator.availableMacs),
                                              composeOpen: false, expanded: .constant(true))
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            window.rootViewController = UIHostingController(rootView: composer)
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            settle(1)
            let model = InlineTaskComposer.placeModel(creator, sameNames: MacNameDisambiguation(creator.availableMacs))
            #expect(MenuBuildProbe.count("\(InlineTaskComposer.probe(creator)).mac") > 0, "no device picker with \(online), only: \(only)")
            #expect(model.macs.count == (only ? 1 : 2))
            #expect(model.macs.filter { $0.unavailable != nil }.map(\.id) == (only || online.count == 2 ? [] : ["mbp"]))
            #expect(model.macs.compactMap(\.unavailable) == (only || online.count == 2 ? [] : ["Offline"]))
        }
        #expect(TaskMacStateText(state: .offline(.sleep)).words == "Offline · Asleep")
        #expect(TaskMacStateText(state: .notConnected).words == "Not connected" && TaskMacStateText(state: .noAgents).words == "No agents set up")
    }
}
#endif
