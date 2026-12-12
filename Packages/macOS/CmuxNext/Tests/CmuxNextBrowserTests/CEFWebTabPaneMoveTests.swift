import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

extension CEFSparePageSuites {
    /// A tab dragged from one pane into another moved without smoothness and looked as if it lost frames (user,
    /// 2026-12-08: web tabs dropped from one pane's tab strip into the other's, filmed at 60 a second; on two of
    /// four drops the whole picture stood still for 6 refreshes right after its first changed one).
    ///
    /// The pane that takes the tab moved the page into its own Chromium window in the turn of the show
    /// (`cmux_tab_move_to_window`, `CEFPaneHost.regroup`). Chromium takes a page that changes window out of in-tree
    /// hosting and ends its compositor, and the main thread waits for the GPU process to take the surface down. A
    /// page that is its window's only tab needs no such move: the window goes with it (`keepsWindow`), and the
    /// show is a move of one view inside the app's window. These tests count the Chromium calls of those shows.
    /// The stand-in shim and helpers are `CEFSparePageTests'` (`CEFSparePageFixture.swift`).
    @MainActor @Suite struct CEFWebTabPaneMoveTests {
        typealias Rig = CEFSparePageTests

        /// A web tab that is the only tab of its Chromium window, dropped into a pane that has a window of its own
        /// and back, five drops: no tab changes Chromium window, no window is made, no browser closes.
        @Test func aTabAloneInItsWindowChangesPanesFiveTimesWithNoChromiumMove() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let (top, other) = try pane(runtime, browser: 10, window: 1)
            let (bottom, tab) = try pane(runtime, browser: 11, window: 2)
            let (topPane, bottomPane) = (top.key.pane, bottom.key.pane)
            let (topKey, bottomKey) = (top.key, bottom.key)
            SpareSpy.clearRecords()

            for drop in 1...5 {
                if drop.isMultiple(of: 2) {
                    // Back into the pane it came from: the pane it leaves shows its own tab again.
                    tab.contentDidDisappear()
                    other.contentDidAppear(in: other.container)
                    show(tab, inPane: bottomPane)
                    #expect(runtime.hosts[bottomKey] === bottom, "drop \(drop): the pane with no window takes the tab's window as its own")
                } else {
                    // Into the other pane's strip: that pane's shown tab gives way to the dropped one.
                    tab.contentDidDisappear()
                    other.contentDidDisappear()
                    show(tab, inPane: topPane)
                    #expect(runtime.hosts[bottomKey] == nil, "drop \(drop): the pane it left makes a window of its own for its next web tab")
                    #expect(runtime.hosts[topKey] === top, "drop \(drop): the pane it joined keeps its own window")
                }
                #expect(SpareSpy.moved.count == 0, "drop \(drop): tabs moved between Chromium windows")
                #expect(SpareSpy.createWindowCalls == 0, "drop \(drop): Chromium windows made")
                #expect(tab.host === bottom && bottom.visibleTab === tab, "drop \(drop): the tab shows from the window it had")
                #expect(bottom.hostView.superview === tab.container, "drop \(drop): its window's view is in its own view")
            }

            // A tab switch away and back in the pane it was dropped into moves nothing either.
            tab.contentDidDisappear()
            other.contentDidAppear(in: other.container)
            other.contentDidDisappear()
            show(tab, inPane: topPane)
            #expect(SpareSpy.moved.count == 0, "a switch back to the dropped tab moved it between Chromium windows")
            #expect(SpareSpy.createWindowCalls == 0 && SpareSpy.closed.isEmpty && SpareSpy.added.isEmpty)
            #expect(tab.browserID == 11 && SpareSpy.windows[11] == 2, "the page is the one it was, in the window it was made in")
            #expect(other.browserID == 10 && top.tabs.count == 1, "the other pane's window holds its own tab only")
        }

        /// A tab its page opens (made by Chromium in the dropped tab's window) shows in the same pane from that
        /// window: it does not move into the pane's other window either.
        @Test func aTabOpenedByADroppedTabsPageStaysInItsWindow() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let (top, other) = try pane(runtime, browser: 10, window: 1)
            let (bottom, tab) = try pane(runtime, browser: 11, window: 2)
            tab.contentDidDisappear()
            other.contentDidDisappear()
            show(tab, inPane: top.key.pane)
            SpareSpy.clearRecords()

            SpareSpy.windows[40] = 2
            bottom.adoptChromiumTab(browser: 40)
            let opened = try #require(bottom.tabs.last)
            #expect(opened !== tab && opened.browserID == 40)
            tab.contentDidDisappear()
            show(opened, inPane: top.key.pane)
            #expect(SpareSpy.moved.count == 0, "the opened tab moved between Chromium windows")
            #expect(opened.host === bottom && bottom.visibleTab === opened)

            opened.contentDidDisappear()
            show(tab, inPane: top.key.pane)
            #expect(SpareSpy.moved.count == 0, "the switch back to its opener moved a tab between Chromium windows")
            #expect(tab.host === bottom && bottom.visibleTab === tab && SpareSpy.createWindowCalls == 0)
        }

        /// What the app cannot do without a Chromium move, unchanged: a tab that shares its pane's Chromium window
        /// with another tab joins the window of the pane it is dropped into (one move), so the two panes never
        /// show two tabs from one window's view.
        @Test func aTabThatSharesItsWindowStillJoinsThePanesWindow() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let (top, first) = try pane(runtime, browser: 10, window: 1)
            let (bottom, shown) = try pane(runtime, browser: 11, window: 2)
            // A second tab of the top pane's window, shown there (made after the frame, `tab_add`).
            let second = CEFTab(id: .random(), profile: .default, host: top, runtime: runtime)
            top.add(second)
            first.contentDidDisappear()
            show(second, inPane: top.key.pane)
            top.createDeferred()
            let browser = try #require(second.browserID)
            #expect(SpareSpy.windows[browser] == 1 && top.tabs.count == 2)
            SpareSpy.clearRecords()

            second.contentDidDisappear()
            first.contentDidAppear(in: first.container)
            shown.contentDidDisappear()
            show(second, inPane: bottom.key.pane)

            #expect(SpareSpy.moved.map(\.browser) == [browser] && SpareSpy.moved.map(\.anchor) == [11], "one move, into the pane's window")
            #expect(second.host === bottom && bottom.visibleTab === second && top.visibleTab === first)
            #expect(SpareSpy.createWindowCalls == 0)
        }

        /// A page no pane showed yet (made and loaded in the background in a window of its own) still joins the
        /// window of the pane that first shows it: one window per pane stays the rule for pages that were never
        /// on screen.
        @Test func aPageNoPaneShowedYetStillJoinsThePanesWindow() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let (top, first) = try pane(runtime, browser: 10, window: 1)
            let id = BrowserTabID.random()
            let own = runtime.host(for: CEFPaneKey(pane: BrowserPaneID(rawValue: CEFPaneHost.ownTabPrefix + id.rawValue), profile: .default))
            own.endOfTurn = { $0() }
            let unshown = CEFTab(id: id, profile: .default, host: own, runtime: runtime)
            own.add(unshown)
            unshown.load(Rig.address)
            CEFBackgroundLoad.start(unshown)
            own.createDeferred()
            SpareSpy.windows[12] = 3
            runtime.handle(.afterCreated(browser: 12, request: try #require(runtime.pendingWindows.first { $0.value === own }?.key), window: 3))
            #expect(unshown.browserID == 12 && own.hostView.superview == nil)
            SpareSpy.clearRecords()

            first.contentDidDisappear()
            show(unshown, inPane: top.key.pane)

            #expect(SpareSpy.moved.map(\.browser) == [12] && SpareSpy.moved.map(\.anchor) == [10], "one move, into the pane's window")
            #expect(unshown.host === top && top.visibleTab === unshown)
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

        /// The App shows `tab` in its pane `pane`: it names the pane (`PaneController.showSelected`), then the
        /// tab's view appears in that pane's page area (`CEFTabContentView.viewDidMoveToWindow`).
        private func show(_ tab: CEFTab, inPane pane: BrowserPaneID) {
            tab.willShow(inPane: pane)
            tab.contentDidAppear(in: tab.container)
        }
    }
}
