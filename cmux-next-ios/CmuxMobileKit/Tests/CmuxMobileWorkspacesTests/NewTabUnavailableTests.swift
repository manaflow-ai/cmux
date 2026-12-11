#if os(iOS)
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// (+) never hides (Aziz, 2026-12-09: "The + button in horizontal tabs often disappears when the
/// connection isn't active ... If the user tries to make a new tab when [the app] physically
/// can't, we show a toast"). With the Mac's link in each state that makes no tab, the source
/// offers no option (the kit keeps (+) and calls `newTabUnavailable`), and the tap's toast says
/// that state's reason in the Mac's name. Connected, a tap still makes the tab.
@MainActor @Suite(.serialized) struct NewTabUnavailableTests {
    func make() -> (WorkspaceTabsSource, MockWorkspaceCreationBackend) {
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", creator: WorkspaceCreator(store: store, backend: backend))
        return (source, backend)
    }

    nonisolated static let blocks: [NewTabBlock] = [.notConnected, .reconnecting, .offline, .loading, .signedOut]

    @Test(arguments: blocks)
    func eachBlockSaysItsReason(_ block: NewTabBlock) {
        let (source, backend) = make()
        backend.blocked = block
        #expect(source.newTabOptions.isEmpty)
        #expect(source.newTabBlock() == block)
        let before = source.tabs.map(\.id)
        source.newTabUnavailable()
        let text = source.toastText ?? ""
        #expect(text == WorkspaceTabsSource.newTabRefusal(block, macName: source.macName))
        #expect(text.contains(source.macName), "\(text)")
        #expect(source.tabs.map(\.id) == before)
        #expect(source.pendingTabTitle == nil)
    }

    @Test func eachReasonIsItsOwnLine() {
        let lines = Self.blocks.map { WorkspaceTabsSource.newTabRefusal($0, macName: "Studio") }
        #expect(Set(lines).count == lines.count)
        #expect(WorkspaceTabsSource.newTabRefusal(.reconnecting, macName: "Studio") == "Not connected to Studio. Reconnecting…")
        #expect(WorkspaceTabsSource.newTabRefusal(.loading, macName: "Studio") == "Studio is still loading this workspace. New tabs open once it's loaded.")
    }

    @Test func aWorkspaceNotListedYetIsLoading() {
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-not-listed", creator: WorkspaceCreator(store: store, backend: backend))
        #expect(source.newTabOptions.isEmpty)
        #expect(source.newTabBlock() == .loading)
    }

    @Test func noBackendIsNotConnected() {
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", creator: nil)
        #expect(source.newTabOptions.isEmpty)
        #expect(source.newTabBlock() == .notConnected)
    }

    /// Connected: options are offered and a pick still opens the tab on the Mac.
    @Test func connectedStillMakesTheTab() async throws {
        let (source, backend) = make()
        backend.blocked = .reconnecting
        #expect(source.newTabOptions.isEmpty)
        backend.blocked = nil
        let options = source.newTabOptions
        let terminal = try #require(options.first { $0.kind == .terminal })
        let before = Set(source.tabs.map(\.id))
        _ = await source.requestTab(terminal)
        #expect(Set(source.tabs.map(\.id)).subtracting(before).count == 1)
        #expect(source.toastText == nil)
    }
}
#endif
