#if os(iOS)
import CmuxMobileModel
import CmuxTabsKit
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// A New Tab pick as it ships (#73890: Settings › Horizontal Tabs and `tabs.newTabNow`, both on by
/// default; Aziz, 2026-12-01: "always warm so that the user experiences no delay when they open a
/// new tab"). The tab opens here at once, with no "Opening…" wait (`pendingTabTitle` stays nil),
/// and the Mac's tab takes its place and its views when it comes. WorkspacesTests' pick tests
/// cover the waiting path (`newTabNowOn` off), which Horizontal Tabs off still takes.
@MainActor @Suite struct NewTabNowSourceTests {
    func make() -> (AppStore, WorkspaceTabsSource, MockWorkspaceCreationBackend) {
        let backend = MockWorkspaceCreationBackend(latency: .milliseconds(50))
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", creator: WorkspaceCreator(store: store, backend: backend))
        source.newTabNowOn = { true }
        return (store, source, backend)
    }

    /// The tabs opened here that still wait for their Mac's tab.
    func waiting(_ source: WorkspaceTabsSource) -> [TabsKitTab] {
        source.tabs.filter { WorkspaceTab.isProvisional($0.id) }
    }

    /// Waits (at most 2 s) until a Mac tab took every local tab's place.
    func bound(_ source: WorkspaceTabsSource) async {
        for _ in 0..<200 where !waiting(source).isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// The workspace's tabs as the Mac lists them.
    func macTabs(_ store: AppStore) -> [String] {
        store.workspace(id: "ws-cmux")?.tabs.map(\.id) ?? []
    }

    /// New Agent Chat With… opens the chooser and nothing else; the chat picked there opens at
    /// once, and the Mac's chat is that same tab.
    @Test func newAgentChatWithOpensTheChooserThenTheChatAtOnce() async throws {
        let (store, source, _) = make()
        let before = source.tabs.map(\.id)
        let macBefore = macTabs(store)
        _ = await source.createTab(try #require(source.newTabOptions.first { $0.title == "New Agent Chat With…" }))
        #expect(source.choosingAgent)
        #expect(source.pendingTabTitle == nil)
        #expect(source.tabs.map(\.id) == before)

        source.startAgentChat(AgentChatStart(harness: "claude", model: "sonnet"))
        #expect(!source.choosingAgent)
        let local = try #require(waiting(source).first)
        #expect(waiting(source).count == 1)
        #expect(source.pendingTabTitle == nil)
        #expect(source.workspaceTab(local.id)?.kind == .agent)
        #expect(source.activeTabID == local.id)
        #expect(source.openedTab == local.id)

        await bound(source)
        #expect(waiting(source).isEmpty)
        #expect(source.tabs.count == before.count + 1)
        let made = try #require(source.tabs.first { !before.contains($0.id) })
        #expect(made.viewID == local.id)
        #expect(source.workspaceTab(made.id)?.kind == .agent)
        #expect(source.activeTabID == made.id)
        #expect(macTabs(store).filter { !macBefore.contains($0) } == [made.id])
    }

    /// The terminal opens at once, and once the Mac lists its tab there is still one new tab: the
    /// Mac's, with the local tab's views (nothing on screen moves), active.
    @Test func aConfirmedNewTabOpensAtOnceAndOnlyOnce() async throws {
        let (store, source, _) = make()
        let before = source.tabs.map(\.id)
        let macBefore = macTabs(store)
        let returned = await source.createTab(try #require(source.newTabOptions.first { $0.id == "terminal" }))
        #expect(returned == nil)
        let local = try #require(waiting(source).first)
        #expect(source.tabs.count == before.count + 1)
        #expect(source.pendingTabTitle == nil)
        #expect(source.workspaceTab(local.id)?.kind == .terminal)
        #expect(source.activeTabID == local.id)
        #expect(source.openedTab == local.id)
        #expect(macTabs(store) == macBefore)

        await bound(source)
        #expect(waiting(source).isEmpty)
        #expect(source.tabs.count == before.count + 1)
        let made = try #require(source.tabs.first { !before.contains($0.id) })
        #expect(made.viewID == local.id)
        #expect(source.workspaceTab(made.id)?.kind == .terminal)
        #expect(source.activeTabID == made.id)
        #expect(macTabs(store).filter { !macBefore.contains($0) } == [made.id])
    }

    /// Refused: the Mac's workspace gains no tab, every card that was there stays exactly as it was,
    /// and no toast says so (Aziz, I37). What the refused local tab itself shows is I17's.
    @Test func aRefusedNewTabLeavesTheMacsTabsAndTheOtherCardsUntouched() async throws {
        let (store, source, backend) = make()
        backend.failNext = "cwd is refused: a remote WebSocket connection may use only a known project or a configured webRoots folder"
        let before = source.tabs.map { [$0.id, $0.title, $0.subtitle] }
        let macBefore = macTabs(store)
        _ = await source.createTab(try #require(source.newTabOptions.first { $0.id == "agent" }))
        #expect(source.pendingTabTitle == nil)
        for _ in 0..<200 where backend.failNext != nil { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(backend.failNext == nil, "the Mac was asked and refused")
        #expect(macTabs(store) == macBefore)
        #expect(source.tabs.filter { !WorkspaceTab.isProvisional($0.id) }.map { [$0.id, $0.title, $0.subtitle] } == before)
        #expect(source.pendingTabTitle == nil)
        #expect(source.toastText == nil)
    }
}
#endif
