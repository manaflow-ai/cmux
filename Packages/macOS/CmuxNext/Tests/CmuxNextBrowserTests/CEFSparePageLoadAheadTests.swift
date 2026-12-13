import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

extension CEFSparePageSuites {
    /// A new Chromium tab's request reached the server at 68 ms where Chrome's did at 16 (tab-content bench,
    /// 30 workspaces, 2026-12-07): the tab's browser is made after the frame of the key that asked for it, and its
    /// address was loaded only then, after the whole turn, its commit and the join. The spare page is a live browser
    /// already, so it loads the tab's address in the turn that shows the tab, before that turn's frame; the tab takes
    /// that same page after the frame, as before, and loads nothing again. An ordering, not a time.
    @MainActor @Suite struct CEFSparePageLoadAheadTests {
        typealias Fixture = CEFSparePageSuites.CEFSparePageTests

        /// The load is sent when the pane shows the tab, before the frame's commit (`createDeferred` is the work after
        /// it): nothing else of the join ran yet, and the join sends no second load.
        @Test func aNewTabsAddressLoadsInTheTurnThatShowsItBeforeTheFrame() throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (host, _, container) = try Fixture.liveHost(runtime)
            let page = try Fixture.spareWithPage(runtime)

            let link = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            link.load(Fixture.address)
            host.add(link)
            host.present(link, in: container)

            #expect(SpareSpy.loads.map(\.browser) == [page], "the load was not sent in the turn that showed the tab")
            #expect(SpareSpy.loads.map(\.url) == [Fixture.address.absoluteString])
            #expect(link.browserID == nil && runtime.tabsByBrowser[page] == nil, "the tab takes the page after the frame, as before")
            #expect(SpareSpy.moved.isEmpty && SpareSpy.activated.isEmpty && SpareSpy.added.isEmpty,
                    "nothing that holds the main thread ran before the frame")
            #expect(host.deferredCreations.count == 1)

            host.createDeferred()
            #expect(link.browserID == page && runtime.tabsByBrowser[page] === link)
            #expect(SpareSpy.loads.count == 1, "the join loaded the address again")
            #expect(SpareSpy.log == ["thaw \(page) devtools", "load \(page)", "move \(page)", "activate \(page)"],
                    "thawed and loaded in the key's turn, moved and shown after its frame")
            #expect(SpareSpy.added.isEmpty && SpareSpy.closed.isEmpty)
            #expect(host.hostView.layerHosting.browser == page)
        }

        /// What the page reported between the load and the join (its address here) reaches the tab when it takes the page.
        @Test func theTabTakesWhatThePageReportedBeforeItJoined() throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (host, _, container) = try Fixture.liveHost(runtime)
            let page = try Fixture.spareWithPage(runtime)
            let link = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            link.load(Fixture.address)
            host.add(link)
            host.present(link, in: container)

            runtime.handle(.address(browser: page, url: "https://example.com/redirected"))
            #expect(runtime.spareWindow.page?.loaded == false, "the page's own load is not an extension's")
            #expect(link.state.url == Fixture.address, "the tab heard of a page that is not its browser yet")
            host.createDeferred()
            #expect(link.browserID == page)
            #expect(link.state.url?.absoluteString == "https://example.com/redirected", "the tab did not replay the page's address")
            #expect(runtime.orphans.takeEarlyEvents(page).isEmpty, "the kept events were not taken")
        }

        /// An address the tab was given between its show and the frame (the person's own) is the one it ends on.
        @Test func anAddressGivenBeforeTheJoinReplacesTheLoad() throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (host, _, container) = try Fixture.liveHost(runtime)
            let page = try Fixture.spareWithPage(runtime)
            let other = try #require(URL(string: "https://example.org/typed"))
            let link = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            link.load(Fixture.address)
            host.add(link)
            host.present(link, in: container)
            link.load(other)
            host.createDeferred()

            #expect(link.browserID == page)
            #expect(SpareSpy.loads.map(\.url) == [Fixture.address.absoluteString, other.absoluteString])
        }

        /// A tab that closes before the frame leaves no page loading unseen: the page closes and the next is asked for.
        @Test func aTabClosedBeforeTheFrameLeavesNoPageLoading() throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (host, _, container) = try Fixture.liveHost(runtime)
            let page = try Fixture.spareWithPage(runtime)
            let needed = Fixture.Count()
            runtime.spareWindow.onNeeded = { needed.value += 1 }
            let link = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            link.load(Fixture.address)
            host.add(link)
            host.present(link, in: container)
            #expect(SpareSpy.loads.map(\.browser) == [page])

            link.close()
            host.createDeferred()
            #expect(SpareSpy.closed == [page], "the page that loaded for the closed tab did not close")
            #expect(runtime.spareWindow.page == nil)
            #expect(needed.value >= 1, "the next spare page was not asked for")
            #expect(SpareSpy.moved.isEmpty && SpareSpy.added.isEmpty)
        }

        /// A page that loads ahead for one tab is no blank page for another: a tab shown in the same turn makes its own.
        @Test func anotherTabNeverTakesAPageThatLoadsAhead() throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (host, _, container) = try Fixture.liveHost(runtime)
            let page = try Fixture.spareWithPage(runtime)
            let first = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            first.load(Fixture.address)
            host.add(first)
            host.present(first, in: container)
            let second = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            let other = try #require(URL(string: "https://example.org/second"))
            second.load(other)
            host.add(second)
            host.present(second, in: NSView(frame: container.frame))
            #expect(SpareSpy.loads.map(\.url) == [Fixture.address.absoluteString], "one page, one load ahead")

            host.createDeferred()
            #expect(first.browserID == page, "the tab whose address it loads takes it, shown or not")
            #expect(SpareSpy.added.map(\.url) == [other.absoluteString], "the other tab's browser is its own")
            #expect(SpareSpy.loads.count == 1 && SpareSpy.closed.isEmpty)
        }

        /// No load ahead where the tab will not take the spare page: no address, a history to restore, an agent's tab.
        @Test func aTabThatWillNotTakeThePageLoadsNothingAhead() throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (host, _, container) = try Fixture.liveHost(runtime)
            _ = try Fixture.spareWithPage(runtime)

            let blank = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            host.add(blank)
            host.present(blank, in: container)
            #expect(SpareSpy.loads.isEmpty && SpareSpy.log.isEmpty, "a tab with no address loaded ahead")
            blank.close()
            host.createDeferred()

            let restored = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            restored.pendingRestore = "saved-navigation"
            restored.load(Fixture.address)
            host.add(restored)
            host.present(restored, in: container)
            #expect(SpareSpy.loads.isEmpty && SpareSpy.log.isEmpty, "a restoring tab loaded ahead")
            restored.close()
            host.createDeferred()

            let agent = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            agent.isAgentDriven = true
            agent.load(Fixture.address)
            host.add(agent)
            host.present(agent, in: container)
            #expect(SpareSpy.loads.isEmpty && SpareSpy.log.isEmpty, "an agent's tab loaded ahead")
            #expect(runtime.spareWindow.page?.ahead == nil)
        }
    }
}
