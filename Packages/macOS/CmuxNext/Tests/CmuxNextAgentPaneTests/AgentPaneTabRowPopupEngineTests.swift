import AppKit
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Testing
@testable import CmuxNextAgentPane
@testable import CmuxNextPages

/// A native tab-row button's click menu (the chat's "...") is the page's React popover in every chat, whichever engine
/// shows it (RFD 0207). A chat Chromium shows used to refuse it: the popup was measured in the pane's lazy WebKit view,
/// which no window holds there, so the button drew the native menu instead and two panes of one window showed two
/// different menus (Leo 2026-12-10: "there is swift on one pane and react on the other for some reason").
@Suite(.serialized, .closesItsWindows, .inTreePagesOff)
@MainActor
struct AgentPaneTabRowPopupEngineTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private func pane(chromium: FakeChromiumHosting?) async throws -> (AgentPaneView, NSWindow) {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file),
                                              pageHost: true, testRoot: true, chromium: chromium))
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        if chromium != nil { await view.page?.chromiumStart?.value }
        let window = NSWindow(contentRect: view.bounds, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        return (view, window)
    }

    @Test func aChromiumChatOpensThePagePopupNotTheNativeMenu() async throws {
        let (view, window) = try await pane(chromium: FakeChromiumHosting())
        defer { view.page?.close(); window.close() }
        #expect(view.page?.showsChromium == true)
        #expect(view.model.tabRow.nativeToolsEnabled)
        let opened = view.openTabRowToolPopup("chat-menu", windowRect: NSRect(x: 760, y: 570, width: 28, height: 28))
        #expect(opened, "a Chromium chat refused the page popup, so its \"...\" drew the native menu")
        #expect(view.page?.webKitViewIfLoaded == nil, "measuring the popup built a WebKit view the chat never shows")
        #expect(view.chatCSSGeometry.view === view.page)
    }

    @Test func aWebKitChatOpensThePagePopup() async throws {
        let (view, window) = try await pane(chromium: nil)
        defer { view.page?.close(); window.close() }
        #expect(view.page?.showsChromium == false)
        let opened = view.openTabRowToolPopup("chat-menu", windowRect: NSRect(x: 760, y: 570, width: 28, height: 28))
        #expect(opened)
        #expect(view.chatCSSGeometry.view.window === window)
    }
}
