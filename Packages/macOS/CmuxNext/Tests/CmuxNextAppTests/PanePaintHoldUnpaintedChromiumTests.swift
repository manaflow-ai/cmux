import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
@testable import CmuxNextTabs
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// A cold New Tab page in Chromium under a pane's paint hold (a Cmd-T with no prewarmed page and no picture). The hold
/// keeps the tab before it on screen, and its strip's cell, until the page draws its first frame; its alpha hid the
/// page's Chromium window, and a hidden Chromium page draws no frame, so every cold Cmd-T showed the new tab (and its
/// cell) only at the hold's limit, 500 ms (540 to 600 ms after the key in the running app). The page now draws that
/// first frame out of sight, outside the pane, and that frame ends the hold: the page comes back in place and the strip
/// shows its cell in the transaction that ends it.
///
/// The pane is a real `PaneContentView` with its strip in a window; the page is a real agent page view on the shared
/// page host with a fake Chromium (the package's tests have no Chromium host). The hold's clock is the test's: its
/// limit never passes unless the test moves it, so an end the test did not cause by a clock step came from the page.
@MainActor @Suite(.serialized, .closesItsWindows)
struct PanePaintHoldUnpaintedChromiumTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// A pane in a window that shows tab `old` (a plain view), with a cold Chromium New Tab page for tab `new`.
    @MainActor private struct Rig {
        let window: NSWindow
        let pane: PaneContentView
        let old: NSView
        let page: AgentPaneView
        let clock: ManualClock
        let folder: URL

        static let oldTab = TabID("old")
        static let newTab = TabID("new")

        init() async throws {
            folder = FileManager.default.temporaryDirectory.appending(path: "unpainted-hold-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: "index.html")
            try Data("<html><body></body></html>".utf8).write(to: file)
            page = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
                                              source: .bundled(file), pageHost: true, testRoot: true, chromium: FakeChromiumHosting()))
            await page.page?.chromiumStart?.value
            try #require(page.pageDrawsOverCovers, "setup: the page does not show in Chromium")
            let tabs = [TabItem(id: Self.oldTab, title: "old"), TabItem(id: Self.newTab, title: "New Tab")]
            pane = PaneContentView(stripModel: TabStripModel(tabs: tabs, selectedID: Self.oldTab))
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = pane
            clock = ManualClock()
            pane.paintHold.clock = clock // the hold's limit passes only when the test moves this clock
            old = NSView()
            pane.show(old, tab: Self.oldTab.rawValue)
            pane.stripView.syncFromModel(withContent: true)
            pane.layoutSubtreeIfNeeded()
        }

        /// The strip's selected cells.
        var selectedCells: [String] { pane.stripView.cells.filter { $0.value.isSelected }.map(\.key.rawValue) }

        /// The cold selection of `new`, as the pane controller does it: the strip waits at the key (`presentSelection`),
        /// the pane shows the page at the frame, then the strip syncs from the hold the show took (`showSelected`).
        func selectNew() -> Bool {
            pane.stripView.model.selectedID = Self.newTab
            pane.stripView.holdUntilContentShows()
            pane.show(page, tab: Self.newTab.rawValue)
            let held = pane.paintHold.waits(for: page)
            if held { pane.stripView.holdUntilContentShows() }
            pane.stripView.syncFromModel(withContent: !held)
            pane.layoutSubtreeIfNeeded()
            return held
        }

        /// Waits for the hold that keeps `old` to end; `cause` runs after the wait is set.
        func holdEnd(_ cause: () -> Void) async -> (cells: [String], pageShows: Bool)? {
            await withCheckedContinuation { (ended: CheckedContinuation<(cells: [String], pageShows: Bool)?, Never>) in
                let waits = pane.paintHold.afterHold(of: old) { [self] in
                    ended.resume(returning: (selectedCells, page.isOpaqueUpToItsWindow && page.pageContent.frame.intersects(page.bounds)))
                }
                if !waits { return ended.resume(returning: nil) }
                cause()
            }
        }

        func close() {
            page.close()
            window.close()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    @Test func aColdChromiumNewTabPageEndsItsPanesHoldAtItsFirstFrameWithItsStripCell() async throws {
        let rig = try await Rig()
        defer { rig.close() }
        try #require(!rig.page.model.hasPainted, "setup: the page painted before the switch")
        try #require(rig.selectNew(), "setup: the pane took no hold for a cold page with no picture, so this row judges nothing")
        #expect(rig.selectedCells == [Rig.oldTab.rawValue], "the strip shows cells \(rig.selectedCells) while the pane still shows the tab before the new one")
        // The fault: under the hold's clear view the page was hidden to Chromium and drew nothing until the limit.
        #expect(rig.page.page?.chromiumShows == true, "the page that never painted is hidden to Chromium during the hold: it draws no first frame, and the hold runs to its limit")
        #expect(!rig.page.pageContent.frame.intersects(rig.page.bounds), "the page draws its first frame in place under the hold's clear view, where it is hidden")

        let end = try #require(await rig.holdEnd { rig.page.model.markPainted() }, "the hold ended before the row could wait for its end")
        #expect(rig.pane.paintHold.kept == nil, "the page's first frame did not end the hold: it keeps the tab before it until its limit")
        #expect(end.cells == [Rig.newTab.rawValue], "the hold ended with the strip's selected cells \(end.cells), not the new tab's")
        #expect(end.pageShows, "the hold ended and the page is clear or still outside the pane: the pane shows neither tab")
    }

    /// The hold's limit passes before the page painted, and a picture comes under it meanwhile (the limit asks for one,
    /// as a resize or the end of a launch read does): the page stays outside the pane until its first frame, then comes
    /// back whole. In place over the picture, Chromium draws its first frames in pieces (the composer row drawn twice).
    @Test func aPageUnpaintedAtTheLimitOverItsPictureStaysAwayUntilItsFirstFrame() async throws {
        let rig = try await Rig()
        defer { rig.close() }
        let picture = NSImage(size: rig.pane.contentHost.bounds.size)
        var limitPassed = false // no picture at the show (the hold is taken), one when the limit asks
        rig.page.drawsLastPage = { [weak pane = rig.pane, weak page = rig.page] in
            // What the app's `drawLastPage` does for a New Tab page with a picture.
            guard limitPassed, let pane, let page else { return false }
            pane.showLaunchImage(picture)
            page.standOverPicture()
            page.holdChromiumPageUntilPainted()
            return true
        }
        try #require(rig.selectNew(), "setup: the pane took no hold for a cold page with no picture at its show")
        try await rig.clock.waitForSleeper()
        limitPassed = true
        let end = try #require(await rig.holdEnd { rig.clock.advance(by: PanePaintHold.limit) }, "the hold ended before the row could wait for its end")
        try #require(!rig.page.model.hasPainted && rig.pane.launchImageView != nil, "setup: no picture came under the page at the limit")
        #expect(end.cells == [Rig.newTab.rawValue], "the hold ended with the strip's selected cells \(end.cells), not the new tab's")
        #expect(!rig.page.pageContent.frame.intersects(rig.page.bounds), "the page came back in place over its picture before its first frame: Chromium draws it there in pieces")

        rig.page.model.markPainted()
        #expect(rig.page.pageContent.frame.intersects(rig.page.bounds), "the page painted and stayed outside the pane")
    }
}
