import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

extension CEFSparePageSuites {
    /// The cmux pages' spare window (`CEFRuntime.pageSpareWindow`): each cmux page after the first joins a
    /// Chromium window made at an idle moment, so no page after the first calls `create_window` on its own
    /// open (relaunch to chat, item 6b: 80-160 ms per page from `create_window` to `first_window`). The
    /// stand-in shim and helpers are `CEFSparePageTests`' (`CEFSparePageFixture.swift`).
    @MainActor @Suite struct CEFPageSpareWindowTests {
        typealias Rig = CEFSparePageTests
        typealias Count = CEFSparePageTests.Count

        /// A page's pane key, as the App's page host makes it: its own pane, the pages' off-the-record profile.
        static func pageKey(_ profile: BrowserProfileID) -> CEFPaneKey {
            CEFPaneKey(pane: BrowserPaneID(rawValue: "cmux-page-" + UUID().uuidString), profile: profile, offTheRecord: true)
        }

        /// Chromium made the window `host` asked for: OnAfterCreated for `browser` in `window`.
        static func windowArrives(_ runtime: CEFRuntime, _ host: CEFPaneHost, browser: Int32, window: Int32) throws {
            let request = try #require(runtime.pendingWindows.first { $0.value === host }?.key)
            SpareSpy.windows[browser] = window
            runtime.handle(.afterCreated(browser: browser, request: request, window: window))
            #expect(host.isLive)
        }

        /// Opens a page the way the App's page host does (`makeTab`, then `createBrowser` before it shows).
        static func openPage(_ runtime: CEFRuntime, _ profile: BrowserProfileID) -> (CEFPaneHost, CEFTab) {
            let host = runtime.host(for: pageKey(profile))
            host.endOfTurn = { $0() }
            let tab = CEFTab(id: .random(), profile: profile, host: host, runtime: runtime)
            host.add(tab)
            tab.agentRelay.createBrowser()
            return (host, tab)
        }

        /// The first page builds its window; every later page takes the spare window made at the idle moment
        /// before it: across N pages the open itself never calls `create_window` again, nor `tab_add`
        /// (cmuxterm-hq#27488: it held main 2.0-4.6 s in Chromium's new-browser setup): each page takes the
        /// spare's placeholder browser, made with no URL, thaws it and loads its own address there.
        @Test func pagesAfterTheFirstJoinTheSpareWindowAndCreateNoWindow() async throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let profile = BrowserProfileID(rawValue: UUID())
            runtime.usePageSpareWindow(profile: profile)
            let pages = try #require(runtime.pageSpareWindow)
            defer { pages.drop(runtime: runtime) }
            defer { Self.closeBrowsers(runtime) }
            let needed = Count()
            runtime.spareWindow.onNeeded = { needed.value += 1 }

            let (first, firstTab) = Self.openPage(runtime, profile)
            #expect(SpareSpy.createWindowCalls == 1, "the first page builds its own window")
            try Self.windowArrives(runtime, first, browser: 100, window: 50)
            #expect(firstTab.browserID == 100)
            #expect(needed.value >= 1, "the first page's window asks for the pages' spare")

            var openCreates: [Int] = []
            for index in 1...4 {
                needed.value = 0
                SpareSpy.createdURLs = []
                #expect(pages.prepare(runtime: runtime), "the idle moment makes the pages' spare window")
                let spare = try #require(pages.host)
                #expect(SpareSpy.createdURLs == [""], "its placeholder has no URL, so no history entry")
                #expect(spare.key.offTheRecord && spare.key.profile == profile, "of the pages' store")
                let placeholder = Int32(100 + index)
                try Self.windowArrives(runtime, spare, browser: placeholder, window: Int32(50 + index))
                #expect(needed.value >= 1, "its window coming up asks for the next idle moment")
                SpareSpy.clearRecords()

                let (host, tab) = Self.openPage(runtime, profile)
                openCreates.append(SpareSpy.createWindowCalls)
                #expect(host === spare, "page \(index + 1) takes the spare window")
                #expect(pages.host == nil, "which is no spare any more")
                #expect(SpareSpy.added.isEmpty, "no tab_add: no new browser on the open")
                #expect(tab.browserID == placeholder, "the page takes the placeholder's browser")
                #expect(runtime.tabsByBrowser[placeholder] === tab)
                #expect(host.placeholder == nil && !host.adoptablePlaceholder)
                let thaw = SpareSpy.log.firstIndex(of: "thaw \(placeholder) devtools")
                #expect(thaw != nil, "the frozen placeholder thaws")
                if let load = SpareSpy.log.firstIndex(of: "load \(placeholder)") { #expect(thaw.map { $0 < load } == true) }
                #expect(SpareSpy.loads.allSatisfy { $0.browser == placeholder }, "its address loads in that browser")
                for _ in 0..<20 { await Task.yield() }
                #expect(!SpareSpy.closed.contains(placeholder), "the page's browser stays open")
                #expect(host.tabs.map(\.id) == [tab.id], "the window holds the page alone")
            }
            #expect(openCreates == [0, 0, 0, 0], "no page after the first calls create_window on its open")
        }

        /// The security split: the pages' spare window is of the pages' store only. A web tab of the
        /// default profile, an incognito window's profile, or a remote machine's store never takes it,
        /// and a page never takes the web tabs' spare.
        @Test func thePagesSpareIsNeverAWebTabsAndTheWebSpareNeverAPages() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let profile = BrowserProfileID(rawValue: UUID())
            runtime.usePageSpareWindow(profile: profile)
            let pages = try #require(runtime.pageSpareWindow)
            defer { pages.drop(runtime: runtime) }
            defer { Self.closeBrowsers(runtime) }

            #expect(pages.prepare(runtime: runtime))
            let pageSpare = try #require(pages.host)
            try Self.windowArrives(runtime, pageSpare, browser: 101, window: 51)
            #expect(pageSpare.isSpare)

            let web = runtime.host(for: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default))
            #expect(web !== pageSpare, "a web tab builds its own window")
            let incognito = runtime.host(for: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString),
                                                         profile: BrowserProfileID(rawValue: UUID()), offTheRecord: true))
            #expect(incognito !== pageSpare, "an incognito window's profile does not take it")
            var remote = Self.pageKey(profile)
            remote.machineKey = "remote"
            #expect(runtime.host(for: remote) !== pageSpare, "nor a remote machine's store")
            #expect(pages.host === pageSpare, "still the pages' spare")

            #expect(runtime.spareWindow.prepare(runtime: runtime), "the web tabs' spare")
            let webSpare = try #require(runtime.spareWindow.host)
            try Self.windowArrives(runtime, webSpare, browser: 102, window: 52)
            let (pageHost, _) = Self.openPage(runtime, profile)
            #expect(pageHost === pageSpare, "a page takes the pages' spare")
            #expect(runtime.spareWindow.host === webSpare, "never the web tabs' one")
            #expect(SpareSpy.added.isEmpty, "the page takes the pages' placeholder browser")
            #expect(pageHost.tabs.first?.browserID == 101)
        }

        /// A second New Tab in one pane, as Command-T makes it: the first page builds its window, the second
        /// takes the pages' spare and its frozen placeholder browser (`adoptPlaceholder`). Its id is `placeholder`.
        static func secondNewTab(_ runtime: CEFRuntime, _ pages: CEFSpareWindow, _ profile: BrowserProfileID,
                                 placeholder: Int32, commitBudget: Duration? = nil) throws -> CEFTab {
            let (first, _) = openPage(runtime, profile)
            try windowArrives(runtime, first, browser: placeholder - 1, window: 50)
            #expect(pages.prepare(runtime: runtime))
            let spare = try #require(pages.host)
            try windowArrives(runtime, spare, browser: placeholder, window: 51)
            if let commitBudget { spare.adoptedCommitBudget = commitBudget }
            SpareSpy.clearRecords()
            let (host, tab) = openPage(runtime, profile)
            try #require(host === spare && tab.browserID == placeholder, "SETUP: the page took the placeholder")
            return tab
        }

        /// Chromium answers the last thaw (`Page.setWebLifecycleState` active) sent to `browser`.
        static func thawAnswers(_ runtime: CEFRuntime, _ browser: Int32) async {
            let thaw = SpareSpy.devToolsSent.last {
                $0.browser == browser && $0.method == "Page.setWebLifecycleState" && $0.params.contains("active")
            }
            #expect(thaw != nil, "SETUP: a thaw was sent to \(browser)")
            if let thaw { runtime.handle(.devToolsResult(browser: browser, messageID: thaw.message, success: true, json: "{}")) }
            for _ in 0..<50 { await Task.yield() }
        }

        /// Ends the test's browsers (its runtime outlives it): an adopted page's thaw wait ends now, never as a
        /// late load in a later test's records.
        static func closeBrowsers(_ runtime: CEFRuntime) {
            for browser in Array(runtime.tabsByBrowser.keys) { runtime.handle(.beforeClose(browser: browser)) }
        }

        /// CMUX-1004 (Lawrence: "new tab page itself won't load??"): the second New Tab in a pane takes the spare's
        /// placeholder, frozen through DevTools since it existed. Its address loads only after Chromium answered the
        /// thaw: a load sent in the same turn reached the still-frozen page and the New Tab page stayed blank.
        @Test func anAdoptedNewTabLoadsOnlyAfterTheThawLands() async throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let profile = BrowserProfileID(rawValue: UUID())
            runtime.usePageSpareWindow(profile: profile)
            let pages = try #require(runtime.pageSpareWindow)
            defer { pages.drop(runtime: runtime) }
            defer { Self.closeBrowsers(runtime) }
            let tab = try Self.secondNewTab(runtime, pages, profile, placeholder: 101)

            #expect(SpareSpy.log.contains("thaw 101 devtools"), "the frozen placeholder is thawed")
            #expect(SpareSpy.activated.contains(101), "and made Chromium's active tab")
            for _ in 0..<50 { await Task.yield() }
            #expect(SpareSpy.loads.isEmpty, "no load before Chromium answered the thaw")

            await Self.thawAnswers(runtime, 101)
            #expect(SpareSpy.loads.map(\.browser) == [101], "the address loads once, after the thaw's answer")
            #expect(SpareSpy.loads.first?.url == BrowserNewTabPage.blankURL)
            let thaw = try #require(SpareSpy.log.firstIndex(of: "thaw 101 devtools"))
            let load = try #require(SpareSpy.log.firstIndex(of: "load 101"))
            #expect(thaw < load)
            #expect(tab.browserID == 101)
        }

        /// The 1.5 s safety net (`adoptedCommitBudget`) can never load a page twice: a page that committed is
        /// left alone, one that never committed loads once more and only once, and a load the user started before
        /// the thaw's answer is never replaced by the New Tab address.
        @Test func theAdoptedNewTabsSafetyNetNeverLoadsTwice() async throws {
            let budget = Duration.milliseconds(30)
            func settle() async throws {
                try await Task.sleep(for: .milliseconds(200))
                for _ in 0..<50 { await Task.yield() }
            }
            let profile = BrowserProfileID(rawValue: UUID())

            do { // committed: no second load
                let (runtime, root) = try Rig.runtime()
                defer { Rig.tearDown(runtime, root) }
                runtime.usePageSpareWindow(profile: profile)
                let pages = try #require(runtime.pageSpareWindow)
                defer { pages.drop(runtime: runtime) }
                defer { Self.closeBrowsers(runtime) }
                _ = try Self.secondNewTab(runtime, pages, profile, placeholder: 101, commitBudget: budget)
                await Self.thawAnswers(runtime, 101)
                runtime.handle(.loadStart(browser: 101, url: BrowserNewTabPage.blankURL, fromPost: false))
                try await settle()
                #expect(SpareSpy.loads.count == 1, "a page that committed never loads again")
            }
            SpareSpy.reset()
            do { // never committed: exactly one more load, thawed first
                let (runtime, root) = try Rig.runtime()
                defer { Rig.tearDown(runtime, root) }
                runtime.usePageSpareWindow(profile: profile)
                let pages = try #require(runtime.pageSpareWindow)
                defer { pages.drop(runtime: runtime) }
                defer { Self.closeBrowsers(runtime) }
                _ = try Self.secondNewTab(runtime, pages, profile, placeholder: 101, commitBudget: budget)
                await Self.thawAnswers(runtime, 101)
                try await settle()
                try await settle()
                #expect(SpareSpy.loads.count == 2, "one more load when the first never committed, never more")
                #expect(SpareSpy.log.filter { $0 == "thaw 101 devtools" }.count == 2, "thawed again before it")
                #expect(SpareSpy.log.last == "load 101")
            }
            SpareSpy.reset()
            do { // the user navigated before the thaw's answer: their page is never replaced
                let (runtime, root) = try Rig.runtime()
                defer { Rig.tearDown(runtime, root) }
                runtime.usePageSpareWindow(profile: profile)
                let pages = try #require(runtime.pageSpareWindow)
                defer { pages.drop(runtime: runtime) }
                defer { Self.closeBrowsers(runtime) }
                let tab = try Self.secondNewTab(runtime, pages, profile, placeholder: 101, commitBudget: budget)
                let other = try #require(URL(string: "https://example.com/typed"))
                tab.load(other)
                await Self.thawAnswers(runtime, 101)
                try await settle()
                #expect(SpareSpy.loads.map(\.url) == [other.absoluteString], "only the user's own load")
            }
            SpareSpy.reset()
            do { // the browser closed before the thaw's answer: nothing loads into it, then or later
                let (runtime, root) = try Rig.runtime()
                defer { Rig.tearDown(runtime, root) }
                runtime.usePageSpareWindow(profile: profile)
                let pages = try #require(runtime.pageSpareWindow)
                defer { pages.drop(runtime: runtime) }
                defer { Self.closeBrowsers(runtime) }
                _ = try Self.secondNewTab(runtime, pages, profile, placeholder: 101, commitBudget: budget)
                runtime.handle(.beforeClose(browser: 101))
                for _ in 0..<50 { await Task.yield() }
                try await settle()
                #expect(SpareSpy.loads.isEmpty, "a closed page loads nothing: \(SpareSpy.log)")
            }
        }

        /// A page whose open ended before it joined (it closed): the window is the pages' spare again,
        /// for the next page, as the web tabs' spare is given back (`giveBack`).
        @Test func aPageClosedBeforeItJoinedGivesTheSpareBack() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let profile = BrowserProfileID(rawValue: UUID())
            runtime.usePageSpareWindow(profile: profile)
            let pages = try #require(runtime.pageSpareWindow)
            defer { pages.drop(runtime: runtime) }
            defer { Self.closeBrowsers(runtime) }
            #expect(pages.prepare(runtime: runtime))
            let spare = try #require(pages.host)

            let host = runtime.host(for: Self.pageKey(profile))
            #expect(host === spare)
            let gone = CEFTab(id: .random(), profile: profile, host: host, runtime: runtime)
            host.add(gone)
            gone.close()
            #expect(pages.host === spare, "the pages' spare again")
            #expect(runtime.host(for: Self.pageKey(profile)) === spare, "and the next page takes it")
        }

        /// Regression for #77277: every cmux chat page after the first adopts the prewarmed spare window's
        /// placeholder browser, which already enabled `tab_set_transparent_background(1)`. Adopting it as a
        /// see-through page must carry over `seeThroughSent` and never call `browser_set_background_color` on it
        /// (which overwrote Chromium's transparent canvas with an opaque dark-gray fill).
        @Test func anAdoptedSeeThroughPageNeverOverwritesThePlaceholdersTransparentCanvas() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let profile = BrowserProfileID(rawValue: UUID())
            runtime.usePageSpareWindow(profile: profile)
            let pages = try #require(runtime.pageSpareWindow)
            defer { pages.drop(runtime: runtime) }
            defer { Self.closeBrowsers(runtime) }

            let (first, _) = Self.openPage(runtime, profile)
            try Self.windowArrives(runtime, first, browser: 100, window: 50)
            #expect(pages.prepare(runtime: runtime))
            let spare = try #require(pages.host)
            try Self.windowArrives(runtime, spare, browser: 101, window: 51)
            #expect(spare.placeholder?.seeThroughSent == true, "the placeholder browser is already see-through")
            #expect(SpareSpy.transparent.contains { $0.browser == 101 && $0.on == 1 })
            #expect(SpareSpy.backgrounds.filter { $0.browser == 101 }.isEmpty)
            SpareSpy.clearRecords()

            // Mirror ChromiumPageHost.makePage: configure the cmux chat tab before creating/adopting its browser.
            let host = runtime.host(for: Self.pageKey(profile))
            host.endOfTurn = { $0() }
            let tab = CEFTab(id: .random(), profile: profile, host: host, runtime: runtime)
            tab.pageThemeSurface = .internalPage
            tab.pageSeeThrough = true
            host.add(tab)
            tab.agentRelay.createBrowser()

            #expect(host === spare, "the chat page took the spare window")
            #expect(tab.browserID == 101, "and adopted the placeholder browser")
            #expect(tab.seeThroughSent, "the adopted tab inherits the placeholder's see-through state")
            #expect(SpareSpy.backgrounds.isEmpty, "adopting the placeholder never paints an opaque browser background")
            #expect(SpareSpy.transparent.last?.browser == 101 && SpareSpy.transparent.last?.on == 1)

            // Live theme/window-background updates on the adopted chat page also never paint an opaque fill.
            tab.pageThemeDidChange()
            #expect(SpareSpy.backgrounds.isEmpty, "live theme updates on the adopted chat never write an opaque fill")

            // If an adopted tab later leaves see-through mode, transparency turns off cleanly.
            tab.pageSeeThrough = false
            tab.reachedFirstRealPage(settled: true)
            #expect(!SpareSpy.backgrounds.isEmpty)
            #expect(SpareSpy.transparent.last?.browser == 101 && SpareSpy.transparent.last?.on == 0)
        }
    }
}
