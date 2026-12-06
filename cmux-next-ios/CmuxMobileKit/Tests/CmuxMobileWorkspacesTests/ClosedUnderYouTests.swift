import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

#if os(iOS)
import CmuxMobileAgentChat
import SwiftUI

/// T50 (Aziz, 2026-12-05): "when a tab I'm using or workspace I'm using closes while I'm using it on
/// the iOS app, handle it gracefully in the UX". A close the Mac said (`AppStore.noteClosed`) lands
/// at once and says so; a tab or workspace only missing (a reconnect, a Mac asleep) is held.
@MainActor @Suite(.serialized) struct ClosedUnderYouTests {
    static let mac = "mac-studio"

    @MainActor final class Terminal: TerminalTabContent {
        var closed: [String] = []
        var unsent: [String: String] = [:]
        func page(for tab: WorkspaceTab, in workspace: Workspace, context: TerminalTabContext) -> AnyView { AnyView(EmptyView()) }
        func card(for tab: WorkspaceTab, in workspace: Workspace) -> AnyView { AnyView(EmptyView()) }
        func unsentText(for tabID: String) -> String? { unsent[tabID] }
        func tabClosed(_ tabID: String) { closed.append(tabID) }
    }

    struct Rig {
        let store: AppStore
        let source: WorkspaceTabsSource
        let clock: GridTestClock
        let terminal: Terminal
        let exits: Box
    }

    final class Box { var count = 0 }

    static func rig(_ workspaceID: String = "ws-cmux", on tab: String = "t-zsh", layout: WorkspaceLayout? = nil) -> Rig {
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        store.macConnection[mac] = .connected
        if let layout, let index = store.workspaces.firstIndex(where: { $0.id == workspaceID }) {
            store.workspaces[index].layout = layout
        }
        let clock = GridTestClock()
        let terminal = Terminal()
        let source = WorkspaceTabsSource(store: store, workspaceID: workspaceID, terminal: terminal,
                                         sessions: AgentSessionDirectory(), clock: clock)
        source.drafts = nil
        source.dismissKeyboard = {}
        let exits = Box()
        source.exit = { exits.count += 1 }
        source.opened()
        source.activate(tab)
        source.refreshTabs()
        return Rig(store: store, source: source, clock: clock, terminal: terminal, exits: exits)
    }

    /// The Mac's list with `tabs` gone from `workspaceID` (or the workspace gone).
    static func publish(_ store: AppStore, without tabs: Set<String> = [], in workspaceID: String = "ws-cmux",
                        dropping workspace: Bool = false) {
        var rows = store.workspaces.filter { $0.macID == mac }
        if workspace {
            rows.removeAll { $0.id == workspaceID }
        } else if let index = rows.firstIndex(where: { $0.id == workspaceID }) {
            rows[index].tabs.removeAll { tabs.contains($0.id) }
        }
        store.replaceWorkspaces(macID: mac, with: rows)
    }

    static func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func aTabTheMacClosesLandsAtOnceAndSaysSo() async {
        let rig = Self.rig()
        rig.store.noteClosed(macID: Self.mac, tabs: ["t-zsh": "ws-cmux"], workspaces: [])
        Self.publish(rig.store, without: ["t-zsh"])
        rig.source.refreshTabs()
        // No 10 s hold on a stale frame: its neighbour now.
        #expect(rig.source.activeTabID == "t-docs")
        #expect(!rig.source.tabs.map(\.id).contains("t-zsh"))
        #expect(rig.source.closeNotice?.text == "“zsh” was closed on Aziz's Mac Studio")
        #expect(rig.source.closeNotice?.draft == nil)
        #expect(rig.exits.count == 0)
        // Its host goes at once (attach, size claim, reattach), not after the grace.
        await Self.settle()
        #expect(rig.terminal.closed == ["t-zsh"])
    }

    @Test func aTabOnlyMissingIsHeldThenLetGoWithANotice() async {
        let rig = Self.rig()
        Self.publish(rig.store, without: ["t-zsh"])
        rig.source.refreshTabs()
        #expect(rig.source.activeTabID == "t-zsh", "a list that only lacks it moves nothing")
        #expect(rig.source.closeNotice == nil)
        await Self.settle()
        rig.clock.advance(by: WorkspaceTabsSource.selectionHoldGrace)
        await Self.settle()
        #expect(rig.source.activeTabID == "t-docs")
        #expect(rig.source.closeNotice?.reason == .gone)
        #expect(rig.source.closeNotice?.text == "“zsh” is no longer on Aziz's Mac Studio")
    }

    @Test func aDisconnectIsNotAClose() async {
        let rig = Self.rig()
        rig.store.macConnection[Self.mac] = .failed("The Mac is asleep.")
        Self.publish(rig.store, without: ["t-zsh"])
        rig.source.refreshTabs()
        await Self.settle()
        rig.clock.advance(by: .seconds(600))
        await Self.settle()
        #expect(rig.source.activeTabID == "t-zsh")
        #expect(rig.source.closeNotice == nil)
        #expect(rig.terminal.closed.isEmpty, "its host stays for the reconnect")
        // The workspace missing too, while the Mac is away: the screen stays.
        Self.publish(rig.store, dropping: true)
        rig.source.refreshTabs()
        await Self.settle()
        rig.clock.advance(by: .seconds(600))
        await Self.settle()
        #expect(rig.exits.count == 0)
        #expect(!rig.source.tabs.isEmpty, "never a blank page")
    }

    @Test func unsentTerminalTextIsOfferedBack() async {
        let rig = Self.rig()
        rig.terminal.unsent["t-zsh"] = "npm run deploy"
        rig.store.noteClosed(macID: Self.mac, tabs: ["t-zsh": "ws-cmux"], workspaces: [])
        Self.publish(rig.store, without: ["t-zsh"])
        rig.source.refreshTabs()
        #expect(rig.source.closeNotice?.draft == "npm run deploy")
        #expect(rig.source.closeNotice?.actionTitle == "Copy Text")
        #expect(rig.source.closeNotice?.lifetime == nil, "kept until the person copies or dismisses it")
        #expect(rig.source.closeNoticePage != nil, "shown as the page's top toast")
    }

    @Test func aChatsUnsentReplyIsOfferedBack() async {
        let rig = Self.rig(on: "t-claude")
        rig.source.surface("t-claude").text = "yes, go ahead and ship it"
        rig.store.noteClosed(macID: Self.mac, tabs: ["t-claude": "ws-cmux"], workspaces: [], exited: ["t-claude"])
        Self.publish(rig.store, without: ["t-claude"])
        rig.source.refreshTabs()
        #expect(rig.source.activeTabID == "t-zsh")
        #expect(rig.source.closeNotice?.draft == "yes, go ahead and ship it")
        #expect(rig.source.closeNotice?.text == "“Claude” closed when its process exited")
    }

    @Test func aTabThisPhoneClosedSaysNothing() async {
        let rig = Self.rig()
        rig.source.dropClosedTabs(["t-zsh"])
        rig.store.noteClosed(macID: Self.mac, tabs: ["t-zsh": "ws-cmux"], workspaces: [])
        Self.publish(rig.store, without: ["t-zsh"])
        rig.source.refreshTabs()
        #expect(rig.source.closeNotice == nil)
    }

    @Test func aClosedWorkspaceLeavesAtOnceAndItsRowGoesAfter() async {
        let rig = Self.rig()
        let tabs = Dictionary(uniqueKeysWithValues: (rig.store.workspace(id: "ws-cmux")?.tabs ?? []).map { ($0.id, "ws-cmux") })
        rig.store.noteClosed(macID: Self.mac, tabs: tabs, workspaces: ["ws-cmux"])
        Self.publish(rig.store, dropping: true)
        #expect(rig.store.workspace(id: "ws-cmux") != nil, "its row stays while its page is on screen")
        let listed = rig.source.tabs.map(\.id)
        rig.source.refreshTabs()
        #expect(rig.exits.count == 1, "back to Workspaces at once")
        #expect(rig.source.tabs.map(\.id) == listed, "the page keeps what it shows as it goes: never empty")
        #expect(rig.store.closeNotice?.subject == .workspace)
        #expect(rig.store.closeNotice?.text == "“cmux” was closed on Aziz's Mac Studio")
        rig.source.refreshTabs()
        #expect(rig.exits.count == 1, "it leaves once")
        // The page has gone (in the background here: at once): the row leaves the list.
        rig.source.sceneActiveChanged(false)
        rig.source.screenDisappeared()
        #expect(rig.store.workspace(id: "ws-cmux") == nil)
        #expect(rig.store.workspaceOnScreen == nil)
    }

    @Test func aMissingWorkspaceIsKeptThenLeavesAfterTheGrace() async {
        let rig = Self.rig()
        Self.publish(rig.store, dropping: true)
        rig.source.refreshTabs()
        #expect(rig.exits.count == 0)
        #expect(!rig.source.tabs.isEmpty, "no blank page while it may come back")
        await Self.settle()
        rig.clock.advance(by: WorkspaceTabsSource.reconnectGrace)
        await Self.settle()
        #expect(rig.exits.count == 1)
        #expect(rig.store.closeNotice?.reason == .gone)
    }

    @Test func theLastTabClosingOnAMacThatKeepsTheWorkspaceGoesBack() async {
        let rig = Self.rig("ws-design", on: "t-design")
        rig.store.noteClosed(macID: Self.mac, tabs: ["t-design": "ws-design"], workspaces: [])
        Self.publish(rig.store, without: ["t-design"], in: "ws-design")
        rig.source.refreshTabs()
        #expect(rig.exits.count == 1)
        #expect(!rig.source.tabs.isEmpty, "an empty list would have the kit open a new tab on the Mac")
        #expect(rig.store.closeNotice?.text == "“zsh” was closed on Aziz's Mac Studio")
    }

    @Test func anEmptiedWorkspaceWithNoCloseGoesBackAfterTheHold() async {
        let rig = Self.rig("ws-design", on: "t-design")
        Self.publish(rig.store, without: ["t-design"], in: "ws-design")
        rig.source.refreshTabs()
        #expect(rig.exits.count == 0)
        #expect(rig.source.tabs.map(\.id) == ["t-design"], "held")
        await Self.settle()
        rig.clock.advance(by: WorkspaceTabsSource.selectionHoldGrace)
        await Self.settle()
        #expect(rig.exits.count == 1)
        #expect(!rig.source.tabs.isEmpty, "never empty, so no new tab is opened on the Mac")
    }

    /// The Mac's close lands on the next tab of the closed tab's pane, else the one before it in
    /// that pane (`close_focus`, Rust), not on whatever sits next in the workspace's list.
    @Test func theLandingFollowsTheMacsRuleInThePane() async {
        let layout = WorkspaceLayout(screens: [WorkspaceLayout.Screen(id: 1, isActive: true, panes: [
            WorkspaceLayout.Pane(id: 1, tabIDs: ["t-claude", "t-zsh"], activeTabID: "t-zsh", isFocused: true),
            WorkspaceLayout.Pane(id: 2, tabIDs: ["t-docs"], activeTabID: "t-docs"),
        ], root: .split(id: 9, axis: .horizontal, ratio: 0.5, first: .pane(1), second: .pane(2)))])
        let rig = Self.rig(layout: layout)
        rig.store.noteClosed(macID: Self.mac, tabs: ["t-zsh": "ws-cmux"], workspaces: [])
        Self.publish(rig.store, without: ["t-zsh"])
        rig.source.refreshTabs()
        #expect(rig.source.activeTabID == "t-claude", "the one before it in its pane, as the Mac's close lands")
    }
}
#endif
