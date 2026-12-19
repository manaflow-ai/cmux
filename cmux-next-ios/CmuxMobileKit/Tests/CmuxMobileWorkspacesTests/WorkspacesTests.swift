import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation
import Observation
import Testing
@testable import CmuxMobileWorkspaces

@Suite struct RelativeStampTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func compactUnits() {
        let stamp = RelativeStamp(now: now)
        #expect(stamp.string(for: now.addingTimeInterval(-20)) == "now")
        #expect(stamp.string(for: now.addingTimeInterval(-4 * 60)) == "4m")
        #expect(stamp.string(for: now.addingTimeInterval(-3 * 3600)) == "3h")
        #expect(stamp.string(for: now.addingTimeInterval(-2 * 86_400)) == "2d")
    }

    @Test func lastSeenUsesElapsedTimeUntilTheSevenDayCutoff() {
        let stamp = RelativeStamp(now: now)
        let recent = now.addingTimeInterval(-7 * 86_400 + 1)
        let older = now.addingTimeInterval(-7 * 86_400)
        #expect(stamp.presence(isOnline: false, lastSeenAt: recent) == "Last seen 6d ago")
        #expect(stamp.presence(isOnline: false, lastSeenAt: older) == "Last seen \(stamp.string(for: older))")
    }

    @Test func presenceLine() {
        let stamp = RelativeStamp(now: now)
        #expect(stamp.presence(isOnline: true, lastSeenAt: nil) == "Online")
        #expect(stamp.presence(isOnline: false, lastSeenAt: now.addingTimeInterval(-7200)) == "Last seen 2h ago")
        #expect(stamp.presence(isOnline: false, lastSeenAt: nil) == "Offline")
    }
}

#if os(iOS)
import CmuxMobileBrowserStream
import CmuxTabsKit
import SwiftUI

@MainActor @Suite struct WorkspaceTabsSourceTests {
    func make(_ memory: [String: String] = [:], backend: (any WorkspaceCreationBackend)? = MockWorkspaceCreationBackend(latency: .zero))
        -> (AppStore, WorkspaceTabsSource) {
        let store = AppStore.mock(tabMemory: .inMemory(memory))
        let creator = backend.map { WorkspaceCreator(store: store, backend: $0) }
        return (store, WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", creator: creator))
    }

    /// Close Tabs to the Left / to the Right: the unpinned tabs before or after the tab in its
    /// own pane on the Mac (`TabStripModel.closedByCloseToLeft`).
    @Test func closeTabsToTheSideStayInThePane() {
        func tab(_ id: String, pane: String, pinned: Bool = false) -> WorkspaceTab {
            var tab = WorkspaceTab(id: id, kind: .terminal, title: id)
            tab.linkIDs = WorkspaceTab.LinkIDs(pane: pane)
            if pinned { tab.pinned = true }
            return tab
        }
        let tabs = [tab("p", pane: "1", pinned: true), tab("a", pane: "1"), tab("x", pane: "2"), tab("b", pane: "1"), tab("c", pane: "1")]
        #expect(WorkspaceTabsSource.closedBySide(of: tabs[3], left: true, in: tabs).map(\.id) == ["a"])
        #expect(WorkspaceTabsSource.closedBySide(of: tabs[1], left: false, in: tabs).map(\.id) == ["b", "c"])
        #expect(WorkspaceTabsSource.closedBySide(of: tabs[4], left: false, in: tabs).isEmpty)
        #expect(WorkspaceTabsSource.closedBySide(of: tabs[2], left: true, in: tabs).isEmpty)
    }

    @Test func closeTabsToTheRightClosesThemOnTheMac() async {
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let (store, source) = make(backend: backend)
        let tabs = store.workspace(id: "ws-cmux")!.tabs
        // The terminal's right: the browser tab only (nothing running there, so no question).
        let first = tabs.first { $0.id == "t-zsh" }!
        #expect(WorkspaceTabsSource.closedBySide(of: first, left: false, in: tabs).map(\.id) == ["t-docs"])
        await source.closeSide(of: first.id, left: false)
        #expect(store.workspace(id: "ws-cmux")!.tabs.map(\.id) == ["t-claude", "t-zsh"])
    }

    private func waitForPendingCloseMessage(_ source: WorkspaceTabsSource, _ message: String) async {
        while source.pendingClose?.message != message {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                withObservationTracking {
                    _ = source.pendingClose?.message
                } onChange: {
                    continuation.resume()
                }
            }
        }
    }

    /// N2/A1: a shell tab running `sleep` (title "zsh") asks before its close kills it.
    @Test func closingATabWithARunningProgramAsks() async throws {
        let (store, source) = make(backend: ProgramsBackend(programs: ["sleep"]))
        let close = Task { await source.close("t-zsh") }
        await waitForPendingCloseMessage(source, "Still running: sleep.")
        let pending = try #require(source.pendingClose)
        #expect(pending.title == "Close \u{201C}zsh\u{201D}?")
        #expect(pending.message == "Still running: sleep.")
        source.resolvePendingClose(false)
        #expect(await close.value == false)
        #expect(store.workspaces.first { $0.id == "ws-cmux" }?.tabs.contains { $0.id == "t-zsh" } == true)
    }

    @Test func closingAnIdleShellDoesNotAsk() async {
        let (_, source) = make(backend: ProgramsBackend(programs: []))
        #expect(await source.close("t-zsh") == true)
        #expect(source.pendingClose == nil)
    }

    @Test func aCloseTheMacRefusesKeepsTheTab() async {
        let refusing = MockWorkspaceCreationBackend(latency: .zero)
        let (_, source) = make(backend: refusing)
        refusing.failNext = "tab is busy"
        let closed = await source.close("t-zsh")
        #expect(!closed)
        #expect(source.tabs.map(\.id) == ["t-claude", "t-zsh", "t-docs"])
        // One short line; the Mac's reason goes to the log, not the toast.
        #expect(source.toastText?.hasPrefix("Couldn't close") == true)
        #expect(source.toastText?.contains("tab is busy") == false)
    }

    @Test func aRefusedNewTabAddsNothing() async {
        let refusing = MockWorkspaceCreationBackend(latency: .zero)
        let (_, source) = make(backend: refusing)
        refusing.failNext = "no pane"
        let id = await source.requestTab(source.newTabOptions.first { $0.id == "terminal" }!)
        #expect(id == nil)
        #expect(source.tabs.count == 3)
        // No toast (Aziz, I37: no card, alert or toast for a refused new tab); the reason is logged.
        #expect(source.toastText == nil)
    }

    /// User report (build 38484): + then New Claude Chat made the grid reflow around a
    /// placeholder card, and a refusal snapped it back. Pending, then refused, the tab
    /// list and every card label stay exactly as they were.
    @Test func aPendingThenRefusedNewTabLeavesTheGridUntouched() async {
        let refusing = MockWorkspaceCreationBackend(latency: .milliseconds(50))
        let (_, source) = make(backend: refusing)
        // The waiting path (Horizontal Tabs or `tabs.newTabNow` off); the default opens the tab at
        // once (NewTabNowSourceTests).
        source.newTabNowOn = { false }
        refusing.failNext = "cwd is refused: a remote WebSocket connection may use only a known project or a configured webRoots folder"
        let before = source.tabs.map { [$0.id, $0.title, $0.subtitle ?? ""] }
        let option = source.newTabOptions.first { $0.id == "agent" }!
        // TabsKit gets no tab back, so its placeholder never stays; the request runs here.
        let returned = await source.createTab(option)
        #expect(returned == nil)
        #expect(source.pendingTabTitle == option.title)
        #expect(source.tabs.map { [$0.id, $0.title, $0.subtitle ?? ""] } == before)
        // A second + while one is pending opens nothing and says so (full verify D8).
        #expect(await source.createTab(option) == nil)
        #expect(source.toastText == "Still opening New Agent Chat. Try again once it's open.")
        for _ in 0..<200 where source.pendingTabTitle != nil { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(source.pendingTabTitle == nil)
        #expect(source.openedTab == nil)
        #expect(source.tabs.map { [$0.id, $0.title, $0.subtitle ?? ""] } == before)
        // No toast (Aziz, I37: no raw "cwd is refused…" line, no card, alert or toast), and the "Still
        // opening" one is gone with the request it was about: the tab will not open.
        #expect(source.toastText == nil)
    }

    /// The "Still opening" toast lasts as long as what it says: once the pending tab opens, it is gone
    /// with the request, not left over the new tab for the rest of its lifetime.
    @Test func aPendingTabThatOpensTakesItsStillOpeningToastWithIt() async {
        let (_, source) = make(backend: MockWorkspaceCreationBackend(latency: .milliseconds(50)))
        // The waiting path (Horizontal Tabs or `tabs.newTabNow` off), as above.
        source.newTabNowOn = { false }
        let option = source.newTabOptions.first { $0.id == "terminal" }!
        #expect(await source.createTab(option) == nil)
        #expect(await source.createTab(option) == nil)
        #expect(source.toastText == "Still opening New Terminal. Try again once it's open.")
        for _ in 0..<200 where source.pendingTabTitle != nil { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(source.pendingTabTitle == nil)
        #expect(source.openedTab != nil)
        #expect(source.toastText == nil)
    }

    /// User report 2026-10-14: GUI sessions must open model-agnostic, as the Mac's New Agent
    /// Chat (its default agent), never one "New Claude Chat" per harness; another agent or
    /// model is one step away (New Agent Chat With…).
    @Test func agentChatsAreOneModelAgnosticEntry() {
        let (_, source) = make()
        let titles = source.newTabOptions.map(\.title)
        #expect(titles == ["New Agent Chat", "New Agent Chat With…", "New Terminal", "New Browser Tab"])
        #expect(!titles.contains { $0.contains("Claude") || $0.contains("Codex") })
        #expect(WorkspaceTabsSource.kind(of: source.newTabOptions[0]) == .agentChat)
    }

    /// Every New Agent Chat button shows the person's most used agents (acpmux `newChatTrio`): + ›
    /// New Agent Chat and the palette's rows carry this Mac's trio; New Agent Chat With… (the
    /// chooser) and the other kinds keep their symbol; a Mac that sends none shows no trio.
    @Test func newAgentChatCarriesTheMacsTrio() throws {
        let (_, source) = make()
        let trios = NewChatTrios()
        source.newChatTrios = trios
        let macID = try #require(source.workspaceSnapshot?.macID)
        // Before any catalog: the placeholder.
        #expect(source.newTabOptions.first { $0.id == "agent" }?.agents == ["claude", "codex", "gemini"])
        trios.note(AgentCatalog(harnesses: [], newChatTrio: ["codex", "claude"]), mac: macID)
        #expect(source.newTabOptions.first { $0.id == "agent" }?.agents == ["codex", "claude"])
        let others = source.newTabOptions.filter { $0.id != "agent" }
        #expect(others.allSatisfy { $0.agents.isEmpty })
        #expect(source.paletteActions().first { $0.id == "new.agent" }?.agents == ["codex", "claude"])
        #expect(source.paletteText("fix the flaky test").first { $0.id == "newTab.chat" }?.agents == ["codex", "claude"])
        trios.note(AgentCatalog(harnesses: [], newChatTrio: []), mac: macID)
        #expect(source.newTabOptions.first { $0.id == "agent" }?.agents == [])
    }

    @Test func newAgentChatWithOpensTheChooser() async throws {
        let (_, source) = make()
        // The waiting path (Horizontal Tabs or `tabs.newTabNow` off); the default opens the tab at
        // once (NewTabNowSourceTests).
        source.newTabNowOn = { false }
        let count = source.tabs.count
        _ = await source.createTab(try #require(source.newTabOptions.first { $0.title == "New Agent Chat With…" }))
        #expect(source.choosingAgent)
        #expect(source.pendingTabTitle == nil)
        #expect(source.tabs.count == count)
        let catalog = try? await source.agentCatalog()
        #expect(catalog?.defaultChoice?.id == "claude")
        // T45: Codex starts from the phone too, with every mode it reports.
        #expect(catalog?.harness("codex")?.canStart == true)
        #expect(catalog?.harness("codex")?.modes.map(\.id).contains("agent-full-access") == true)
        #expect(catalog?.harness("claude")?.modes.map(\.id).contains("bypassPermissions") == true)
        // Start Chat with another model: one chat, its harness and model in the request.
        let start = AgentChatStart(harness: "claude", model: "sonnet")
        #expect(WorkspaceTabsSource.kind(of: WorkspaceTabsSource.option(.agent(start))) == .agent(start))
        source.startAgentChat(start)
        #expect(!source.choosingAgent)
        #expect(source.pendingTabTitle == "New Agent Chat")
        for _ in 0..<200 where source.openedTab == nil { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(source.tabs.count == count + 1)
    }

    /// User report 2026-11-03: "how can i create a mac screen sharing tab in ios? … i dont see
    /// screen sharing". Signed in, + offers Screen Sharing; it opens the Macs sheet, asks the
    /// Mac for no tab and adds none. Signed out (no service), + has no such entry.
    @Test func plusOffersScreenSharingWhenSignedIn() async throws {
        let (_, source) = make()
        #expect(!source.newTabOptions.contains { $0.title == "Screen Sharing" })
        source.offersScreenSharing = true
        #expect(source.newTabOptions.last?.title == "Screen Sharing")
        let count = source.tabs.count
        _ = await source.createTab(try #require(source.newTabOptions.first { $0.title == "Screen Sharing" }))
        #expect(source.showingScreenSharing)
        #expect(source.pendingTabTitle == nil)
        #expect(source.tabs.count == count)
        // The palette lists it too, as every + option.
        #expect(source.paletteActions().contains { $0.id == "new.screen-sharing" })
    }

    /// User 2026-11-05: Screen Sharing opens as a tab, not only as a sheet (the Mac's Mac Screen
    /// is a tab). Open as Tab closes the sheet, lists one phone-side tab last and shows it; it asks
    /// the Mac for nothing. A second open shows the same tab; Close Tab removes it, here only.
    @Test func screenSharingOpensAsATabAndCloses() async throws {
        let (store, source) = make()
        // The open set is the app's (one per run): leave none behind for other tests.
        defer { WorkspaceTabsSource.screenSharingTabs.remove("ws-cmux") }
        source.offersScreenSharing = true
        let macTabs = source.tabs.map(\.id)
        source.showingScreenSharing = true
        source.openScreenSharingTab()
        #expect(!source.showingScreenSharing)
        #expect(source.tabs.map(\.id) == macTabs + [WorkspaceTabsSource.screenSharingTabID])
        #expect(source.tabs.last?.title == "Screen Sharing")
        #expect(source.activeTabID == WorkspaceTabsSource.screenSharingTabID)
        #expect(source.openedTab == WorkspaceTabsSource.screenSharingTabID)
        #expect(store.workspace(id: "ws-cmux")?.tabs.map(\.id) == macTabs)
        source.openScreenSharingTab()
        #expect(source.tabs.count == macTabs.count + 1)
        // + › Screen Sharing with the tab open shows the tab, not a second Screen Sharing.
        _ = await source.createTab(try #require(source.newTabOptions.first { $0.title == "Screen Sharing" }))
        #expect(!source.showingScreenSharing)
        #expect(source.activeTabID == WorkspaceTabsSource.screenSharingTabID)
        #expect(source.tabs.count == macTabs.count + 1)
        // Signed out: not listed; signed in again: back.
        source.offersScreenSharing = false
        #expect(source.tabs.map(\.id) == macTabs)
        source.offersScreenSharing = true
        #expect(source.tabs.count == macTabs.count + 1)
        // Its page menu closes it; the Mac's tab rows (rename, move, groups) don't apply.
        let menu = source.pageMenu(for: try #require(source.tabs.last)).flatMap { $0 }
        #expect(menu.contains { $0.title == "Close Tab" })
        #expect(await source.close(WorkspaceTabsSource.screenSharingTabID))
        #expect(source.tabs.map(\.id) == macTabs)
        #expect(source.activeTabID != WorkspaceTabsSource.screenSharingTabID)
        #expect(store.workspace(id: "ws-cmux")?.tabs.map(\.id) == macTabs)
    }

    /// I23 (Aziz, 2026-12-03): Screen Sharing is hidden for v1. With it off (the shell builds no
    /// service, so the screen never offers it) no route reaches it: + and the palette don't list
    /// it, a stale + option opens nothing, Open as Tab adds no tab.
    @Test func hiddenScreenSharingHasNoRouteIn() async throws {
        let (_, source) = make()
        defer { WorkspaceTabsSource.screenSharingTabs.remove("ws-cmux") }
        let macTabs = source.tabs.map(\.id)
        #expect(!source.offersScreenSharing)
        #expect(!source.newTabOptions.contains { $0.id == WorkspaceTabsSource.screenSharingOption.id })
        #expect(!source.paletteActions().contains { $0.id == "new.screen-sharing" })
        _ = await source.createTab(WorkspaceTabsSource.screenSharingOption)
        #expect(!source.showingScreenSharing)
        source.openScreenSharingTab()
        #expect(source.tabs.map(\.id) == macTabs)
        #expect(source.activeTabID != WorkspaceTabsSource.screenSharingTabID)
        source.activate(WorkspaceTabsSource.screenSharingTabID)
        #expect(source.activeTabID != WorkspaceTabsSource.screenSharingTabID)
    }

    /// The Screen Sharing tab on screen when the feature is hidden (its DEV switch turned off):
    /// the tab next to it, the Mac's last, shows instead, never a blank page; turned on again,
    /// the tab is back.
    @Test func hidingScreenSharingWhileItsTabShowsFallsBackToTheNextTab() async throws {
        let (store, source) = make()
        defer { WorkspaceTabsSource.screenSharingTabs.remove("ws-cmux") }
        source.offersScreenSharing = true
        let macTabs = source.tabs.map(\.id)
        source.openScreenSharingTab()
        #expect(source.activeTabID == WorkspaceTabsSource.screenSharingTabID)
        source.offersScreenSharing = false
        #expect(source.tabs.map(\.id) == macTabs)
        #expect(source.activeTabID == macTabs.last)
        #expect(source.openedTab == macTabs.last)
        #expect(store.workspace(id: "ws-cmux")?.tabs.map(\.id) == macTabs)
        source.offersScreenSharing = true
        #expect(source.tabs.map(\.id) == macTabs + [WorkspaceTabsSource.screenSharingTabID])
    }

    /// A Screen Sharing tab remembered as the one last on screen never opens a workspace while
    /// the feature is hidden: the workspace opens on a Mac tab.
    @Test func aRememberedScreenSharingTabOpensOnAMacTab() async throws {
        let (store, first) = make()
        let macTabs = first.tabs.map(\.id)
        store.noteOpened(tabID: WorkspaceTabsSource.screenSharingTabID, in: "ws-cmux")
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", creator: nil)
        let active = try #require(source.activeTabID)
        #expect(macTabs.contains(active))
        #expect(source.selectedTabID != WorkspaceTabsSource.screenSharingTabID)
        let (_, saved) = make(["ws-cmux": WorkspaceTabsSource.screenSharingTabID])
        #expect(saved.activeTabID.map(macTabs.contains) == true)
    }

    /// I23: Launch Claude Teams and Launch Codex Teams are hidden for v1, each behind its own DEV
    /// switch; on, each lists as before (a terminal the Mac opens that runs the team).
    @Test func teamLaunchesListOnlyWhileTheirSwitchIsOn() throws {
        let suite = "cmuxMobile.tests.teams.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func titles(terminals: Bool = true, teams: Bool = true) -> [String] {
            WorkspaceTabsSource.teamsOptions(opensTerminals: terminals, launchesTeams: teams, defaults: defaults).map(\.title)
        }
        #expect(titles().isEmpty)
        defaults.set("on", forKey: UnfinishedFeature.claudeTeams.switchKey)
        #expect(titles() == ["Launch Claude Teams"])
        defaults.set("on", forKey: UnfinishedFeature.codexTeams.switchKey)
        #expect(titles() == ["Launch Claude Teams", "Launch Codex Teams"])
        #expect(WorkspaceTabsSource.teamsOptions(opensTerminals: true, launchesTeams: true, defaults: defaults).map(\.id)
                == ["teams:claude", "teams:codex"])
        // Still only where the Mac opens terminals for the phone and launches teams.
        #expect(titles(terminals: false).isEmpty)
        #expect(titles(teams: false).isEmpty)
        defaults.set("off", forKey: UnfinishedFeature.claudeTeams.switchKey)
        #expect(titles() == ["Launch Codex Teams"])
    }

    /// With the team switches off, a + menu never lists a team launch.
    @Test func plusListsNoTeamLaunchWhileHidden() throws {
        let suite = "cmuxMobile.tests.teams.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (_, source) = make()
        source.featureDefaults = defaults
        #expect(!source.newTabOptions.contains { $0.id.hasPrefix(WorkspaceTabsSource.teamsPrefix) })
        #expect(!source.paletteActions().contains { $0.id.hasPrefix("new.teams:") })
    }

    /// User report 2026-10-14: no browser tabs from the phone, with no word why (an older
    /// Mac that does not stream them). The entry stays, and a tap says why.
    @Test func aKindTheMacCantOpenStaysWithItsReason() async throws {
        let older = MockWorkspaceCreationBackend(latency: .zero)
        older.kinds = [.agentChat, .terminal]
        older.unavailable = [(.browser, "Update cmux on your Mac to open browser tabs from your phone.")]
        let (_, source) = make(backend: older)
        let browser = try #require(source.newTabOptions.first { $0.title == "New Browser Tab" })
        #expect(browser.id.hasPrefix("unavailable:"))
        let count = source.tabs.count
        _ = await source.createTab(browser)
        #expect(source.pendingTabTitle == nil)
        #expect(source.tabs.count == count)
        #expect(source.toastText?.hasPrefix("Update cmux on ") == true)
        #expect(source.toastText?.contains("your Mac") == false)
        // Agents not connected yet: the entry stays, the chooser does not.
        older.kinds = [.terminal]
        older.unavailable = [(.agentChat, "Agents on this Mac aren't connected. Try again in a moment.")]
        #expect(source.newTabOptions.map(\.title) == ["New Terminal", "New Agent Chat"])
    }

    /// Parity with the Mac's Rename Tab…, Duplicate Tab and tab drag (verify/parity-mac.md).
    @Test func renameDuplicateAndMoveTabs() async {
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let (store, source) = make(backend: backend)
        let terminal = source.tabs[1]
        // The Mac's tab menu: Rename Tab…, Pin Tab, Duplicate Tab | its group rows | Close Tabs to the
        // Left / Right (TabsKit adds Close Tab and Close Other Tabs); its More's moves are in the page menu.
        #expect(source.cardMenu(for: terminal).map { $0.map(\.title) }
            == [["Rename Tab…", "Pin Tab", "Duplicate Tab"], ["New Tab Group"], ["Close Tabs to the Left", "Close Tabs to the Right"]])
        let page = source.pageMenu(for: terminal).flatMap { $0 }.map(\.title)
        #expect(page.contains("Move Tab to Workspace…") && page.contains("Move Tab to New Workspace"))
        #expect(source.pageMenu(for: source.tabs[0]).flatMap { $0 }.contains { $0.title == "Rename Tab…" })
        // A chat duplicates too (a second tab of the same chat, as on the Mac).
        #expect(source.pageMenu(for: source.tabs[0]).flatMap { $0 }.contains { $0.title == "Duplicate Tab" })
        source.startRename(terminal.id)
        #expect(source.renamingTab?.id == terminal.id)
        await source.rename(terminal.id, to: "build")
        #expect(source.renamingTab == nil)
        #expect(store.workspace(id: "ws-cmux")?.tabs[1].title == "build")
        backend.failNext = "no such surface"
        await source.rename(terminal.id, to: "other")
        #expect(store.workspace(id: "ws-cmux")?.tabs[1].title == "build")
        #expect(source.toastText == "Couldn't rename build.")

        let count = source.tabs.count
        await source.duplicate(terminal.id)
        #expect(source.tabs.count == count + 1)
        #expect(source.activeTabID == source.tabs.last?.id)
        #expect(source.pendingTabTitle == nil)

        #expect(source.supportsReordering)
        let order = source.tabs.map(\.id)
        source.moveTab(order[0], to: 2)
        #expect(source.tabs.map(\.id) == [order[1], order[2], order[0]] + order.dropFirst(3))
        // The Mac's answer to the first move arrives before the next one is tried.
        try? await Task.sleep(for: .milliseconds(100))
        #expect(source.tabs.map(\.id) == [order[1], order[2], order[0]] + order.dropFirst(3))
        backend.failNext = "pane is gone"
        source.moveTab(order[1], to: 1)
        for _ in 0..<100 where source.tabs.first?.id != order[1] { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(source.tabs.first?.id == order[1])
        #expect(source.toastText?.hasPrefix("Couldn't move") == true)
    }

    /// A terminal link the terminal sends to the Mac (its dev server on a tap, or any page
    /// through the link menu's Open on Mac) opens in a browser tab beside the terminal on the
    /// Mac; with no tab to open it beside, it opens on this iPhone, never nothing. Which links
    /// a tap sends here is `TerminalLinkRoute` and the Rust `link_open_side` (Leo, 2026-11-14:
    /// "if you're in the terminal and you highlight a link and it's a github.com link").
    @Test func aTerminalLinkSentToTheMacOpensBesideTheTerminal() async throws {
        let (store, source) = make()
        var onPhone: [URL] = []
        source.openOnPhone = { onPhone.append($0) }
        let count = source.tabs.count
        let dev = URL(string: "http://localhost:3000/")!
        await source.openLink(dev, fromTab: "t-zsh")
        #expect(onPhone.isEmpty)
        #expect(source.tabs.count == count + 1)
        let opened = try #require(store.workspace(id: "ws-cmux")?.tabs.last)
        #expect(opened.url == dev && opened.kind == .browser && source.openedTab == opened.id)

        // Open on Mac for a public page: the Mac opens it too.
        let github = URL(string: "https://github.com/manaflow-ai/cmux/pull/1")!
        await source.openLink(github, fromTab: "t-zsh")
        #expect(onPhone.isEmpty)
        #expect(store.workspace(id: "ws-cmux")?.tabs.last?.url == github)

        await source.openLink(github, fromTab: "t-gone")
        #expect(onPhone == [github])
    }

    /// A page's link that opens a new tab or window (`rb.open_tab`): a browser tab beside the
    /// page, shown at once (a background tab stays behind with a toast); one the Mac refuses
    /// gives the page no tab and shows nothing. The browser page menu has Hard Reload and Open in
    /// Safari only for a page that can do them.
    @Test func aPageLinkOpensABrowserTabBesideIt() async throws {
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let (store, source) = make(backend: backend)
        let count = source.tabs.count
        let shown = RemoteBrowserOpenTab(request: 1, url: "https://example.com/next", disposition: .foregroundTab, userGesture: true)
        let id = try #require(await source.openLinkTab(shown, from: "t-docs"))
        #expect(source.tabs.count == count + 1)
        #expect(store.workspace(id: "ws-cmux")?.tabs.last?.url?.absoluteString == "https://example.com/next")
        #expect(source.activeTabID == id && source.openedTab == id && source.pendingTabTitle == nil)

        source.activate("t-docs")
        let behind = RemoteBrowserOpenTab(request: 2, url: "https://example.com/b", disposition: .backgroundTab, userGesture: true)
        let other = try #require(await source.openLinkTab(behind, from: "t-docs"))
        #expect(source.activeTabID == "t-docs" && other != id && source.toastText == "Opened in a new tab.")

        backend.failNext = "no such pane"
        source.clearNotice()
        #expect(await source.openLinkTab(shown, from: "t-docs") == nil)
        #expect(source.tabs.count == count + 2)
        // A refused new tab shows no toast (I37); the Mac's reason goes to the log.
        #expect(source.toastText == nil)

        let docs = try #require(source.tabs.first { $0.id == "t-docs" })
        let rows = source.pageMenu(for: docs).flatMap { $0 }.map(\.title)
        // A local web view (no Mac stream) has no Hard Reload; its web address opens in Safari.
        #expect(rows.contains("Open in Safari") && !rows.contains("Hard Reload"))
    }

    /// Parity round 2: Move Tab to Workspace… and Move Tab to New Workspace (the Mac's titles).
    @Test func moveTabToAnotherWorkspace() async throws {
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let (store, source) = make(backend: backend)
        // Only workspaces of the same Mac are destinations.
        #expect(source.otherWorkspaces.map(\.id).contains("ws-web"))
        #expect(!source.otherWorkspaces.contains { $0.macID != "mac-studio" || $0.id == "ws-cmux" })
        let zsh = try #require(source.tabs.first { $0.id == "t-zsh" })
        source.pageMenu(for: zsh).flatMap { $0 }.first { $0.title == "Move Tab to Workspace…" }?.action()
        #expect(source.movingTab?.id == "t-zsh")
        let webCount = store.workspace(id: "ws-web")?.tabs.count ?? 0
        await source.move("t-zsh", to: "ws-web")
        #expect(source.movingTab == nil)
        #expect(!source.tabs.contains { $0.id == "t-zsh" })
        #expect(store.workspace(id: "ws-web")?.tabs.count == webCount + 1)
        #expect(source.toastText == "Moved zsh to cmux.com.")
        // A refusal keeps the tab where it was, with one short line.
        backend.failNext = "unknown surface"
        await source.move("t-docs", to: nil)
        #expect(source.tabs.contains { $0.id == "t-docs" })
        #expect(source.toastText == "Couldn't move Swift docs.")
    }

    /// The Mac: "Home's tabs stay in Home." A Home tab offers no Move Tab to New Workspace;
    /// Move Tab to Workspace… stays, as on the Mac.
    @Test func homeTabsStayInHome() async throws {
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let (store, source) = make(backend: backend)
        let index = try #require(store.workspaces.firstIndex { $0.id == "ws-cmux" })
        store.workspaces[index].isHome = true
        let zsh = try #require(source.tabs.first { $0.id == "t-zsh" })
        let titles = (source.pageMenu(for: zsh) + source.cardMenu(for: zsh)).flatMap { $0 }.map(\.title)
        #expect(titles.contains("Move Tab to Workspace…") && !titles.contains("Move Tab to New Workspace"))
        #expect(titles.contains("Pin Tab"))
        await source.move("t-zsh", to: nil)
        #expect(source.tabs.contains { $0.id == "t-zsh" })
        #expect(source.toastText == "Home's tabs stay in Home.")
        await source.move("t-zsh", to: "ws-web")
        #expect(!source.tabs.contains { $0.id == "t-zsh" })
    }

    @Test func pinAndUnpinTab() async throws {
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let (store, source) = make(backend: backend)
        await source.setPinned("t-zsh", true)
        #expect(store.workspace(id: "ws-cmux")?.tabs.first { $0.id == "t-zsh" }?.isPinned == true)
        let zsh = try #require(source.tabs.first { $0.id == "t-zsh" })
        #expect(zsh.systemImage == "pin.fill")
        let titles = source.cardMenu(for: zsh).flatMap { $0 }.map(\.title)
        #expect(titles.contains("Unpin Tab") && !titles.contains("Pin Tab"))
        // The Mac refuses grouping a pinned tab: no New Tab Group on it.
        #expect(!titles.contains("New Tab Group"))
        backend.failNext = "no such surface"
        await source.setPinned("t-zsh", false)
        #expect(store.workspace(id: "ws-cmux")?.tabs.first { $0.id == "t-zsh" }?.isPinned == true)
        #expect(source.toastText?.hasPrefix("Couldn't unpin") == true)
    }

    /// Restart Shell Here (by the composer's "Process exited" line and in the tab menu): only on a terminal
    /// whose shell ended; it asks the Mac to start the tab's shell again.
    @Test func restartShellOnlyOnAnEndedShell() async throws {
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let (store, source) = make(backend: backend)
        let live = try #require(source.tabs.first { $0.id == "t-zsh" })
        #expect(!source.pageMenu(for: live).flatMap { $0 }.map(\.title).contains(WorkspaceTabsSource.restartShellTitle))
        await source.restartShell("t-zsh")
        #expect(backend.restartedShells.isEmpty)
        store.updateTab("t-zsh", in: "ws-cmux") { $0.shellEnded = true }
        let ended = try #require(source.tabs.first { $0.id == "t-zsh" })
        #expect(source.pageMenu(for: ended).flatMap { $0 }.map(\.title).first == WorkspaceTabsSource.restartShellTitle)
        await source.restartShell("t-zsh")
        #expect(backend.restartedShells == ["t-zsh"])
        backend.failNext = "tab-not-dead"
        await source.restartShell("t-zsh")
        #expect(source.toastText?.hasPrefix("Couldn't restart") == true)
    }

    /// Reopen / Delete Saved Tab Group… (the Mac's palette rows, in the page menu): the
    /// chooser lists the Mac's saved groups; an open one is not reopened again.
    @Test func savedTabGroupsFromThePageMenu() async throws {
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let (_, source) = make(backend: backend)
        let zsh = try #require(source.tabs.first { $0.id == "t-zsh" })
        let titles = source.pageMenu(for: zsh).flatMap { $0 }.map(\.title)
        #expect(titles.contains("Reopen Saved Tab Group…") && titles.contains("Delete Saved Tab Group…"))
        #expect(!source.cardMenu(for: zsh).flatMap { $0 }.map(\.title).contains("Reopen Saved Tab Group…"))

        // None saved: one line, no chooser.
        await source.openSavedGroups(.reopen, from: "t-zsh")
        #expect(source.savedGroupsChooser == nil)
        #expect(source.toastText?.contains("No saved tab groups") == true)

        let release = SavedTabGroup(id: "saved_a", name: "Release", color: "orange", terminals: 2)
        let open = SavedTabGroup(id: "saved_b", name: "Docs", color: "green", browsers: 1, isOpen: true)
        backend.savedGroups = [release, open]
        await source.openSavedGroups(.reopen, from: "t-zsh")
        #expect(source.savedGroupsChooser?.groups == [release, open])
        #expect(source.savedGroupsChooser?.tab.id == "t-zsh")

        await source.reopenSaved(release, besides: "t-zsh")
        #expect(source.savedGroupsChooser == nil)
        #expect(backend.reopenedGroups.map { $0.saved } == ["saved_a"])
        #expect(backend.reopenedGroups.map { $0.besides } == ["t-zsh"])
        #expect(source.toastText == "Reopened Release.")

        // Already open: the Mac's refusal, and nothing sent.
        await source.reopenSaved(open, besides: "t-zsh")
        #expect(backend.reopenedGroups.count == 1)
        #expect(source.toastText == SavedTabGroupAction.alreadyOpen)

        await source.openSavedGroups(.delete, from: "t-zsh")
        #expect(source.savedGroupsChooser?.action == .delete)
        await source.deleteSaved(release)
        #expect(backend.savedGroups.map(\.id) == ["saved_b"])
        #expect(source.toastText == "Deleted Release.")

        backend.failNext = "saved_tab_group saved_x not found"
        await source.deleteSaved(SavedTabGroup(id: "saved_x"))
        #expect(source.toastText == SavedTabGroupAction.gone)
    }

    @Test func tabGroupsFromTheTabMenu() async throws {
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let (store, source) = make(backend: backend)
        func tab(_ id: String) -> WorkspaceTab? { store.workspace(id: "ws-cmux")?.tabs.first { $0.id == id } }
        // New Tab Group on one tab, then the Mac's list names it.
        await source.editGroup(.create, "t-zsh")
        #expect(backend.groupEdits == [.create])
        store.updateTab("t-zsh", in: "ws-cmux") { $0.group = WorkspaceTab.TabGroupRef(id: "tgrp_1", name: "", color: "red") }
        // Another tab can join it (Add Tab to Group…).
        let docs = try #require(source.tabs.first { $0.id == "t-docs" })
        let docsMenu = source.cardMenu(for: docs).flatMap { $0 }.map(\.title)
        #expect(docsMenu.contains("New Tab Group") && docsMenu.contains("Add Tab to Group…"))
        #expect(source.groups(besides: try #require(tab("t-docs"))).map(\.id) == ["tgrp_1"])
        await source.editGroup(.add(group: "tgrp_1"), "t-docs")
        #expect(tab("t-docs")?.group?.id == "tgrp_1")
        // A member's menu: Remove Tab from Group and the group's own actions.
        let zsh = try #require(source.tabs.first { $0.id == "t-zsh" })
        let zshMenu = source.cardMenu(for: zsh).flatMap { $0 }.map(\.title)
        #expect(zshMenu.contains("Remove Tab from Group") && zshMenu.contains("Tab Group: Red group…"))
        await source.editGroup(.rename("Review"), "t-zsh")
        #expect(tab("t-docs")?.group?.name == "Review")
        await source.editGroup(.save, "t-zsh")
        #expect(tab("t-zsh")?.group?.isSaved == true)
        // A refusal puts membership back.
        backend.failNext = "no such group"
        await source.editGroup(.remove, "t-docs")
        #expect(tab("t-docs")?.group?.id == "tgrp_1")
        #expect(source.toastText == "Remove Tab from Group didn't work on Aziz's Mac Studio.")
        await source.editGroup(.ungroup, "t-zsh")
        #expect(tab("t-zsh")?.group == nil && tab("t-docs")?.group == nil)
        // Close Tab Group closes every member once the Mac did.
        store.updateTab("t-zsh", in: "ws-cmux") { $0.group = WorkspaceTab.TabGroupRef(id: "tgrp_2") }
        store.updateTab("t-docs", in: "ws-cmux") { $0.group = WorkspaceTab.TabGroupRef(id: "tgrp_2") }
        await source.editGroup(.close, "t-zsh")
        #expect(tab("t-zsh") == nil && tab("t-docs") == nil)
        #expect(backend.groupEdits.last == .close)
    }

    /// The group's own page (the Mac's chip menu): a member's Tab Group row pushes it; color, icon
    /// and collapse show at once and reach the Mac; a refusal puts the color back; New Tab in Group
    /// opens the Mac's new tab in the group; a move to a new workspace leaves the page.
    @Test func tabGroupPageActions() async throws {
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let (store, source) = make(backend: backend)
        func tab(_ id: String) -> WorkspaceTab? { store.workspace(id: "ws-cmux")?.tabs.first { $0.id == id } }
        for id in ["t-zsh", "t-docs"] {
            store.updateTab(id, in: "ws-cmux") { $0.group = WorkspaceTab.TabGroupRef(id: "tgrp_1", name: "Jobs", color: "red") }
        }
        let zsh = try #require(source.tabs.first { $0.id == "t-zsh" })
        let row = try #require(source.cardMenu(for: zsh).flatMap { $0 }.first { $0.id == "tab-group-actions" })
        row.action()
        #expect(source.route == .tabGroup("tgrp_1"))
        #expect(source.members(ofGroup: "tgrp_1").map(\.id) == ["t-zsh", "t-docs"])
        await source.editGroup(.setColor("cyan"), group: "tgrp_1")
        #expect(tab("t-docs")?.group?.color == "cyan")
        await source.editGroup(.setIcon("hammer"), group: "tgrp_1")
        #expect(tab("t-zsh")?.group?.icon == "hammer")
        await source.editGroup(.setCollapsed(true), group: "tgrp_1")
        #expect(tab("t-zsh")?.group?.isCollapsed == true)
        await source.editGroup(.setIcon(nil), group: "tgrp_1")
        #expect(tab("t-zsh")?.group?.icon == nil)
        backend.failNext = "no such group"
        await source.editGroup(.setColor("orange"), group: "tgrp_1")
        #expect(tab("t-zsh")?.group?.color == "cyan")
        #expect(source.toastText == "Set Tab Group Color didn't work on Aziz's Mac Studio.")
        #expect(backend.groupEdits == [.setColor("cyan"), .setIcon("hammer"), .setCollapsed(true), .setIcon(nil)])
        #expect(source.canMoveGroup("tgrp_1", forward: true))
        await source.newTabInGroup("tgrp_1")
        #expect(source.openedTab != nil && source.route == nil)
        source.route = .tabGroup("tgrp_1")
        await source.editGroup(.moveToSplit(.down), group: "tgrp_1")
        await source.editGroup(.moveToNewWorkspace, group: "tgrp_1")
        #expect(backend.groupEdits.suffix(2) == [.moveToSplit(.down), .moveToNewWorkspace])
        #expect(source.route == nil && source.toastText == "Moved Jobs to a new workspace.")
    }

    /// Screens: each tab's card names its screen when the Mac lists more than one, and the
    /// Screens page's actions reach the Mac. The page menu has no Screens row for now (hidden
    /// until the page is redesigned, Aziz 2026-12-06); the page stays for that redesign.
    @Test func screensPageActionsReachTheMac() async throws {
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let (store, source) = make(backend: backend)
        let ids = try #require(store.workspace(id: "ws-cmux")?.tabs.map(\.id))
        let first = MacScreen(id: 1, isActive: true, activePane: 1, panes: [1], tabIDs: Array(ids.dropLast()))
        let second = MacScreen(id: 2, name: "logs", activePane: 2, panes: [2], tabIDs: [ids.last!])
        store.updateWorkspace("ws-cmux") { $0.screens = [first, second] }
        let workspace = try #require(source.workspace)
        #expect(workspace.screenLabel(ofTab: ids[0]) == "Screen 1" && workspace.screenLabel(ofTab: ids.last!) == "logs")
        let kit = try #require(source.tabs.first)
        #expect(!source.pageMenu(for: kit).flatMap { $0 }.contains { $0.id == "screens" })
        source.route = .screens
        #expect(source.tabs(on: second).map(\.id) == [ids.last!])
        await source.selectScreen(second)
        await source.selectScreen(first)  // already current: nothing sent
        await source.renameScreen(second, to: "  build ")
        await source.renameScreen(second, to: "   ")  // empty: nothing sent
        await source.newScreen()
        await source.closeScreen(second)
        #expect(backend.screenEdits == ["select 2", "rename 2 build", "new", "close 2"])
        #expect(store.workspace(id: "ws-cmux")?.tabs.contains { $0.id == ids.last! } == false)
        // One screen: no screen label on cards.
        store.updateWorkspace("ws-cmux") { $0.screens = [first] }
        #expect(source.workspace?.screenLabel(ofTab: ids[0]) == nil)
    }

    /// Fork Conversation to a new workspace: the toast names the workspace on this chat's Mac,
    /// even when another Mac lists a tab with the same surface id first.
    @Test func forkToANewWorkspaceNamesThisMacsWorkspace() async throws {
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        let backend = ForkToWorkspaceBackend(store: store)
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", creator: WorkspaceCreator(store: store, backend: backend))
        let chat = try #require(source.workspaceTab("t-claude"))
        await source.fork("t-claude", to: .workspace)
        #expect(source.toastText == "Forked \(chat.title) to Forked Here.")
    }

    @Test func forkArchiveAndDuplicateAChat() async throws {
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let (store, source) = make(backend: backend)
        let claude = try #require(source.tabs.first { $0.id == "t-claude" })
        let menu = source.pageMenu(for: claude).flatMap { $0 }.map(\.title)
        #expect(menu.contains("Fork Conversation…") && menu.contains("Archive") && menu.contains("Duplicate Tab"))
        // Fork Conversation… asks where (the Mac's fork destinations); In a New Tab is the fork beside it.
        source.pageMenu(for: claude).flatMap { $0 }.first { $0.title == "Fork Conversation…" }?.action()
        #expect(source.forkingTab?.id == "t-claude")
        let count = source.tabs.count
        await source.fork("t-claude", to: .tab)
        #expect(source.forkingTab == nil)
        #expect(source.tabs.count == count + 1)
        #expect(source.activeTabID == source.tabs.last?.id && source.openedTab == source.tabs.last?.id)
        // acpmux's refusal of a Mac-started Claude chat, in its own words.
        backend.failNext = nil
        let refusing = RefusingForkBackend()
        let (_, refused) = make(backend: refusing)
        await refused.fork("t-claude")
        // In the Mac's own words, naming the Mac ("your Mac" reads as its name on the phone).
        #expect(refused.toastText == "This chat runs with Aziz's Mac Studio's Claude permissions. Start a new chat from this device to control it remotely.")
        await source.archive("t-claude")
        #expect(backend.archived == ["t-claude"])
        #expect(store.workspace(id: "ws-cmux")?.tabs.contains { $0.id == "t-claude" } == false)
    }

    /// Finding 4: a browser tab on about:blank has no address; the field (and VoiceOver) reads
    /// its placeholder, never "about:blank".
    @Test func aBlankBrowserTabHasNoAddress() throws {
        let (store, source) = make()
        store.appendTab(WorkspaceTab(id: "t-blank", kind: .browser, title: "New Tab", url: URL(string: "about:blank")), to: "ws-cmux")
        let blank = try #require(source.tabs.first { $0.id == "t-blank" })
        #expect(blank.address.label == "Search or enter website")
        #expect(blank.subtitle.isEmpty)
    }

    @Test func aConfirmedNewTabOpensOnceTheMacListsIt() async {
        let (_, source) = make(backend: MockWorkspaceCreationBackend(latency: .milliseconds(50)))
        // The waiting path (Horizontal Tabs or `tabs.newTabNow` off); the default opens the tab at
        // once (NewTabNowSourceTests).
        source.newTabNowOn = { false }
        let count = source.tabs.count
        _ = await source.createTab(source.newTabOptions.first { $0.id == "terminal" }!)
        #expect(source.tabs.count == count)
        for _ in 0..<200 where source.openedTab == nil { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(source.tabs.count == count + 1)
        #expect(source.openedTab == source.tabs.last?.id)
        #expect(source.activeTabID == source.tabs.last?.id)
    }

    @Test func withoutAMacNoTabsAreMade() async {
        let (_, source) = make(backend: nil)
        #expect(source.newTabOptions.isEmpty)
        let id = await source.requestTab(TabsKitNewTabOption(id: "terminal", title: "New Terminal", systemImage: "apple.terminal", kind: .terminal))
        #expect(id == nil)
        #expect(source.tabs.count == 3)
        let closed = await source.close("t-zsh")
        #expect(!closed)
        #expect(source.tabs.count == 3)
    }

    /// User 2026-11-11: a workspace opens on its layout's leftmost, topmost pane's active
    /// tab, not on the last tab used on this device nor on the Mac's focused pane.
    @Test func opensOnTheTopLeftPanesActiveTab() {
        let (store, _) = make(["ws-cmux": "t-docs"])
        var ws = store.workspace(id: "ws-cmux")!
        ws.activeTabID = "t-docs"
        // t-claude | (t-zsh, t-docs active) stacked over nothing: the right pane is focused on the Mac.
        ws.layout = WorkspaceLayout(screens: [.init(id: 1, isActive: true, panes: [
            .init(id: 2, tabIDs: ["t-zsh", "t-docs"], activeTabID: "t-docs", isFocused: true),
            .init(id: 1, tabIDs: ["t-claude"], activeTabID: "t-claude"),
        ], root: .split(id: 9, axis: .horizontal, ratio: 0.5, first: .pane(1), second: .pane(2)))])
        store.workspaces = store.workspaces.map { $0.id == ws.id ? ws : $0 }
        #expect(WorkspaceTabsSource(store: store, workspaceID: "ws-cmux").activeTabID == "t-claude")
        // The top-left pane's active tab, not its first.
        ws.layout?.screens[0].panes[1] = .init(id: 1, tabIDs: ["t-claude", "t-zsh"], activeTabID: "t-zsh")
        ws.layout?.screens[0].panes[0] = .init(id: 2, tabIDs: ["t-docs"], activeTabID: "t-docs", isFocused: true)
        store.workspaces = store.workspaces.map { $0.id == ws.id ? ws : $0 }
        #expect(WorkspaceTabsSource(store: store, workspaceID: "ws-cmux").activeTabID == "t-zsh")
    }

    @Test func everyActivationIsRemembered() {
        let (store, source) = make()
        source.activate("t-zsh")
        #expect(store.lastTabByWorkspace["ws-cmux"] == "t-zsh")
        #expect(store.lastActiveTabByWorkspace["ws-cmux"] == "t-zsh")
    }

    /// Back to the list and into the workspace again (a new screen, as the list's tap pushes):
    /// the tab that was on screen, not the first (Leo 2026-11-14).
    @Test func reenteringTheWorkspaceOpensTheTabLeftOnScreen() {
        let (store, first) = make()
        first.opened()
        #expect(first.activeTabID == "t-claude")
        first.activate("t-zsh")
        let reentered = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux")
        #expect(reentered.activeTabID == "t-zsh")
        reentered.opened()
        #expect(reentered.activeTabID == "t-zsh")
    }

    /// A notification or Feed item for a tab of the workspace already on screen rebuilds its
    /// page: the old page must leave the request to the new one, which opens on that tab.
    @Test func aRequestWhileTheWorkspaceIsUpIsLeftForTheRebuiltPage() async {
        let (store, old) = make()
        old.opened()
        #expect(old.activeTabID == "t-claude")
        store.requestOpen(tabID: "t-docs", in: "ws-cmux")
        _ = old.tabs
        await Task.yield()
        await Task.yield()
        #expect(store.requestedTabByWorkspace["ws-cmux"] == "t-docs")
        let rebuilt = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux")
        #expect(rebuilt.activeTabID == "t-docs")
        rebuilt.opened()
        #expect(store.requestedTabByWorkspace["ws-cmux"] == nil)
    }

    @Test func aRequestedTabIsTakenOnceThenTheTabLeftOnScreenOpens() {
        let (store, _) = make()
        store.requestOpen(tabID: "t-docs", in: "ws-cmux")
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux")
        #expect(source.activeTabID == "t-docs")
        source.opened()
        #expect(store.requestedTabByWorkspace["ws-cmux"] == nil)
        #expect(source.activeTabID == "t-docs")
        source.activate("t-zsh")
        // The request is spent: the next screen opens where this one was left.
        #expect(WorkspaceTabsSource(store: store, workspaceID: "ws-cmux").activeTabID == "t-zsh")
    }

    @Test func closingTheActiveTabActivatesItsNeighbor() async {
        let (store, source) = make()
        source.activate("t-zsh")
        let closed = await source.close("t-zsh")
        #expect(closed)
        #expect(source.activeTabID == "t-docs")
        #expect(store.lastTabByWorkspace["ws-cmux"] == "t-docs")
        #expect(source.tabs.map(\.id) == ["t-claude", "t-docs"])
    }

    @Test func newTabsGoLastAndBecomeActive() async {
        let (store, source) = make()
        let option = source.newTabOptions.first { $0.id == "terminal" }!
        let id = await source.requestTab(option)
        #expect(source.tabs.last?.id == id)
        #expect(source.activeTabID == id)
        #expect(store.lastTabByWorkspace["ws-cmux"] == id)
    }

    @Test func tabsMapToTabsKitChrome() {
        let (_, source) = make()
        let tabs = Dictionary(uniqueKeysWithValues: source.tabs.map { ($0.id, $0) })
        #expect(tabs["t-claude"]?.kind == TabsKitTabKind("agent"))
        #expect(tabs["t-claude"]?.features == [.history, .pageMenu])
        // No page history: back leaves the workspace, so it is enabled.
        #expect(tabs["t-claude"]?.navigation.canGoBack == true)
        #expect(tabs["t-zsh"]?.kind == .terminal)
        #expect(tabs["t-zsh"]?.statusBarStyle == .lightContent)
        #expect(tabs["t-docs"]?.kind == .web)
        // A web page's controls, and its ‹ › in the horizontal tabs' bottom row (`BrowserBottomRow`) instead of
        // the Thumb Dock (#73937).
        #expect(tabs["t-docs"]?.features == [.web, .accessoryHistory])
        if case .url(let display, _, _)? = tabs["t-docs"]?.address {
            #expect(display == "developer.apple.com")
        } else {
            Issue.record("browser tab should show its host")
        }
    }

    @Test func backLeavesTheWorkspaceWithoutPageHistory() {
        let (_, source) = make()
        var left = 0
        source.exit = { left += 1 }
        source.goBack("t-claude")
        source.goBack("t-docs")
        #expect(left == 2)
    }
}
/// A terminal content that adds its own page menu actions and records grid prep.
@MainActor final class RecordingTerminalContent: TerminalTabContent {
    var prepared: [String] = []
    var performed: [String] = []

    func page(for tab: WorkspaceTab, in workspace: Workspace, context: TerminalTabContext) -> AnyView { AnyView(EmptyView()) }
    func card(for tab: WorkspaceTab, in workspace: Workspace) -> AnyView { AnyView(EmptyView()) }
    func overviewWillAppear(active tab: WorkspaceTab) { prepared.append(tab.id) }
    var focused: [String] = []
    func focusInput(for tab: WorkspaceTab, in workspace: Workspace) { focused.append(tab.id) }
    func actions(for tab: WorkspaceTab, in workspace: Workspace) -> [TerminalTabAction] {
        [TerminalTabAction(title: "Files and Links", systemImage: "folder") { self.performed.append("files") },
         TerminalTabAction(title: "Paste", systemImage: "doc.on.clipboard") { self.performed.append("paste") }]
    }
}

@MainActor @Suite struct TerminalTabEmbeddingTests {
    @Test func terminalActionsLeadThePageMenu() throws {
        let content = RecordingTerminalContent()
        let store = AppStore.mock(tabMemory: .inMemory(["ws-cmux": "t-zsh"]))
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", terminal: content)
        let kit = try #require(source.tabs.first { $0.id == "t-zsh" })
        let groups = source.pageMenu(for: kit)
        #expect(groups.first?.map(\.title) == ["Files and Links", "Paste"])
        // Design/terminal P1: Back leaves the workspace, so no "All Workspaces". Command Palette…
        // (#32570) leads the layout group, which has no Mention in Chief… here (no Chief), and
        // ends with the Copy rows (the mock tab has the Mac's ids; copying needs no edit rights);
        // Reveal in Workspaces List (the Mac's Reveal Workspace in Sidebar) has its own group.
        #expect(groups.map { $0.map(\.title) } == [["Files and Links", "Paste"], ["Copy Directory"],
                                                    ["Command Palette…", "Copy Tab Link", "Copy Tab ID", "Copy Pane Link", "Copy Pane ID", "Copy IDs"],
                                                    ["Reveal in Workspaces List"], ["Close Tab"]])
        groups.first?.first?.action()
        #expect(content.performed == ["files"])
    }

    /// Round 2: new chats and terminals open with the keyboard up; existing ones do not.
    @Test func newWorkspacesAndTabsOpenReadyToType() async throws {
        let content = RecordingTerminalContent()
        let store = AppStore.mock(tabMemory: .inMemory(["ws-cmux": "t-claude"]))
        // Opening an existing workspace leaves the keyboard down.
        let existing = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", terminal: content)
        existing.pageAppeared("t-claude")
        #expect(existing.surface("t-claude").composerFocused == false)
        // A workspace this phone just created opens focused (agent chat).
        store.requestFocusOnOpen("ws-cmux")
        let created = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", terminal: content,
                                          creator: WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero)))
        created.pageAppeared("t-claude")
        #expect(created.surface("t-claude").composerFocused)
        // A new terminal tab raises the keyboard on its composer.
        let id = await created.requestTab(try #require(created.newTabOptions.first { $0.id == "terminal" }))
        #expect(content.focused == [try #require(id)])
    }

    /// verify/e2e-matrix.md #4: the navigation destination builds a
    /// `WorkspaceScreen` on every update it re-runs; building one (and its
    /// source) must not write the store, or the update re-invalidates
    /// itself forever. The writes happen once, when the screen appears.
    @Test func buildingAWorkspaceScreenWritesNothing() throws {
        let content = RecordingTerminalContent()
        let store = AppStore.mock(tabMemory: .inMemory(["ws-cmux": "gone"]))
        store.requestFocusOnOpen("ws-cmux")
        let notified = ObservedChanges()
        withObservationTracking { Self.readAll(store) } onChange: { notified.count += 1 }
        var source: WorkspaceTabsSource?
        for _ in 0..<5 {
            _ = WorkspaceScreen(store: store, workspaceID: "ws-cmux", terminal: content)
            source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", terminal: content)
        }
        #expect(notified.count == 0)
        let opened = try #require(source)
        #expect(opened.activeTabID == "t-claude")
        // Appearing remembers the tab and consumes the focus request, once.
        opened.opened()
        #expect(notified.count == 1)
        #expect(store.lastTabByWorkspace["ws-cmux"] == "t-claude")
        #expect(!store.wantsFocusOnOpen("ws-cmux"))
        opened.pageAppeared("t-claude")
        #expect(opened.surface("t-claude").composerFocused)
    }

    /// Runs like a SwiftUI destination update: again while an observation
    /// installed before the run saw a change.
    @Test func aDestinationUpdateSettles() {
        let content = RecordingTerminalContent()
        let store = AppStore.mock(tabMemory: .inMemory())
        var runs = 0
        let dirty = ObservedChanges()
        dirty.count = 1
        while dirty.count > 0, runs < 20 {
            dirty.count = 0
            runs += 1
            withObservationTracking { Self.readAll(store) } onChange: { dirty.count += 1 }
            _ = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", terminal: content).activeTabID
        }
        #expect(runs == 1)
    }

    final class ObservedChanges: @unchecked Sendable {
        var count = 0
    }

    static func readAll(_ store: AppStore) {
        _ = store.workspaces
        _ = store.lastTabByWorkspace
        _ = store.focusOnOpenWorkspaceIDs
        _ = store.workspaceAliases
        _ = store.pendingWorkspaceIDs
        _ = store.teams
        _ = store.seenAt
    }

    @Test func gridOpeningPreparesTheActiveTerminalCard() {
        let content = RecordingTerminalContent()
        let store = AppStore.mock(tabMemory: .inMemory())
        store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", terminal: content)
        source.overviewWillAppear()
        source.activate("t-claude")
        source.overviewWillAppear()
        #expect(content.prepared == ["t-zsh"])
    }
}
#endif

/// A Mac whose terminals run `programs` (`process-info`).
@MainActor final class ProgramsBackend: WorkspaceCreationBackend {
    let programs: [String]
    init(programs: [String]) { self.programs = programs }
    func canCreate(on macID: String) -> Bool { true }
    func options(on macID: String) -> WorkspaceCreationOptions { .basic }
    func create(_ request: NewWorkspaceRequest, placeholder: Workspace) async throws -> Workspace { placeholder }
    func closeTab(_ tab: WorkspaceTab, in workspace: Workspace) async throws {}
    func runningPrograms(of tabs: [WorkspaceTab], in workspace: Workspace) async -> [String] { programs }
}

/// Fork Conversation to a new workspace on the chat's Mac (`mac-studio`): the copy (`s41`) lands
/// in "Forked Here"; another Mac lists a tab with the same surface id first.
@MainActor final class ForkToWorkspaceBackend: WorkspaceCreationBackend, WorkspacePaneBackend {
    let store: AppStore
    init(store: AppStore) { self.store = store }
    func canCreate(on macID: String) -> Bool { true }
    func options(on macID: String) -> WorkspaceCreationOptions { .basic }
    func create(_ request: NewWorkspaceRequest, placeholder: Workspace) async throws -> Workspace { placeholder }
    func canEditTabs(on macID: String) -> Bool { true }
    func canEditPanes(on macID: String) -> Bool { true }
    func forkAgentChat(_ tab: WorkspaceTab, to destination: ChatForkDestination, in workspace: Workspace) async throws -> WorkspaceTab {
        let copy = WorkspaceTab(id: "s41", kind: .agent, title: tab.title, subtitle: "", harness: "claude")
        func place(_ id: String, mac: String, title: String) -> Workspace {
            Workspace(id: id, macID: mac, title: title, directory: "~", tabs: [copy], lastActivityAt: Date())
        }
        store.workspaces.insert(place("ws-elsewhere", mac: "mac-other", title: "Other Mac"), at: 0)
        store.workspaces.append(place("ws-forked", mac: workspace.macID, title: "Forked Here"))
        return copy
    }
    func split(_ pane: Int, _ direction: PaneSplit, in workspace: Workspace) async throws -> WorkspaceTab { throw CancellationError() }
    func newPane(from pane: Int, column: Bool, in workspace: Workspace) async throws -> WorkspaceTab { throw CancellationError() }
    func toggleZoom(_ pane: Int, in workspace: Workspace) async throws {}
    func swap(_ pane: Int, _ direction: PaneSwap, in workspace: Workspace) async throws {}
    func renamePane(_ pane: Int, to name: String, in workspace: Workspace) async throws {}
    func closePane(_ pane: Int, in workspace: Workspace) async throws {}
    func equalizeSplits(in workspace: Workspace) async throws -> Int { 0 }
    func undoLayout(in workspace: Workspace, confirming confirmation: LayoutUndoConfirmation?) async throws -> LayoutUndoOutcome { .undone }
    func moveTab(_ tab: WorkspaceTab, toNewSplit edge: TabSplitEdge, in workspace: Workspace) async throws {}
    func moveTabToNewColumn(_ tab: WorkspaceTab, in workspace: Workspace) async throws {}
    func moveTab(_ tab: WorkspaceTab, toPane pane: Int, in workspace: Workspace) async throws {}
}

/// acpmux refuses a Web fork of a Claude chat the Mac started (D13) with this reason.
@MainActor final class RefusingForkBackend: WorkspaceCreationBackend {
    static let reason = "This chat runs with your Mac's Claude permissions. Start a new chat from this device to control it remotely."
    func canCreate(on macID: String) -> Bool { true }
    func options(on macID: String) -> WorkspaceCreationOptions { .basic }
    func create(_ request: NewWorkspaceRequest, placeholder: Workspace) async throws -> Workspace { placeholder }
    func canEditTabs(on macID: String) -> Bool { true }
    func forkAgentChat(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError(Self.reason, isForPerson: true)
    }
}
