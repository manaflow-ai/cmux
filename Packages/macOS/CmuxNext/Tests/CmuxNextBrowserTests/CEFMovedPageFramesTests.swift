import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

extension CEFSparePageSuites {
    /// A web tab dropped into a pane that showed a terminal left that pane's page area empty for some refreshes
    /// (User, 2026-12-08, filmed at 60 a second: "old content stays until the new one can be drawn; never an empty
    /// pane").
    ///
    /// A tab that shares its pane's Chromium window changes window when another pane shows it
    /// (`cmux_tab_move_to_window`, `CEFPaneHost.regroup`). Chromium makes the page's compositor again in the window it
    /// joins, and the page's area is empty until that one's first frame. ``CEFMovedPageFrames`` waits for it: the
    /// first remote-layer id under the page's view that the page did not have before the move. These tests count the
    /// Chromium moves, the reads of a page's ids and the display refreshes a wait reads, with the ids and the
    /// refreshes in the test's hands; nothing here reads a clock. The stand-in shim and helpers are
    /// `CEFSparePageTests'` (`CEFSparePageFixture.swift`).
    @MainActor @Suite struct CEFMovedPageFramesTests {
        typealias Rig = CEFSparePageTests

        /// The remote-layer ids under one page's view, as the test says they are now (nil: no view in the tree), and
        /// how often they were read.
        final class IDs {
            var now: Set<UInt32>? = [7]
            var reads = 0
        }

        /// A view of `tab` as the pane's paint hold asks it (the browser's view in the App).
        final class Shown: BrowserMovedPageWaiting {
            let tab: any BrowserTab
            init(_ tab: any BrowserTab) { self.tab = tab }
        }

        /// The move starts the wait. The id the page had, listed again, keeps it, and so do no id and no view; the
        /// first id the page did not have ends it at that refresh, once, and nothing is read after it.
        @Test func aTabMovedIntoAnotherPanesWindowWaitsForTheFirstIdItDidNotHave() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let (tab, _, bottom, ids, frames) = try sharedTab(runtime)
            let shown = Shown(tab), drawn = Rig.Count()

            show(tab, inPane: bottom.key.pane)
            #expect(SpareSpy.moved.count == 1, "tabs moved between Chromium windows")
            let wait = try #require(CEFMovedPageFrames.pending(of: tab), "the moved page does not wait for its first frame in the window it joined")
            #expect(shown.awaitsFirstPaint && ids.reads == 1, "one read, before the move")
            shown.whenFirstPainted { drawn.value += 1 }

            frames.tick() // the id it had before the move, listed again
            ids.now = []
            frames.tick() // no id listed
            ids.now = nil
            frames.tick() // no view in the tree
            #expect(shown.awaitsFirstPaint && drawn.value == 0, "the wait ended with no new id")
            ids.now = [7, 9]
            frames.tick()
            #expect(!shown.awaitsFirstPaint && wait.isDone && drawn.value == 1, "the first id the page did not have did not end the wait")
            #expect(wait.refreshesRead == 4 && ids.reads == 5, "refreshes read until the page drew")
            frames.tick()
            #expect(wait.refreshesRead == 4 && ids.reads == 5 && drawn.value == 1, "a refresh was read after the wait ended")
        }

        /// A wait whose new id never comes ends by itself at the bound, counted in refreshes.
        @Test func aWaitWithNoNewIdEndsAtTheBound() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let (tab, _, bottom, _, frames) = try sharedTab(runtime)
            let drawn = Rig.Count()

            show(tab, inPane: bottom.key.pane)
            let wait = try #require(CEFMovedPageFrames.pending(of: tab))
            wait.whenDrawn { drawn.value += 1 }
            for _ in 1..<CEFMovedPageFrames.refreshBound { frames.tick() }
            #expect(!wait.isDone && drawn.value == 0, "the wait ended before its bound")
            frames.tick()
            #expect(wait.isDone && drawn.value == 1, "the wait outlived its bound")
            #expect(wait.refreshesRead == CEFMovedPageFrames.refreshBound, "refreshes read")
        }

        /// No wait where the app made no move: a tab alone in its Chromium window, shown by a pane that has none,
        /// takes its window along (no Chromium call), and what waits on its frame runs at once.
        @Test func aTabThatKeepsItsWindowWaitsForNothing() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let (host, tab) = try pane(runtime, browser: 10, window: 1)
            let ids = IDs(), frames = ManualFrames(), drawn = Rig.Count(), shown = Shown(tab)
            give(host, ids, frames)
            SpareSpy.clearRecords()

            tab.contentDidDisappear()
            show(tab, inPane: BrowserPaneID(rawValue: UUID().uuidString))
            shown.whenFirstPainted { drawn.value += 1 }
            frames.tick()
            #expect(SpareSpy.moved.isEmpty && tab.host === host, "the tab changed Chromium window")
            #expect(!shown.awaitsFirstPaint && drawn.value == 1, "a page that kept its window waits for a frame")
            #expect(ids.reads == 1, "ids read after a show that moved nothing")
        }

        /// A move the fork refuses leaves the page in the window it drew in: no wait starts.
        @Test func aMoveTheForkRefusesStartsNoWait() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let (tab, _, bottom, ids, frames) = try sharedTab(runtime)
            SpareSpy.moveAnswer = 0

            show(tab, inPane: bottom.key.pane)
            frames.tick()
            #expect(SpareSpy.moved.count == 1, "the move was not asked of the fork")
            #expect(CEFMovedPageFrames.pending(of: tab) == nil && ids.reads == 1, "a page that did not move waits for a frame")
        }

        /// A page that goes back to the host it left (the fork could not move it into a window made for it,
        /// `returnFromRegroup`) never changed window: it stops waiting at once, and its wait ends at the next
        /// refresh with nothing read.
        @Test func aTabThatGoesBackToTheWindowItHadEndsItsWait() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let (tab, top, bottom, ids, frames) = try sharedTab(runtime)
            let shown = Shown(tab), drawn = Rig.Count()

            show(tab, inPane: bottom.key.pane)
            let wait = try #require(CEFMovedPageFrames.pending(of: tab))
            wait.whenDrawn { drawn.value += 1 }
            bottom.returnFromRegroup(tab, to: top)
            #expect(tab.host === top && !shown.awaitsFirstPaint, "a page back where it drew still waits")
            frames.tick()
            #expect(wait.isDone && drawn.value == 1, "its wait did not end")
            #expect(wait.refreshesRead == 0 && ids.reads == 1, "refreshes read for a page that is back where it drew")
        }

        /// A web tab that shares the top pane's Chromium window with that pane's first tab, hidden there now, and a
        /// bottom pane with a window of its own. The tab's ids (7 before any move) and both panes' refreshes are the
        /// test's.
        private func sharedTab(_ runtime: CEFRuntime) throws -> (CEFTab, CEFPaneHost, CEFPaneHost, IDs, ManualFrames) {
            let (top, first) = try pane(runtime, browser: 10, window: 1)
            let (bottom, other) = try pane(runtime, browser: 11, window: 2)
            // A second tab of the top pane's window, shown there (made after the frame, `tab_add`).
            let tab = CEFTab(id: .random(), profile: .default, host: top, runtime: runtime)
            top.add(tab)
            first.contentDidDisappear()
            show(tab, inPane: top.key.pane)
            top.createDeferred()
            let browser = try #require(tab.browserID)
            #expect(SpareSpy.windows[browser] == 1 && top.tabs.count == 2)
            tab.contentDidDisappear()
            first.contentDidAppear(in: first.container)
            other.contentDidDisappear()
            let ids = IDs(), frames = ManualFrames()
            give(top, ids, frames)
            give(bottom, ids, frames)
            SpareSpy.clearRecords()
            return (tab, top, bottom, ids, frames)
        }

        /// `host`'s waits read `ids` and tick on `frames`.
        private func give(_ host: CEFPaneHost, _ ids: IDs, _ frames: ManualFrames) {
            host.commitLayoutWait = CEFCommitLayoutWait(frames: frames.frames)
            host.commitLayoutWait.movedPages.ids = { _ in
                ids.reads += 1
                return ids.now
            }
        }

        /// A pane with one web tab shown from a live Chromium window of its own (`browser` in `window`), as the
        /// App shows it: the pane named, then the tab's view appearing.
        private func pane(_ runtime: CEFRuntime, browser: Int32, window: Int32) throws -> (CEFPaneHost, CEFTab) {
            let host = runtime.host(for: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default))
            host.endOfTurn = { $0() }
            let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            tab.container.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
            host.add(tab)
            show(tab, inPane: host.key.pane)
            host.createDeferred()
            SpareSpy.windows[browser] = window
            runtime.handle(.afterCreated(browser: browser, request: try #require(runtime.pendingWindows.first { $0.value === host }?.key), window: window))
            #expect(host.isLive && tab.browserID == browser && host.visibleTab === tab)
            return (host, tab)
        }

        /// The App shows `tab` in its pane `pane`: it names the pane, then the tab's view appears in that pane's
        /// page area (`CEFTabContentView.viewDidMoveToWindow`).
        private func show(_ tab: CEFTab, inPane pane: BrowserPaneID) {
            tab.willShow(inPane: pane)
            tab.contentDidAppear(in: tab.container)
        }
    }
}
