import CmuxMobileBrowserStream
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

#if os(iOS)
import CmuxMobileAgentChat
import CmuxTabsKit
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

    /// The Mac's side of New Tab: records every tab this phone asks the Mac to make.
    @MainActor final class RecordingBackend: WorkspaceCreationBackend {
        var tabRequests: [String] = []
        func canCreate(on macID: String) -> Bool { true }
        func options(on macID: String) -> WorkspaceCreationOptions { .basic }
        func create(_ request: NewWorkspaceRequest, placeholder: Workspace) async throws -> Workspace { placeholder }
        func closeTab(_ tab: WorkspaceTab, in workspace: Workspace) async throws {}
        func runningPrograms(of tabs: [WorkspaceTab], in workspace: Workspace) async -> [String] { [] }
        func tabKinds(on macID: String) -> [NewTabKind] { [.terminal] }
        func createTab(_ kind: NewTabKind, in workspace: Workspace) async throws -> WorkspaceTab {
            tabRequests.append(workspace.id)
            return WorkspaceTab(id: "t-made-\(tabRequests.count)", kind: .terminal, title: "zsh")
        }
    }

    struct Rig {
        let store: AppStore
        let source: WorkspaceTabsSource
        let clock: GridTestClock
        let terminal: Terminal
        let streamed: StreamedBrowserDirectory
        let exits: Box
    }

    final class Box { var count = 0 }

    static func rig(_ workspaceID: String = "ws-cmux", on tab: String = "t-zsh", layout: WorkspaceLayout? = nil,
                    backend: RecordingBackend? = nil, streamed: StreamedBrowserDirectory = StreamedBrowserDirectory()) -> Rig {
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        store.macConnection[mac] = .connected
        if let layout, let index = store.workspaces.firstIndex(where: { $0.id == workspaceID }) {
            store.workspaces[index].layout = layout
        }
        let clock = GridTestClock()
        let terminal = Terminal()
        let source = WorkspaceTabsSource(store: store, workspaceID: workspaceID, terminal: terminal,
                                         sessions: AgentSessionDirectory(),
                                         creator: backend.map { WorkspaceCreator(store: store, backend: $0) }, streamed: streamed, clock: clock)
        source.drafts = nil
        source.dismissKeyboard = {}
        let exits = Box()
        source.exit = { exits.count += 1 }
        source.opened()
        source.activate(tab)
        source.refreshTabs()
        return Rig(store: store, source: source, clock: clock, terminal: terminal, streamed: streamed, exits: exits)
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

    /// TabsKit's own rule for an emptied list (`TabsView`, `onChange(of: tabs.isEmpty)`: "Closing
    /// the last tab opens a fresh one, as Safari does"): it asks the Mac for a new tab. Run after
    /// each list the screen takes, as the view would.
    static func tabsViewEmptyListRule(_ source: WorkspaceTabsSource) async {
        guard source.tabs.isEmpty, let option = source.newTabOptions.first else { return }
        _ = await source.createTab(option)
        for _ in 0..<100 { await Task.yield() }
    }

    @Test func closingATabOnlyDropsItsOwningMacsStreamedPage() async throws {
        let directory = StreamedBrowserDirectory()
        directory.macOpener = { _ in nil }
        let rig = Self.rig(streamed: directory)
        let owner = try #require(directory.model(tab: "t-zsh", url: nil, macID: Self.mac))
        let other = try #require(directory.model(tab: "t-zsh", url: nil, macID: "mac-other"))

        rig.source.dropClosedTabs(["t-zsh"])

        #expect(directory.model(tab: "t-zsh", url: nil, macID: Self.mac) !== owner)
        #expect(directory.model(tab: "t-zsh", url: nil, macID: "mac-other") === other,
                "closing a tab on one Mac must not close the same surface id on another Mac")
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

    /// The person's Back leaves each time (it never latches), but not after a close already took
    /// the screen back: that would pop the screen under it.
    @Test func backLeavesEachTimeButNotAfterACloseLeft() {
        let rig = Self.rig()
        rig.source.goBack("t-claude")
        rig.source.goBack("t-claude")
        #expect(rig.exits.count == 2, "each Back leaves")
        let tabs = Dictionary(uniqueKeysWithValues: (rig.store.workspace(id: "ws-cmux")?.tabs ?? []).map { ($0.id, "ws-cmux") })
        rig.store.noteClosed(macID: Self.mac, tabs: tabs, workspaces: ["ws-cmux"])
        Self.publish(rig.store, dropping: true)
        rig.source.refreshTabs()
        #expect(rig.exits.count == 3, "the close took the screen back")
        rig.source.goBack("t-claude")
        rig.source.leave("t-claude")
        #expect(rig.exits.count == 3, "a Back after it does not pop the screen under it")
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

    /// The worst of the audit: a workspace closed on the Mac emptied the page, and TabsKit's
    /// empty-list rule then asked the Mac for a new tab, in the workspace the person just closed
    /// there. No close may ever send a create request.
    @Test func aClosedWorkspaceNeverAsksTheMacForANewTab() async {
        for newTabNow in [true, false] {
            let backend = RecordingBackend()
            let rig = Self.rig(backend: backend)
            rig.source.newTabNowOn = { newTabNow }
            #expect(!rig.source.newTabOptions.isEmpty, "the rule has a tab to ask for: it would fire on an empty list")
            let tabs = Dictionary(uniqueKeysWithValues: (rig.store.workspace(id: "ws-cmux")?.tabs ?? []).map { ($0.id, "ws-cmux") })
            rig.store.noteClosed(macID: Self.mac, tabs: tabs, workspaces: ["ws-cmux"])
            Self.publish(rig.store, dropping: true)
            rig.source.refreshTabs()
            await Self.tabsViewEmptyListRule(rig.source)
            rig.source.refreshTabs()
            await Self.tabsViewEmptyListRule(rig.source)
            #expect(rig.exits.count == 1)
            #expect(backend.tabRequests.isEmpty, "new tab now \(newTabNow): no tab was asked of the Mac: \(backend.tabRequests)")
            #expect(rig.source.pendingTabTitle == nil)
            #expect(!rig.source.tabs.contains { WorkspaceTab.isProvisional($0.id) }, "no tab was opened here either")
        }
    }

    /// The same for the workspace's last tab (on a Mac that keeps the emptied workspace, and on one
    /// that closes it with its tab), and for a workspace only missing past the grace.
    @Test func noLastTabCloseOrMissingWorkspaceAsksTheMacForANewTab() async {
        for scene in ["last-tab-kept", "last-tab-and-workspace", "missing"] {
            let backend = RecordingBackend()
            let rig = Self.rig("ws-design", on: "t-design", backend: backend)
            #expect(!rig.source.newTabOptions.isEmpty)
            switch scene {
            case "last-tab-kept":
                rig.store.noteClosed(macID: Self.mac, tabs: ["t-design": "ws-design"], workspaces: [])
                Self.publish(rig.store, without: ["t-design"], in: "ws-design")
            case "last-tab-and-workspace":
                rig.store.noteClosed(macID: Self.mac, tabs: ["t-design": "ws-design"], workspaces: ["ws-design"])
                Self.publish(rig.store, in: "ws-design", dropping: true)
            default:
                Self.publish(rig.store, in: "ws-design", dropping: true)
            }
            rig.source.refreshTabs()
            await Self.tabsViewEmptyListRule(rig.source)
            await Self.settle()
            rig.clock.advance(by: WorkspaceTabsSource.reconnectGrace)
            await Self.settle()
            rig.source.refreshTabs()
            await Self.tabsViewEmptyListRule(rig.source)
            #expect(rig.exits.count == 1, "\(scene): back to Workspaces")
            #expect(backend.tabRequests.isEmpty, "\(scene): no tab was asked of the Mac: \(backend.tabRequests)")
            #expect(!rig.source.tabs.isEmpty, "\(scene): never an empty list")
        }
    }

    /// This phone closes the workspace's last tab, and the Mac closes the workspace with it (its
    /// events can come before its answer): the person's own close, so the screen goes back once
    /// and says nothing.
    @Test func theLastTabThisPhoneClosesTakesItsWorkspaceQuietly() async {
        let rig = Self.rig("ws-design", on: "t-design")
        rig.source.closingHere.insert("t-design")
        rig.store.noteClosed(macID: Self.mac, tabs: ["t-design": "ws-design"], workspaces: ["ws-design"])
        Self.publish(rig.store, in: "ws-design", dropping: true)
        rig.source.refreshTabs()
        #expect(rig.exits.count == 1)
        #expect(rig.store.closeNotice == nil, "the person's own close: nothing to say")
        #expect(rig.source.closeNotice == nil)
        // Then the Mac's answer: the close path's own leave does not pop a second screen.
        rig.source.closingHere.remove("t-design")
        rig.source.dropClosedTabs(["t-design"])
        #expect(rig.exits.count == 1, "it leaves once")
    }

    /// A Mac terminal that closes on exit says its tab's close first and its program's end after:
    /// the line already up says why, in place, and the page does not move again.
    @Test func whyComesAfterTheCloseAndTheLineSaysItInPlace() async {
        let rig = Self.rig()
        rig.store.noteClosed(macID: Self.mac, tabs: ["t-zsh": "ws-cmux"], workspaces: [])
        Self.publish(rig.store, without: ["t-zsh"])
        rig.source.refreshTabs()
        let first = rig.source.closeNotice
        #expect(first?.text == "“zsh” was closed on Aziz's Mac Studio")
        rig.store.noteClosed(macID: Self.mac, tabs: ["t-zsh": "ws-cmux"], workspaces: [], exited: ["t-zsh"])
        rig.source.refreshTabs()
        #expect(rig.source.closeNotice?.id == first?.id, "the same line")
        #expect(rig.source.closeNotice?.text == "“zsh” closed when its process exited")
        #expect(rig.source.activeTabID == "t-docs", "it does not land again")
    }

    /// Two closes in a row, each with unsent text: the one slot keeps both, then hands both to
    /// Workspaces when the workspace goes too.
    @Test func closesInARowKeepEveryUnsentText() async {
        let rig = Self.rig()
        rig.terminal.unsent["t-zsh"] = "npm run deploy"
        rig.store.noteClosed(macID: Self.mac, tabs: ["t-zsh": "ws-cmux"], workspaces: [])
        Self.publish(rig.store, without: ["t-zsh"])
        rig.source.refreshTabs()
        let landed = rig.source.activeTabID ?? ""
        rig.terminal.unsent[landed] = "git push"
        rig.store.noteClosed(macID: Self.mac, tabs: [landed: "ws-cmux"], workspaces: [])
        Self.publish(rig.store, without: [landed])
        rig.source.refreshTabs()
        #expect(rig.source.closeNotice?.draft == "npm run deploy\n\ngit push")
        let rest = Dictionary(uniqueKeysWithValues: (rig.store.workspace(id: "ws-cmux")?.tabs ?? []).map { ($0.id, "ws-cmux") })
        rig.store.noteClosed(macID: Self.mac, tabs: rest, workspaces: ["ws-cmux"])
        Self.publish(rig.store, dropping: true)
        rig.source.refreshTabs()
        #expect(rig.exits.count == 1)
        #expect(rig.store.closeNotice?.subject == .workspace)
        #expect(rig.store.closeNotice?.draft == "npm run deploy\n\ngit push", "nothing typed is dropped")
        #expect(rig.source.closeNotice == nil, "handed on, not shown twice")
    }

    /// The Mac goes away while a notice holds unsent text: the connection's line comes first, and
    /// the notice waits under it (the real pair's case 6 hid "offline" under a draft's notice).
    @Test func aNoticeWaitsUnderTheLineThatSaysTheMacWentAway() async {
        let rig = Self.rig()
        rig.terminal.unsent["t-zsh"] = "npm run deploy"
        rig.store.noteClosed(macID: Self.mac, tabs: ["t-zsh": "ws-cmux"], workspaces: [])
        Self.publish(rig.store, without: ["t-zsh"])
        rig.source.refreshTabs()
        #expect(rig.source.closeNotice?.macID == Self.mac)
        #expect(!rig.source.closeNoticeYields)
        rig.store.macConnection[Self.mac] = .failed("The Mac is asleep.")
        #expect(rig.source.closeNoticeYields)
        #expect(rig.source.closeNotice?.draft == "npm run deploy", "kept under the connection's line")
        rig.store.macConnection[Self.mac] = .connected
        #expect(!rig.source.closeNoticeYields)
    }

    /// A notice's clock runs only while it can be read: not in the background, not with the
    /// screen gone; it starts over on return.
    @Test func aNoticesClockRunsOnlyWhileItCanBeRead() async {
        let rig = Self.rig()
        rig.store.noteClosed(macID: Self.mac, tabs: ["t-zsh": "ws-cmux"], workspaces: [])
        Self.publish(rig.store, without: ["t-zsh"])
        rig.source.refreshTabs()
        #expect(rig.source.closeNotice?.lifetime != nil)
        #expect(rig.source.closeNoticeClock != nil)
        rig.source.sceneActiveChanged(false)
        #expect(rig.source.closeNoticeClock == nil, "stopped in the background")
        rig.source.sceneActiveChanged(true)
        #expect(rig.source.closeNoticeClock != nil, "starts over on return")
        rig.source.screenDisappeared()
        #expect(rig.source.closeNoticeClock == nil, "stopped with the screen")
        #expect(rig.source.closeNotice != nil)
    }

    /// A notices lifetime is counted on the sources clock, not the wall: it stays up through any
    /// real time short of the lifetime and goes once the clock passes it.
    @Test func aNoticeGoesAfterItsLifetimeOnTheSourcesClock() async {
        let rig = Self.rig()
        rig.store.noteClosed(macID: Self.mac, tabs: ["t-zsh": "ws-cmux"], workspaces: [])
        Self.publish(rig.store, without: ["t-zsh"])
        rig.source.refreshTabs()
        guard let lifetime = rig.source.closeNotice?.lifetime else {
            Issue.record("a plain close notice has a lifetime"); return
        }
        await Self.settle()
        rig.clock.advance(by: lifetime - .milliseconds(1))
        await Self.settle()
        #expect(rig.source.closeNotice != nil, "still up a moment before its lifetime")
        rig.clock.advance(by: .milliseconds(1))
        await Self.settle()
        #expect(rig.source.closeNotice == nil, "gone once the clock passes its lifetime")
    }
}
#endif
