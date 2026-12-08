import AppKit
@testable import CmuxNextApp
@testable import CmuxNextBrowser
@testable import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextPopups
import Observation
import Testing

/// #74452 GUI proof on cmux-lawrence-2 (2026-12-05): an agent's REPL clicked an `itms-apps:` link in its Chromium tab.
/// The app raised "Open App Store?" on that tab, but the agent's `page.dialog()` stayed null and the prompt stayed on
/// the person's screen (`held_for_agent` false). The provider watches a tab's prompts through
/// `ProviderTabSource.prompts(ofTab:)` inside Observation tracking, and the app's source read the page from the
/// content cache, which is not observable: a Chromium page made after the watch started (CEF makes pages
/// asynchronously; an agent-driven tab is rebuilt) was never seen. The read must hear its own tab's page come and go.
@MainActor @Suite(.serialized) struct AgentPromptPageInstallTests {
    private nonisolated final class Counter: @unchecked Sendable {
        var value = 0
    }

    private func invalidations(_ read: () -> Void, mutate: () -> Void) -> Int {
        let counter = Counter()
        withObservationTracking(read) { counter.value += 1 }
        mutate()
        return counter.value
    }

    private func slotCount(of counter: PageInstallCounter) -> Int {
        guard let generations = Mirror(reflecting: counter).children.first(where: { $0.label == "generations" })?.value
                as? ObservedMap<String, UInt64> else { return -1 }
        guard let slots = Mirror(reflecting: generations).children.first(where: { $0.label == "slots" })?.value else { return -1 }
        return Mirror(reflecting: slots).children.count
    }

    private static func tree(_ surfaces: [SurfaceID]) -> DaemonTree {
        let paneID = PaneID(rawValue: 9)
        let pane = PaneSnapshot(id: paneID, tabs: surfaces.map {
            TabSnapshot(surface: $0, kind: .browser, url: "http://127.0.0.1/", browserRenderer: "frontend", browserEngine: "cef")
        })
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 9), layout: .leaf(paneID), panes: [pane])
        let workspace = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 9), key: WorkspaceKey(rawValue: "agent-prompts"),
                                          name: "agent prompts", screens: [screen])
        return DaemonTree(registryID: "agent-prompts", workspaces: [workspace])
    }

    /// The agent's tab has no page when the watch starts; the page comes, then asks to open another app: the watch
    /// hears both, and the prompt it reads is the page's.
    @Test func aPageMadeAfterTheWatchStartedReachesTheWatch() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let cache = services.cache
        services.daemon.store.apply(snapshot: Self.tree([SurfaceID(rawValue: 91), SurfaceID(rawValue: 92)]))
        let agentTab = try #require(services.daemon.store.tab(surface: SurfaceID(rawValue: 91))).id
        let otherTab = try #require(services.daemon.store.tab(surface: SurfaceID(rawValue: 92))).id
        let tabs = AppBrowserHostTabs(services: services)
        #expect(tabs.prompts(ofTab: agentTab).page.isEmpty)

        let page = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration())
        let made = invalidations({ _ = tabs.prompts(ofTab: agentTab) }, mutate: { cache.browsers[agentTab] = BrowserEntry(tab: page) })
        #expect(made == 1, "the agent tab's prompt watch did not hear its page being made")
        defer { cache.browsers[agentTab] = nil }

        let asked = invalidations({ _ = tabs.prompts(ofTab: agentTab) }, mutate: {
            page.enqueuePrompt(.openExternalApp(app: "App Store", scheme: "itms-apps"), origin: "http://127.0.0.1") { _ in }
        })
        #expect(asked == 1, "the agent tab's prompt watch did not hear the page's prompt")
        #expect(tabs.prompts(ofTab: agentTab).page.map(\.origin) == ["http://127.0.0.1"])

        let elsewhere = invalidations({ _ = tabs.prompts(ofTab: agentTab) }, mutate: {
            cache.browsers[otherTab] = BrowserEntry(tab: MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration()))
        })
        #expect(elsewhere == 0, "another tab's page install woke this tab's prompt watch")
        cache.browsers[otherTab] = nil
    }

    /// The page goes (a rebuild, or the tab's release forgets its counter slot): the watch hears it. A closed tab's
    /// read leaves no counter slot behind.
    @Test func aPageThatGoesReachesTheWatchAndAClosedTabLeavesNoSlot() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let cache = services.cache
        services.daemon.store.apply(snapshot: Self.tree([SurfaceID(rawValue: 93)]))
        let agentTab = try #require(services.daemon.store.tab(surface: SurfaceID(rawValue: 93))).id
        let tabs = AppBrowserHostTabs(services: services)
        cache.browsers[agentTab] = BrowserEntry(tab: MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration()))

        let rebuilt = invalidations({ _ = tabs.prompts(ofTab: agentTab) }, mutate: { cache.browsers[agentTab] = nil })
        #expect(rebuilt == 1, "the agent tab's prompt watch did not hear its page going (a rebuild)")
        let released = invalidations({ _ = tabs.prompts(ofTab: agentTab) }, mutate: { cache.pageInstalls.forget(agentTab) })
        #expect(released == 1, "the agent tab's prompt watch did not hear its release")

        let slots = slotCount(of: cache.pageInstalls)
        services.daemon.store.apply(snapshot: Self.tree([SurfaceID(rawValue: 94)]))
        _ = tabs.prompts(ofTab: agentTab)
        #expect(slotCount(of: cache.pageInstalls) == slots, "a closed tab's prompt read left a page-install slot behind")
    }

    /// A sign-in popup window the agent's tab opened asks something: a popup is no tab, so the opener's watch must
    /// hear the popup open and read its prompts as the popup's (#74452: they stayed on the person's screen).
    @Test func aPopupWindowsPromptReachesItsOpenersWatch() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.popups.ordersWindowsIn = false
        services.daemon.store.apply(snapshot: Self.tree([SurfaceID(rawValue: 95)]))
        let agentTab = try #require(services.daemon.store.tab(surface: SurfaceID(rawValue: 95))).id
        let tabs = AppBrowserHostTabs(services: services)
        let opener = NSWindow(contentRect: CGRect(x: 200, y: 100, width: 900, height: 700), styleMask: [.titled],
                              backing: .buffered, defer: false)
        opener.isReleasedWhenClosed = false
        defer {
            services.popups.closeAll()
            opener.close()
        }
        let popup = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://accounts.example.com/signin")))
        let opened = invalidations({ _ = tabs.prompts(ofTab: agentTab) }, mutate: {
            services.popups.open(popup, request: BrowserPopupRequest(size: CGSize(width: 480, height: 360)), from: opener, openerKey: agentTab)
        })
        #expect(opened == 1, "the agent tab's prompt watch did not hear its popup window open")
        let asked = invalidations({ _ = tabs.prompts(ofTab: agentTab) }, mutate: {
            popup.enqueuePrompt(.alert(message: "Signed in"), origin: "https://accounts.example.com") { _ in }
        })
        #expect(asked == 1, "the agent tab's prompt watch did not hear its popup's prompt")
        #expect(tabs.prompts(ofTab: agentTab).popups.map(\.origin) == ["https://accounts.example.com"])
        #expect(tabs.prompts(ofTab: agentTab).page.isEmpty, "a popup's prompt was read as the tab's own")
    }

    /// An extension's own window (a password manager's popout) names the tab as its opener, but the extension made
    /// it, not the agent's page: its prompts stay the person's (#74452 review).
    @Test func anExtensionWindowsPromptStaysThePersons() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.popups.ordersWindowsIn = false
        services.daemon.store.apply(snapshot: Self.tree([SurfaceID(rawValue: 96)]))
        let agentTab = try #require(services.daemon.store.tab(surface: SurfaceID(rawValue: 96))).id
        let tabs = AppBrowserHostTabs(services: services)
        let opener = NSWindow(contentRect: CGRect(x: 200, y: 100, width: 900, height: 700), styleMask: [.titled],
                              backing: .buffered, defer: false)
        opener.isReleasedWhenClosed = false
        defer {
            services.popups.closeAll()
            opener.close()
        }
        let popout = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "chrome-extension://vault/popout.html")))
        popout.isExtensionWindow = true
        services.popups.open(popout, request: BrowserPopupRequest(size: CGSize(width: 400, height: 600)), from: opener, openerKey: agentTab)
        popout.enqueuePrompt(.textInput(message: "Master password", defaultText: nil), origin: "chrome-extension://vault") { _ in }
        #expect(tabs.prompts(ofTab: agentTab).popups.isEmpty, "an extension window's prompt went to the agent that drives the tab")
    }
}
