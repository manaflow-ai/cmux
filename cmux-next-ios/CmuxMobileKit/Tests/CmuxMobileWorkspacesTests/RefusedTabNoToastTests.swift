#if os(iOS)
import CmuxMobileBrowserStream
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// I37 (Aziz, 2026-12-03, on the new-tab refusal card, its toast and the raw "cwd is refused…"
/// line: "I don't like these designs and use of these alerts"): a new tab the Mac refuses shows
/// no toast, card or alert on any path. Nothing is added, the error haptic plays, and the Mac's
/// reason goes to the log. These fail if a refusal toast comes back on a tab-open path.
/// (The + menu's own path, `requestTab`, and its +NewTabNow tab are covered by I17's tests.)
@MainActor @Suite(.serialized) struct RefusedTabNoToastTests {
    /// The Mac's raw remote-guard reason, and one written for the person: neither is shown.
    static let reasons: [(message: String, forPerson: Bool)] = [
        ("cwd is refused: a remote WebSocket connection may use only a known project or a configured webRoots folder", false),
        ("Update cmux on your Mac to open browser tabs from your phone.", true),
        ("pane is gone", false),
    ]

    func make() -> (AppStore, WorkspaceTabsSource, MockWorkspaceCreationBackend) {
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", creator: WorkspaceCreator(store: store, backend: backend))
        return (store, source, backend)
    }

    func refuseNext(_ backend: MockWorkspaceCreationBackend, _ reason: (message: String, forPerson: Bool)) {
        backend.failNext = reason.message
        backend.failNextForPerson = reason.forPerson
    }

    @Test(arguments: NewTabPosition.allCases)
    func newTabBesideATabRefusedShowsNothing(_ position: NewTabPosition) async throws {
        for reason in Self.reasons {
            let (_, source, backend) = make()
            let terminal = try #require(source.tabs.first { source.workspaceTab($0.id)?.kind == .terminal })
            let before = source.tabs.map(\.id)
            refuseNext(backend, reason)
            await source.newTab(besides: terminal.id, at: position)
            #expect(source.tabs.map(\.id) == before)
            #expect(source.toastText == nil, "\(reason.message)")
            #expect(source.pendingTabTitle == nil)
            #expect(source.openedTab == nil)
        }
    }

    @Test func duplicateTabRefusedShowsNothing() async throws {
        for reason in Self.reasons {
            let (_, source, backend) = make()
            let terminal = try #require(source.tabs.first { source.workspaceTab($0.id)?.kind == .terminal })
            let before = source.tabs.map(\.id)
            refuseNext(backend, reason)
            await source.duplicate(terminal.id)
            #expect(source.tabs.map(\.id) == before)
            #expect(source.toastText == nil, "\(reason.message)")
        }
    }

    @Test func aTerminalLinkTheMacRefusesShowsNothing() async {
        for reason in Self.reasons {
            let (_, source, backend) = make()
            var onPhone: [URL] = []
            source.openOnPhone = { onPhone.append($0) }
            let before = source.tabs.map(\.id)
            refuseNext(backend, reason)
            await source.openLink(URL(string: "http://localhost:3000/")!, fromTab: "t-zsh")
            #expect(source.tabs.map(\.id) == before)
            #expect(source.toastText == nil, "\(reason.message)")
            #expect(onPhone.isEmpty)
        }
    }

    @Test func aPagesNewTabTheMacRefusesShowsNothing() async {
        for reason in Self.reasons {
            let (_, source, backend) = make()
            let before = source.tabs.map(\.id)
            refuseNext(backend, reason)
            let request = RemoteBrowserOpenTab(request: 1, url: "https://example.com/", disposition: .foregroundTab, userGesture: true)
            let opened = await source.openLinkTab(request, from: "t-docs")
            #expect(opened == nil)
            #expect(source.tabs.map(\.id) == before)
            #expect(source.toastText == nil, "\(reason.message)")
        }
    }

    @Test func openAddressInNewTabTheMacRefusesShowsNothing() async {
        for reason in Self.reasons {
            let (_, source, backend) = make()
            let before = source.tabs.map(\.id)
            refuseNext(backend, reason)
            let opened = await source.openAddressInNewTab("example.com", besides: "t-docs")
            #expect(opened == nil)
            #expect(source.tabs.map(\.id) == before)
            #expect(source.toastText == nil, "\(reason.message)")
        }
    }

    /// The demo toast (`-cmux-mobile-toast-demo`, placement and gesture captures) is never a refusal.
    @Test func theDemoToastIsNotARefusal() {
        let (_, source, _) = make()
        source.showDemoToast()
        let text = source.toastText ?? ""
        #expect(!text.isEmpty)
        for word in ["cwd", "refused", "doesn't allow", "didn't allow", "Couldn't open", "Can't open"] {
            #expect(!text.contains(word), "\(text)")
        }
    }
}
#endif
