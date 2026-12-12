import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBrowser
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextFocus
import CmuxNextTestSupport
import Foundation
import Testing

/// New Browser Tab, letters typed at once, then the daemon's reply: the letters typed before the reply were replaced by
/// the next key. At the reply the stand-in's page goes to the daemon's tab (`TabContentCache.moveBrowser`) and the focus
/// is asked to wait for that tab, one step before the pane shows it. In that step the pane still shows the stand-in,
/// whose key holds no page any more. The focus applier read that as a tab that is not shown yet and took the keyboard
/// from the pane; when the pane showed the daemon's tab the omnibar took it back with its text selected, and the next
/// key replaced the text. The page a stand-in handed to its daemon tab is still the pane's while the pane's chrome
/// shows it. A tab whose page is gone still gives the keyboard up.
///
/// A whole window on a workspace of one pane, with no daemon behind it. The test answers the create: the daemon's tab
/// comes in a snapshot and the reply goes through `NewBrowserTabCommand`'s own send. The steps around it are the ones
/// `PaneBrowserTabOpener` runs, in its order. `NewBrowserTabOmnibarFocusTests` checks the same on a live daemon,
/// through the key's own path.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(2)))
struct StandInPageHandOverKeepsOmnibarTests {
    private static let made = SurfaceID(rawValue: 43)
    private static let workspace = "hand-over-ws"
    private static let codes: [Character: UInt16] = ["q": 12, "w": 13, "z": 6, "j": 38, "k": 40, "v": 9]

    /// One workspace with one pane: a terminal tab and, once the daemon answered, the new browser tab.
    private static func tree(answered: Bool) -> DaemonTree {
        var tabs = [TabSnapshot(surface: SurfaceID(rawValue: 1), title: "~")]
        if answered {
            tabs.append(TabSnapshot(surface: made, tabResourceID: ResourceID(rawValue: "tab_43"), kind: .browser,
                                    url: BrowserNewTabPage.blankURL, browserRenderer: "frontend", browserEngine: "webkit"))
        }
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: tabs)
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: LayoutNode.leaf(pane.id), panes: [pane])
        let snapshot = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: workspace), name: "hand over", screens: [screen])
        var tree = DaemonTree(registryID: "s-local", workspaces: [snapshot])
        tree.personal = PersonalState(workspaces: [PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: workspace), index: 0)])
        return tree
    }

    /// A key-down as the app delivers it to a window that is not key (the test's).
    private static func type(_ text: String, in window: NSWindow, router: KeyRouter) {
        for character in text {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, characters: String(character),
                                               charactersIgnoringModifiers: String(character), isARepeat: false, keyCode: codes[character] ?? 0) else { continue }
            if !router.interceptKeyDown(event, in: window) { window.sendEvent(event) }
        }
    }

    /// A new browser tab's stand-in that its pane shows, with the keyboard in its omnibar and `qwz` typed there, before
    /// the daemon answered.
    private struct Typed {
        let services: AppServices
        let controller: WindowController
        let window: NSWindow
        let pane: PaneController
        let pending: NewBrowserTabCommand.Pending
        let intent: UInt64
        let bar: AddressBarView
    }

    private static func withTypedStandIn(_ body: @MainActor (Typed) async throws -> Void) async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]), heldKeyReplay: { event, window, _ in window.sendEvent(event) })
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: Self.tree(answered: false))
        let controller = try #require(services.windows.openWindow(workspaces: [workspace], frame: CGRect(x: 200, y: 200, width: 1200, height: 760)))
        defer { controller.teardown(); controller.window?.close() }
        try await PasswordManagerRouteTests.until({ controller.focusedPane != nil }, report: { "setup: the window shows no pane" })
        let window = try #require(controller.window), pane = try #require(controller.focusedPane)
        let content = try #require(controller.workspaceContent)
        window.orderFrontRegardless() // on screen, never key: the pane draws its frames (a stand-in's chrome comes after its first frame)

        // The opener's steps in the key's turn, with the create answered by the test: the daemon's tab is in the records, then the reply names it.
        let intent = content.beginFocusIntent()
        let command = NewBrowserTabCommand(pane: pane.pane.handle, url: BrowserNewTabPage.blankURL, engine: "webkit", profile: nil)
        let pending = command.intendNow(on: pane.daemon) {
            pane.daemon.store.apply(snapshot: Self.tree(answered: true))
            return Self.made
        }
        pane.selectWhenReported(surface: pending.surface)
        content.expectFocus(on: pending.surface, target: .addressBar, generation: intent)
        @MainActor func bar() -> AddressBarView? { if case .browser(let entry)? = pane.currentContent { entry.chrome?.addressBar } else { nil } }
        try await PasswordManagerRouteTests.until({ pane.showSelected(); return bar()?.editsAsFirstResponder == true }, report: {
            "setup: the stand-in's omnibar never took the keyboard (tab \(pane.currentTabKey ?? "none"), first responder \(String(describing: window.firstResponder)))"
        })
        try #require(pane.currentTabKey == pending.tab, "setup: the pane does not show the stand-in")
        let shown = try #require(bar())
        Self.type("qwz", in: window, router: services.keyRouter)
        try #require(shown.displayedText == "qwz", "setup: the omnibar shows \(shown.displayedText), not the typed qwz")
        try await body(Typed(services: services, controller: controller, window: window, pane: pane, pending: pending, intent: intent, bar: shown))
    }

    /// The reply as the opener's task takes it: the page goes to the daemon's tab in the hand-over, the focus waits for
    /// that tab, and only then the pane shows it. The omnibar has the keyboard at each step and keeps what was typed.
    @Test func theOmnibarKeepsTheKeyboardAndTheTypedTextWhenTheDaemonsTabTakesTheStandInsPage() async throws {
        try await Self.withTypedStandIn { typed in
            let pane = typed.pane, cache = typed.services.cache, store = pane.daemon.store
            let content = try #require(typed.controller.workspaceContent)
            let surface = try await typed.pending.send { surface in
                if let tab = store.tab(surface: surface) { _ = cache.moveBrowser(typed.pending.tab, to: tab) }
            }
            let tab = try #require(store.tab(surface: surface), "setup: the store does not list the daemon's tab")
            try #require(cache.existingBrowser(tab.id) != nil && cache.existingBrowser(typed.pending.tab) == nil,
                         "setup: the stand-in's page did not go to the daemon's tab")
            try #require(pane.currentTabKey == typed.pending.tab, "setup: the pane shows \(pane.currentTabKey ?? "none") already: the step between the hand-over and the show is not there")

            content.expectFocus(on: surface, target: .addressBar, generation: typed.intent)
            #expect(typed.bar.editsAsFirstResponder,
                    "the focus wait for the daemon's tab took the keyboard from the stand-in's omnibar (first responder: \(String(describing: typed.window.firstResponder)))")

            pane.selectWhenReported(surface: surface)
            try await PasswordManagerRouteTests.until({ pane.showSelected(); return pane.currentTabKey == tab.id },
                                                      report: { "the pane never showed the daemon's tab: \(pane.currentTabKey ?? "none")" })
            #expect(typed.bar.editsAsFirstResponder, "the omnibar lost the keyboard when the pane showed the daemon's tab")
            Self.type("jkv", in: typed.window, router: typed.services.keyRouter)
            #expect(typed.bar.displayedText == "qwzjkv", "the omnibar shows \(typed.bar.displayedText), not qwzjkv: the letters typed before the reply did not stay")
        }
    }

    /// What must stay: a tab whose page is gone gives the keyboard up when the focus is applied again. No daemon tab
    /// took this stand-in's page, so nothing of it is the pane's any more.
    @Test func aStandInWhosePageIsGoneStillGivesUpTheKeyboard() async throws {
        try await Self.withTypedStandIn { typed in
            let pane = typed.pane, cache = typed.services.cache
            let removed = cache.browsers.removeValue(forKey: typed.pending.tab) // its own statement: a mutating call cannot sit inside #require
            let entry = try #require(removed, "setup: the stand-in has no page")
            defer { cache.browsers[typed.pending.tab] = entry } // back for the window's teardown, which closes it
            try #require(pane.currentTabKey == typed.pending.tab && pane.currentContent == nil, "setup: the pane still has content for the stand-in")
            try #require(typed.bar.editsAsFirstResponder, "setup: the omnibar lost the keyboard before the focus was applied again")

            typed.controller.focus.send(.contentPresented(pane: pane.paneKey))
            #expect(!typed.bar.editsAsFirstResponder, "the omnibar of a tab whose page is gone kept the keyboard")
        }
    }
}
