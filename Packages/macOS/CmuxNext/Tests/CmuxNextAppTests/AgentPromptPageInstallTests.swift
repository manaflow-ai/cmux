import AppKit
@testable import CmuxNextApp
import Observation
import Testing

/// #74452 GUI proof on cmux-lawrence-2 (2026-12-05): an agent's REPL clicked an `itms-apps:` link in its Chromium tab.
/// The app raised "Open App Store?" on that tab, but the agent's `page.dialog()` stayed null and the prompt stayed on
/// the person's screen (`held_for_agent` false). The provider watches a tab's prompts through
/// `ProviderTabSource.prompts(ofTab:)` inside Observation tracking, and the app's source read the page from the
/// content cache, which is not observable: a Chromium page made after the watch started (CEF makes pages
/// asynchronously; an agent-driven tab is rebuilt) was never seen. The read must hear its own tab's page install.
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

    @Test func aTabsPromptReadHearsItsOwnPageInstall() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let tabs = AppBrowserHostTabs(services: services)
        let cache = services.cache
        let own = invalidations({ _ = tabs.prompts(ofTab: "agent-tab") }, mutate: { cache.pageInstalls.bump(["agent-tab"]) })
        #expect(own == 1, "the agent tab's prompt watch did not hear its page being made")
        let closed = invalidations({ _ = tabs.prompts(ofTab: "agent-tab") },
                                   mutate: { cache.pageInstalls.bump(["agent-tab"], installed: false) })
        #expect(closed == 1, "the agent tab's prompt watch did not hear its page closing (a rebuild)")
        let elsewhere = invalidations({ _ = tabs.prompts(ofTab: "agent-tab") }, mutate: { cache.pageInstalls.bump(["another-tab"]) })
        #expect(elsewhere == 0, "another tab's page install woke this tab's prompt watch")
    }
}
