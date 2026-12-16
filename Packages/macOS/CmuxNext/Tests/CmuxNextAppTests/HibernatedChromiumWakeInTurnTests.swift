import AppKit
@testable import CmuxNextApp
@testable import CmuxNextBrowser
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextRemoteLocalhostService
import CmuxNextTestSupport
import Foundation
import Testing

/// A switch to a hibernated Chromium tab sent its reload's request at 47-50 ms where Chrome's left at 5.5-8
/// (tab-content bench, 2026-12-07): the restore made the page in a task, so main-actor hops and a frame came between
/// the switch and the page's browser. With Chromium running and a store that needs nothing asynchronous, the page is
/// made in the turn that shows the tab. Orderings, not times: no `await` stands between the show and the checks.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct HibernatedChromiumWakeInTurnTests {
    private func asleepChromium(_ rig: HiddenPageHibernationTests.Rig, name: String) async throws -> (key: String, slept: HibernatedBrowserTab) {
        let key = try await rig.hide(rig.page(name, body: "<p>\(name)</p>"))
        try await rig.until("the page hibernated") { rig.isHibernated(key) }
        let cache = rig.services.cache
        let slept = try #require(cache.existingBrowser(key)?.tab as? HibernatedBrowserTab)
        let asleep = HibernatedBrowserTab(id: slept.id, engine: .cef, profile: slept.profileID, state: slept.state,
                                          favicon: nil, restoreState: .chromium("saved"), snapshot: { nil })
        asleep.onWake = slept.onWake
        cache.swapPage(key, with: asleep)
        return (key, asleep)
    }

    @Test func thePageIsMadeInTheTurnThatShowsTheTab() async throws {
        let rig = try HiddenPageHibernationTests.Rig()
        defer { rig.close() }
        let (key, asleep) = try await asleepChromium(rig, name: "in-turn")
        let cache = rig.services.cache
        var made: [BrowserTabConfiguration] = [], later = 0
        cache.chromiumNow.runs = { true }
        cache.chromiumNow.make = { made.append($0); return MockBrowserEngine(kind: .cef).makeMockTab($0) }
        cache.makeCEFTab = { later += 1; return MockBrowserEngine(kind: .cef).makeMockTab($0) }

        cache.present(key, by: rig.pane, presence: .visible)
        // Still the turn that showed the tab.
        #expect(made.count == 1, "the page was not made in the turn that showed the tab")
        let woken = try #require(cache.existingBrowser(key)?.tab)
        #expect(!(woken is HibernatedBrowserTab), "the tab still sleeps when the show's turn ends")
        #expect(made.first?.id == asleep.id && made.first?.initialURL == asleep.state.url)
        #expect(made.first?.restoreState == .chromium("saved"), "the page lost its saved history")
        for _ in 0..<8 { await Task.yield() }
        #expect(later == 0 && made.count == 1, "a second page was made a turn later")
    }

    /// While Chromium still starts no page can be made now: the restore takes its task, as before.
    @Test func whileChromiumStartsThePageIsMadeByTheTask() async throws {
        let rig = try HiddenPageHibernationTests.Rig()
        defer { rig.close() }
        let (key, _) = try await asleepChromium(rig, name: "starting")
        let cache = rig.services.cache
        var later = 0
        cache.chromiumNow.runs = { false }
        cache.chromiumNow.make = { _ in Issue.record("no page is made while Chromium starts"); return nil }
        cache.makeCEFTab = { later += 1; return MockBrowserEngine(kind: .cef).makeMockTab($0) }

        cache.present(key, by: rig.pane, presence: .visible)
        #expect(cache.existingBrowser(key)?.tab is HibernatedBrowserTab, "the tab woke with no page made")
        try await rig.until("the page woke") { later == 1 && !(cache.existingBrowser(key)?.tab is HibernatedBrowserTab) }
    }

    /// What the page's store may take with nothing asynchronous: a tab with no record or a tab of this Mac keeps its
    /// profile's store; a tab bound to a machine waits for the asynchronous route, and its closed history is not claimed.
    @Test func onlyAStoreThatNeedsNothingAsynchronousIsConfiguredNow() throws {
        let name = "cmux-next-wake-now-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let machines = MachineRegistry(local: DaemonService())
        let service = RemoteLocalhostService(machines: machines, environment: [:], defaults: defaults)
        let routing = SignInBrowserRouting(localhost: service, offTheRecord: CEFEngine(layout: nil, stores: .inMemory(), signInCallbacks: CEFSignInCallbacks()).stores.offTheRecord)
        let proxied = ProxiedBrowserTabs()
        let url = try #require(URL(string: "https://example.com/"))
        var restored = 0
        let restoring: (TabModel, BrowserTabConfiguration) -> BrowserTabConfiguration = { _, base in restored += 1; return base }

        let own = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 7), kind: .browser))
        let base = BrowserTabConfiguration(id: BrowserTabID(rawValue: own.id), profile: .default, initialURL: url)
        #expect(routing.configurationNow(for: nil, base: base, routes: true, proxied: proxied, restoring: restoring)?.initialURL == url, "a tab with no record keeps its configuration")
        #expect(routing.configurationNow(for: own, base: base, routes: false, proxied: proxied, restoring: restoring)?.initialURL == url, "a cache nothing routes keeps its configuration")
        #expect(restored == 0)
        let now = try #require(routing.configurationNow(for: own, base: base, routes: true, proxied: proxied, restoring: restoring), "a tab of this Mac needs nothing asynchronous")
        #expect(now.initialURL == url && now.machineStore == nil && restored == 1)

        let bound = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 8), kind: .browser))
        let page = NSObject()
        service.expectPage(page, machine: "vm-1")
        service.adoptPage(page, key: bound.id)
        #expect(routing.configurationNow(for: bound, base: base, routes: true, proxied: proxied, restoring: restoring) == nil, "a machine's tab took this Mac's store without its route")
        #expect(restored == 1, "a tab left to the asynchronous route had its closed history claimed")
    }
}
