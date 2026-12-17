#if os(iOS)
import CmuxMobileModel
import CmuxTabsKit
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// T45 fix-forward (Aziz: "Everything should be allowed by default"): a new chat tab the Mac
/// refuses for its folder's trust asks the Mac's question on the phone, through the page's own
/// paths: the + menu (`requestTab`) and New Tab beside a chat (`newTab(besides:)`). Trust Folder
/// records the answer and the tab opens; Not Now opens nothing. Each test fails if its path stops
/// going through ``WorkspaceCreator/askingTrust(parking:_:)``.
@MainActor @Suite(.serialized) struct FolderTrustTabTests {
    func make(trust: Bool) -> (WorkspaceTabsSource, MockWorkspaceCreationBackend, Asked) {
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        backend.refusesUntrustedFolders = true
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        let creator = WorkspaceCreator(store: store, backend: backend)
        let asked = Asked()
        creator.askTrust = { asked.asks.append($0); return trust ? .trust : .notNow }
        return (WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", creator: creator), backend, asked)
    }

    @MainActor final class Asked { var asks: [FolderTrustAsk] = [] }

    func agentOption(_ source: WorkspaceTabsSource) throws -> TabsKitNewTabOption {
        try #require(source.newTabOptions.first { if case .agent = WorkspaceTabsSource.kind(of: $0) { true } else { false } })
    }

    @Test func thePlusMenusNewChatAsksAndOpensAfterTrustFolder() async throws {
        let (source, backend, asked) = make(trust: true)
        let before = source.tabs.map(\.id)
        let id = await source.requestTab(try agentOption(source))
        let opened = try #require(id, "the chat tab opened")
        #expect(!before.contains(opened) && source.tabs.map(\.id).contains(opened))
        #expect(asked.asks.map(\.folder) == ["~/Development/cmux"])
        #expect(asked.asks.map(\.macID) == ["mac-studio"])
        #expect(backend.trustedFolders == ["~/Development/cmux"])
    }

    @Test func newTabBesideAChatAsksAndOpensAfterTrustFolder() async throws {
        let (source, backend, asked) = make(trust: true)
        let chat = try #require(source.tabs.first { source.workspaceTab($0.id)?.kind == .agent })
        let before = source.tabs.map(\.id)
        await source.newTab(besides: chat.id, at: .afterCurrent)
        let opened = try #require(source.openedTab, "the chat tab opened")
        #expect(!before.contains(opened) && source.tabs.map(\.id).contains(opened))
        #expect(asked.asks.count == 1)
        #expect(backend.trustedFolders == ["~/Development/cmux"])
    }

    @Test func notNowOpensNothingAndTrustsNothing() async throws {
        let (source, backend, asked) = make(trust: false)
        let before = source.tabs.map(\.id)
        #expect(await source.requestTab(try agentOption(source)) == nil)
        let chat = try #require(source.tabs.first { source.workspaceTab($0.id)?.kind == .agent })
        await source.newTab(besides: chat.id, at: .afterCurrent)
        #expect(source.tabs.map(\.id) == before)
        #expect(source.openedTab == nil)
        #expect(asked.asks.count == 2)
        #expect(backend.trustedFolders.isEmpty)
    }

    /// Terminals and pages never ask: only an agent's start is the folder's trust.
    @Test func aTerminalTabNeverAsks() async throws {
        let (source, backend, asked) = make(trust: true)
        let terminal = try #require(source.newTabOptions.first { $0.id == "terminal" })
        #expect(await source.requestTab(terminal) != nil)
        #expect(asked.asks.isEmpty && backend.trustedFolders.isEmpty)
    }
}
#endif
