import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

extension CEFSparePageSuites {
    /// Regressions where a CEF tab (especially an agent-opened one) could stay stuck loading forever until the
    /// user pasted its URL into a brand-new browser tab.
    @MainActor @Suite struct CEFStuckBrowserLoadRecoveryTests {
        typealias Rig = CEFSparePageTests

        /// When the last live browser leaves a pane host while an uncreated tab remains in `host.tabs`, the host
        /// no longer has a live window; presenting that tab must create a fresh Chromium window instead of
        /// dropping creation on a missing anchor.
        @Test func uncreatedTabInHostWhoseLiveTabClosedCreatesFreshWindow() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }

            let pane = BrowserPaneID(rawValue: UUID().uuidString)
            let host = runtime.host(for: CEFPaneKey(pane: pane, profile: .default))
            host.endOfTurn = { $0() }

            let liveTab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            host.add(liveTab)
            host.present(liveTab, in: NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)))
            host.createDeferred()
            let firstRequest = try #require(runtime.pendingWindows.first { $0.value === host }?.key)
            SpareSpy.windows[7] = 1
            runtime.handle(.afterCreated(browser: 7, request: firstRequest, window: 1))
            #expect(host.isLive)

            // A second tab joins the host before its browser exists (e.g. background agent tab).
            let waitingTab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            waitingTab.load(Rig.address)
            host.add(waitingTab)

            // The live tab closes while `waitingTab` is still in `host.tabs`.
            liveTab.browserDidClose()
            #expect(!host.isLive, "host must not stay .live with no live browser left")

            SpareSpy.clearRecords()
            host.present(waitingTab, in: NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)))
            host.createDeferred()

            #expect(SpareSpy.createWindowCalls == 1, "showing the remaining tab creates a fresh Chromium window")
            #expect(SpareSpy.createdURLs == [Rig.address.absoluteString])
            let secondRequest = try #require(runtime.pendingWindows.first { $0.value === host }?.key)
            SpareSpy.windows[8] = 2
            runtime.handle(.afterCreated(browser: 8, request: secondRequest, window: 2))
            #expect(waitingTab.browserID == 8)
        }

        /// Belt-and-suspenders: even if `host.window` is `.live` with no live anchor browser when `ensureCreated`
        /// runs, `addToWindow` falls through to creating a new window instead of returning `false` and abandoning
        /// the tab.
        @Test func staleLiveWindowWithNoAnchorFallsThroughToWindowCreation() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }

            let pane = BrowserPaneID(rawValue: UUID().uuidString)
            let host = runtime.host(for: CEFPaneKey(pane: pane, profile: .default))
            host.endOfTurn = { $0() }
            host.window = .live(window: 99)

            let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            tab.load(Rig.address)
            host.add(tab)

            host.present(tab, in: NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)))
            host.createDeferred()

            #expect(SpareSpy.createWindowCalls == 1, "stale .live host with no anchor must create a new window")
            #expect(SpareSpy.createdURLs == [Rig.address.absoluteString])
            let request = try #require(runtime.pendingWindows.first { $0.value === host }?.key)
            SpareSpy.windows[9] = 3
            runtime.handle(.afterCreated(browser: 9, request: request, window: 3))
            #expect(tab.browserID == 9)
        }

        /// If a visible tab has no browser and is not queued for creation (for instance after a failed creation),
        /// calling `reload()` or `load(_:)` must trigger browser creation so the user does not have to open a
        /// new tab to load the URL.
        @Test func reloadOnVisibleUncreatedTabStartsBrowserCreation() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }

            let pane = BrowserPaneID(rawValue: UUID().uuidString)
            let host = runtime.host(for: CEFPaneKey(pane: pane, profile: .default))
            host.endOfTurn = { $0() }

            let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            tab.load(Rig.address)
            host.add(tab)
            host.present(tab, in: NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)))
            host.createDeferred()
            // Simulate the initial creation failing so `browserID == nil` and `deferredCreations` is empty.
            tab.creationFailed()
            host.window = .none
            runtime.pendingWindows.removeAll()
            SpareSpy.clearRecords()

            tab.reload()

            #expect(SpareSpy.createWindowCalls == 1, "Reload on a visible tab with no browser must start creation")
            #expect(SpareSpy.createdURLs == [Rig.address.absoluteString])
            let request = try #require(runtime.pendingWindows.first { $0.value === host }?.key)
            SpareSpy.windows[10] = 4
            runtime.handle(.afterCreated(browser: 10, request: request, window: 4))
            #expect(tab.browserID == 10)
        }

        /// An agent-driven tab adopting a frozen placeholder must not call `loadURL` inside `attach` while the
        /// placeholder is still frozen; its URL must load after `thaw()` completes.
        @Test func agentDrivenTabAdoptingFrozenPlaceholderLoadsAfterThaw() async throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }

            let profile = BrowserProfileID(rawValue: UUID())
            runtime.usePageSpareWindow(profile: profile)
            let pages = try #require(runtime.pageSpareWindow)
            defer { pages.drop(runtime: runtime) }
            // The adopted page's commit check never fires into a later test's records.
            defer { CEFSparePageSuites.CEFPageSpareWindowTests.closeBrowsers(runtime) }

            #expect(pages.prepare(runtime: runtime))
            let spare = try #require(pages.host)
            let request = try #require(runtime.pendingWindows.first { $0.value === spare }?.key)
            SpareSpy.windows[101] = 51
            runtime.handle(.afterCreated(browser: 101, request: request, window: 51))
            #expect(spare.isLive && spare.adoptablePlaceholder)
            SpareSpy.clearRecords()

            let host = runtime.host(for: CEFPaneKey(pane: BrowserPaneID(rawValue: "cmux-page-" + UUID().uuidString),
                                                    profile: profile, offTheRecord: true))
            #expect(host === spare)
            host.endOfTurn = { $0() }

            let tab = CEFTab(id: .random(), profile: profile, host: host, runtime: runtime)
            tab.markAgentDriven()
            tab.load(Rig.address)
            host.add(tab)
            tab.agentRelay.createBrowser()

            #expect(tab.browserID == 101, "agent-driven tab adopted the placeholder browser")
            #expect(SpareSpy.loads.isEmpty, "must not load URL before the frozen placeholder thaws")

            for _ in 0..<20 { await Task.yield() }
            #expect(SpareSpy.loads.isEmpty, "no load before Chromium answered the thaw")
            // Chromium answers the thaw, as in the other spare-page tests: SpareSpy answers no DevTools call itself,
            // so without this the load waited for the DevTools timeout (5 s), past the test's end.
            await CEFSparePageSuites.CEFPageSpareWindowTests.thawAnswers(runtime, 101)

            let thawIndex = try #require(SpareSpy.log.firstIndex(of: "thaw 101 devtools"))
            let loadIndex = try #require(SpareSpy.log.firstIndex(of: "load 101"))
            #expect(thawIndex < loadIndex, "URL must load after DevTools thaw completes")
            #expect(SpareSpy.loads.map(\.url) == [Rig.address.absoluteString])
        }
    }
}
