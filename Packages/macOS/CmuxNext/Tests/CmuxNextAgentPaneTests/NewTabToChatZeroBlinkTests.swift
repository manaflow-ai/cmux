import AppKit
import CmuxNextDesign
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Regression tests for zero-blink native surface, theme, and top-bar continuity when a New Tab
/// page leaves for a starting Agent Chat (`newTab.viewShown { shown: false }`) and later adopts its
/// session (`persistSession` / `adoptSession`).
@Suite(.serialized)
@MainActor
struct NewTabToChatZeroBlinkTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static func makeView(newTab: Bool = true) throws -> AgentPaneView {
        _ = NSApplication.shared
        let model = AgentPaneModel(host: NoHost(), newTab: newTab ? AgentPaneNewTab(kind: .agent) : nil)
        return try #require(AgentPaneView(model: model, source: .bundled(URL(filePath: "/dev/null"))))
    }

    @Test func surfaceKindAndTopBarFlipImmediatelyOnNewTabLeaveAndDoNotFlashAgainOnSessionAdopt() async throws {
        let view = try Self.makeView(newTab: true)
        let bar = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 38))
        view.topBar.set(bar, height: { 38 })
        var themeScripts: [String] = []
        view.evaluateScript = { script in
            if script.contains("cmuxTheme") || script.contains("--cmux-surface-background") {
                themeScripts.append(script)
            }
        }
        view.applyTheme(force: true)
        themeScripts.removeAll()

        #expect(view.surfaceKind == .newTabPage)
        #expect(view.topBar.shows == true)
        #expect(bar.isHidden == false)

        // Phase 1: User presses Enter -> page reports `newTab.viewShown { shown: false }` before session/new finishes.
        _ = await view.model.respond(to: .newTabViewShown(false))

        #expect(view.topBar.drawsNewTab == false)
        #expect(view.surfaceKind == .agentPane)
        #expect(view.topBar.shows == false)
        #expect(bar.isHidden == true)

        let scriptsAfterLeave = themeScripts.count

        // Phase 2: 500ms later, `session/new` resolves -> adoptSession clears `model.newTab` and caller runs `applyTheme()`.
        view.model.adoptSession("sess-new-1")
        view.applyTheme()

        #expect(view.model.newTab == nil)
        #expect(view.surfaceKind == .agentPane)
        #expect(view.topBar.shows == false)
        #expect(bar.isHidden == true)
        #expect(themeScripts.count == scriptsAfterLeave, "adopting the session after leaving New Tab must not push a second delayed theme flash")
    }

    @Test func failedStartRestoresNewTabSurfaceAndTopBarCleanly() async throws {
        let view = try Self.makeView(newTab: true)
        let bar = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 38))
        view.topBar.set(bar, height: { 38 })

        _ = await view.model.respond(to: .newTabViewShown(false))
        #expect(view.surfaceKind == .agentPane)
        #expect(bar.isHidden == true)

        // Start fails before any session opens -> page returns to New Tab (`newTab.viewShown { shown: true }`).
        _ = await view.model.respond(to: .newTabViewShown(true))
        #expect(view.topBar.drawsNewTab == true)
        #expect(view.surfaceKind == .newTabPage)
        #expect(view.topBar.shows == true)
        #expect(bar.isHidden == false)
    }

    @Test func onNewTabChangeFiresOnceOnLeaveAndZeroTimesOnSubsequentAdoptSession() async {
        let model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent))
        var changes = 0
        model.onNewTabChange = { changes += 1 }

        _ = await model.respond(to: .newTabViewShown(false))
        #expect(changes == 1)
        #expect((model.newTab != nil && !model.newTabViewLeft) == false)

        model.adoptSession("sess-new-2")
        #expect(changes == 1, "clearing model.newTab after newTabViewLeft was already true must not trigger a redundant layout/theme pass")
        #expect((model.newTab != nil && !model.newTabViewLeft) == false)
    }

    @Test func newTabThemeEventCarriesMatchingAgentPaneChatTheme() throws {
        let tokens = try Self.makeView(newTab: true).themeTokens
        let newTabEvent = try #require(AgentPageEvent.theme(tokens, surface: .newTabPage))
        let agentEvent = try #require(AgentPageEvent.theme(tokens, surface: .agentPane))

        #expect(agentEvent.value["chatTheme"] == nil, "plain agentPane theme events should not carry chatTheme")
        let chatTheme = try #require(newTabEvent.value["chatTheme"])
        #expect(chatTheme["key"] == agentEvent.value["key"])
        #expect(chatTheme["web"] == agentEvent.value["web"])
        #expect(chatTheme["agent"] == agentEvent.value["agent"])
    }
}
