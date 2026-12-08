import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// A press on a page's own toolbar (Downloads, More, profile, media) names its tab, and the action
/// acts on that page, whatever pane has focus (Lawrence 2026-10-18 on the Home workspace's browser
/// tab: "if you click on anything I see no browser tab is focused"). Before 28fcf001fa6 the target
/// resolved through the focused pane's selected content, so a press on a page that was not that
/// content (another workspace's dock had focus, a pane shown in two windows, an adopted Web Store
/// tab) refused with "No browser tab is focused."
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserToolbarPressTargetTests {
    /// AppServices reads `NSApp` (an implicitly unwrapped Optional) from its observers and services;
    /// a suite run in its own process has no shared application until something makes it.
    init() { _ = NSApplication.shared }

    private func onScreen(_ key: String, in services: AppServices) -> (BrowserEntry, NSWindow) {
        let entry = services.cache.browser(for: key, url: URL(string: "https://example.com/\(key)"))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let chrome = BrowserPaneChrome().bind(entry.tab, state: entry.state)
        chrome.frame = window.contentLayoutRect
        window.contentView = chrome
        return (entry, window)
    }

    @Test func aPressNamingAnOnScreenTabActsOnThatPageWithNoFocusedPane() throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let context = AppActionContext(services: services)
        let (entry, window) = onScreen("toolbar-press-a", in: services)
        defer { window.close(); services.cache.release("toolbar-press-a") }
        #expect(services.windows.active?.focusedPane == nil, "no workspace pane has focus")
        let target = ActionTargetRef(kind: .tab, id: "toolbar-press-a")
        let page = try context.page(ActionInvocation(target: target))
        #expect(page === entry)
    }

    @Test func moreMenuDeveloperToolsUsesItsTabWithoutAFocusedWebView() throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let context = AppActionContext(services: services)
        let registry = services.registry
        let tabKey = "toolbar-press-devtools"
        let (entry, window) = onScreen(tabKey, in: services)
        defer { window.close(); services.cache.release(tabKey) }
        BrowserHandlers.bind(into: registry, context: context)

        let id: ActionID = "toggleBrowserDeveloperTools"
        let target = ActionTargetRef(kind: .tab, id: tabKey)
        let invocation = ActionInvocation(target: target)
        let menu = registry.makeBrowserMoreMenu(tabKey: tabKey, buttons: [], chromium: false, zoomRow: { _ in nil })
        menu.update()
        let item = try #require(menu.items.first { ActionRegistry.menuRun(of: $0)?.id == id })

        #expect(DevToolsHandlers.noTargetReason(context) != nil)
        #expect(ActionRegistry.menuRun(of: item)?.target == target)
        #expect(item.isEnabled)
        guard case .browser(let tab) = try DevToolsHandlers.target(invocation, context) else {
            Issue.record("Developer Tools should resolve the menu's browser tab")
            return
        }
        #expect(tab === entry.tab)
        #expect(!ActionTargetReasons.canPerform(id, invocation: ActionInvocation(), in: registry))
        #expect(!RegistryKeyBindings(registry).canPerform(id, in: registry.context))
        #expect(registry.action(for: id)?.paletteUnavailableReason?() == WebDevToolsLimit.noWebView.message)
    }

    @Test func eachTabsPressActsOnItsOwnPage() throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let context = AppActionContext(services: services)
        let (first, firstWindow) = onScreen("toolbar-press-b", in: services)
        let (second, secondWindow) = onScreen("toolbar-press-c", in: services)
        defer {
            firstWindow.close(); secondWindow.close()
            services.cache.release("toolbar-press-b"); services.cache.release("toolbar-press-c")
        }
        #expect(try context.page(ActionInvocation(target: ActionTargetRef(kind: .tab, id: "toolbar-press-b"))) === first)
        #expect(try context.page(ActionInvocation(target: ActionTargetRef(kind: .tab, id: "toolbar-press-c"))) === second)
    }

    /// One chrome per pane (#32909 step B): a tab the pane does not show now is still in the window (its page parked,
    /// hidden, in the pane's chrome, as a tab's whole chrome was before). An action naming it acts on that tab, never
    /// on the tab the pane shows instead, and never refuses it for want of a focused pane.
    @Test func anActionNamingAHiddenTabOfASharedChromeActsOnThatTab() throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let context = AppActionContext(services: services)
        let (shown, window) = onScreen("toolbar-press-e", in: services)
        let hidden = services.cache.browser(for: "toolbar-press-f", url: URL(string: "https://example.com/f"))
        defer { window.close(); services.cache.release("toolbar-press-e"); services.cache.release("toolbar-press-f") }
        let chrome = try #require(shown.chrome)
        chrome.bind(hidden.tab, state: hidden.state)
        chrome.bind(shown.tab, state: shown.state)
        #expect(hidden.chrome == nil && hidden.tab.contentView.window === window, "the hidden tab's page is parked in the window")
        #expect(try context.page(ActionInvocation(target: ActionTargetRef(kind: .tab, id: "toolbar-press-f"))) === hidden)
    }

    @Test func aTabNotOnScreenStillNeedsAFocusedBrowserPane() {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let context = AppActionContext(services: services)
        _ = services.cache.browser(for: "toolbar-press-d", url: URL(string: "https://example.com/d"))
        defer { services.cache.release("toolbar-press-d") }
        #expect(throws: (any Error).self) {
            try context.page(ActionInvocation(target: ActionTargetRef(kind: .tab, id: "toolbar-press-d")))
        }
    }
}
