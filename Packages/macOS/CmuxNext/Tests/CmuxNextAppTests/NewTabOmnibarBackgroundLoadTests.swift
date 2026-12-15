import AppKit
import CmuxNextActions
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextBrowserTabs
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextFocus
import CmuxNextTabs
import Foundation
import Testing

/// Regression tests for background-tab eager loading (`TabContentCache.browser(for:loadInBackground:)`)
/// and modified omnibar commits from the New Tab page (`NewTabPage.openOmnibar`).
@MainActor @Suite(.serialized) struct NewTabOmnibarBackgroundLoadTests {
    /// One pane over `tabs`, with the state of the window it stands in. A pane holds that state weakly
    /// (`PaneController.state`): the window owns it, so here the test does, to its end. Without it the pane
    /// opens no session tab and its strip selects nothing.
    private static func setupPane(tabs: [TabSnapshot]) throws -> (AppServices, PaneController, WindowState) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let snapshot = PaneSnapshot(id: PaneID(rawValue: 1), tabs: tabs)
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(PaneID(rawValue: 1)), panes: [snapshot])
        services.daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "w1", screens: [screen])]))
        let model = try #require(services.daemon.store.workspaces.first?.screens.first?.panes.first)
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
        let state = WindowState(record: record)
        let pane = PaneController(pane: model, daemon: services.daemon, layoutPaneID: LayoutPaneID(model.id), services: services,
                                  state: state)
        return (services, pane, state)
    }

    /// `mountPage` (`loadInBackground: true`) configures Chromium to start loading immediately,
    /// whereas normal unshown `browser(for:)` calls leave `startsInBackground == false` so restored tabs stay lazy.
    @Test func browserMountInBackgroundPassesStartsInBackgroundAndRestoredStaysLazy() throws {
        let (services, pane, windowState) = try Self.setupPane(tabs: [
            TabSnapshot(surface: SurfaceID(rawValue: 1), kind: .browser, title: "Example",
                        url: "https://example.com/", browserRenderer: "frontend", browserEngine: BrowserEngineTag.cef.rawValue),
            TabSnapshot(surface: SurfaceID(rawValue: 2), kind: .browser, title: "Restored",
                        url: "https://example.org/", browserRenderer: "frontend", browserEngine: BrowserEngineTag.cef.rawValue),
        ])
        defer { pane.teardown(); withExtendedLifetime(windowState) {} }
        let tab = try #require(services.daemon.store.tab(surface: SurfaceID(rawValue: 1)))
        let tab2 = try #require(services.daemon.store.tab(surface: SurfaceID(rawValue: 2)))
        let mockEngine = MockBrowserEngine(kind: .cef)
        var captured: [BrowserTabConfiguration] = []
        services.cache.browserTabs.cefUnavailable = { nil }
        services.cache.chromiumNow.runs = { true }
        services.cache.chromiumNow.make = { config in
            captured.append(config)
            return mockEngine.makeMockTab(config)
        }
        services.cache.browserTabs.opened(BrowserEngineChoice(engine: .cef, inherited: false), tab.surface, on: services.daemon)
        services.cache.browserTabs.opened(BrowserEngineChoice(engine: .cef, inherited: false), tab2.surface, on: services.daemon)

        _ = services.cache.browser(for: tab, loadInBackground: true)
        let bgConfig = try #require(captured.last)
        #expect(bgConfig.startsInBackground, "background mount must eagerly start Chromium load")
        #expect(bgConfig.initialURL == URL(string: "https://example.com/"))

        _ = services.cache.browser(for: tab2)
        let normalConfig = try #require(captured.last)
        #expect(!normalConfig.startsInBackground, "non-background browser(for:) keeps lazy creation")
        #expect(normalConfig.pane == nil)
    }

    /// Cmd-Return on a lone New Tab page opens a background browser tab without closing or replacing the New Tab page.
    @Test func cmdReturnOnLoneNewTabKeepsNewTabAndOpensBackgroundTab() throws {
        let (services, pane, windowState) = try Self.setupPane(tabs: [TabSnapshot(surface: SurfaceID(rawValue: 2), title: "New Tab")])
        defer { pane.teardown(); withExtendedLifetime(windowState) {} }
        let pageKey = try #require(services.daemon.store.tab(surface: SurfaceID(rawValue: 2))).id
        let agentKey = AgentTabKey(machine: "local", key: pageKey)
        services.agentTabs.newTabPages[agentKey] = (AgentPaneNewTab(kind: .agent), NewTabPageHandler(open: { _, _ in }, jump: { _, _ in }, editShortcut: { _ in }))
        let url = try #require(URL(string: "https://www.google.com/search?q=hello+world"))
        pane.select(StripTabID(pageKey))
        #expect(pane.stripModel.selectedID == StripTabID(pageKey))

        // Exercise `openOmnibarURL` (the same path `NewTabPage.openOmnibar` and `paneField` call) with `.newBackgroundTab`.
        NewTabPage.openOmnibarURL(url, disposition: .newBackgroundTab, in: pane, opener: SurfaceID(rawValue: 2))
        #expect(pane.state?.localBrowserTabs[pane.paneKey].map(\.url) == [url])
        #expect(pane.stripModel.selectedID == StripTabID(pageKey), "background open keeps New Tab selected")
        #expect(services.agentTabs.newTabPages[agentKey] != nil, "New Tab page is not closed")
    }

    /// Pairing links committed via modified omnibar disposition are refused without opening a tab.
    @Test func pairingLinkRefusedOnModifiedNewTabOmnibarOpen() throws {
        let (services, pane, windowState) = try Self.setupPane(tabs: [TabSnapshot(surface: SurfaceID(rawValue: 2), title: "New Tab")])
        defer { pane.teardown(); withExtendedLifetime(windowState) {} }
        let pageKey = try #require(services.daemon.store.tab(surface: SurfaceID(rawValue: 2))).id
        var refusals: [String] = []
        services.registry.refusalObserver = { reason, _ in refusals.append(reason) }
        let pairing = try #require(URL(string: "cmux-vnc://pair?room=test&secret=synthetic"))

        NewTabPage.openOmnibar(pairing, disposition: .newBackgroundTab, from: pageKey, machine: "local", services: services)
        #expect(!refusals.isEmpty, "pairing link must be refused on modified omnibar open")
        #expect(pane.state?.localBrowserTabs[pane.paneKey].isEmpty == true)
    }

    /// `KeyRouter.keyContext` sets `.omnibarFocused` and `listFocus` when a non-browser omnibar
    /// (`NewTabOmnibarRow`, compact `paneField`, `MarkdownOmnibarBar`) holds keyboard focus.
    @Test func keyContextMarksOmnibarFocusedFromFactsForNonBrowserOmnibars() {
        let state = FocusState()
        let facts = KeyFacts(omnibarFocused: true, omnibarListOpen: true)
        let context = KeyRouter.keyContext(for: state, appContext: [], facts: facts)
        #expect(context.bits.contains(.omnibarFocused), "Cmd-Return and Shift-Cmd-Return require omnibarFocused")
        #expect(context[KeyContext.listFocus] == .bool(true), "open suggestion list exposes listFocus")
    }
}
