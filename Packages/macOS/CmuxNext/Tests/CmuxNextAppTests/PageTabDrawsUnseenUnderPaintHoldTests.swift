import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// Aziz 2026-12-07 (page and tab transitions: "Fix the blank screen during transitions", "Check whether Markdown files
/// trigger an edge case"). A page tab (Markdown, a file viewer, Settings) opened over another tab: the pane keeps the
/// tab before it until the page painted (`PanePaintHold`). In Chromium the page was in place under the hold's clear
/// view, which Chromium takes as hidden, and a hidden page draws no frame: the first frame the hold waited for could
/// not come, so the tab before it stayed for the hold's whole limit, 500 ms, whatever the page took. The page lies
/// outside the window for the hold, at its size, told visible, and is back in place in the turn its first frame ends
/// the hold. Runs a real pane in a window, with the Chromium page's test double.
@MainActor @Suite(.serialized, .closesItsWindows) struct PageTabDrawsUnseenUnderPaintHoldTests {
    private final class Rig {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let pane = PaneContentView(stripModel: TabStripModel(tabs: [TabItem(id: TabID("a"), title: "A"), TabItem(id: TabID("b"), title: "B")]),
                                   reveal: LaunchReveal(deadline: .zero))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("page-tab-unseen-\(UUID().uuidString)", isDirectory: true)
        /// The tab the pane shows before the page tab.
        let before = NSView()

        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("<!doctype html><title>Page</title>".utf8).write(to: root.appendingPathComponent("index.html"))
            window.isReleasedWhenClosed = false
            // The tab bar above the toolbar (the default): no header band.
            pane.barOrder = .aboveToolbar
            pane.frame = window.contentLayoutRect
            window.contentView = pane
            window.orderFrontRegardless()
            show(before)
        }

        func show(_ view: NSView) {
            pane.show(view)
            pane.layoutSubtreeIfNeeded()
        }

        /// A page tab whose page shows in Chromium (`chromium`), or in WebKit (nil). `started` false: its Chromium
        /// page is still being made when this returns (the test holds the start, ``Gate``).
        func pageTab(chromium: FakeChromiumHosting?, started: Bool = true) async throws -> (view: InternalPageView, page: PageWebView) {
            let descriptor = PageDescriptor(id: "test.page-tab-unseen", resource: "page-tab-unseen", namespaces: [])
            let page = try #require(PageWebView(descriptor: descriptor, root: root, routes: [], route: "#/", chromium: chromium))
            if started { await page.chromiumStart?.value }
            return (InternalPageView(key: "tab-with-page", page: .settings, content: page), page)
        }

        /// The tab views the pane draws now.
        var shown: [NSView] {
            pane.contentHost.subviews.filter { !$0.isHidden && $0.alphaValue > 0 }
        }

        func tearDown() {
            window.orderOut(nil)
            window.close()
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// Holds a Chromium start (`FakeChromiumHosting.beforeMaking`) until the test lets it go.
    @MainActor private final class Gate {
        private var waiter: CheckedContinuation<Void, Never>?
        private var isOpen = false
        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiter = $0 }
        }

        func open() {
            isOpen = true
            let waiting = waiter
            waiter = nil
            waiting?.resume()
        }
    }

    /// A page tab shown in the turn it was opened or reopened: its Chromium page is still being made when the pane's
    /// hold begins. The hold asked only a page that existed to draw out of sight, so this one stayed in place, its
    /// Chromium page arrived under the hold's clear view and was told hidden, and the tab before it stayed for the
    /// hold's whole limit (journal of a bench twin, 2026-12-08, a Markdown tab reopened: `paint-hold begin ...
    /// unseen=0`, an end at the limit with `painted=0`, the page's first frame a few refreshes later).
    @Test(.timeLimit(.minutes(1))) func aPageTabShownWhileItsChromiumPageIsStillMadeDrawsOutOfSightToo() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let hosting = FakeChromiumHosting(), gate = Gate()
        hosting.beforeMaking = { await gate.wait() }
        let (view, page) = try await rig.pageTab(chromium: hosting, started: false)
        defer { page.close() }
        let start = try #require(page.chromiumStart, "setup: the page starts no Chromium page")
        try #require(!page.showsChromium && hosting.made.isEmpty, "setup: the Chromium page was made before the tab showed")

        rig.show(view)

        try #require(rig.pane.paintHold.kept === rig.before, "setup: the pane did not keep the tab before the page")
        #expect(view.pagePlacement.isUnseen, "a page whose Chromium page is still being made stayed in place under the hold's clear view")
        #expect(page.liesOutsideWindowContent)

        gate.open()
        await start.value

        let chromium = try #require(hosting.made.first)
        try #require(page.showsChromium, "setup: the page does not show in Chromium")
        #expect(view.pagePlacement.isUnseen)
        #expect(chromium.visibility.last == true, "the Chromium page that arrived under its pane's paint hold was told hidden: its first frame cannot come and the hold lasts its limit")

        page.notePainted()

        #expect(rig.pane.paintHold.kept == nil, "the hold did not end with the page's first frame")
        #expect(view.alphaValue == 1)
        #expect(!view.pagePlacement.isUnseen)
        rig.pane.layoutSubtreeIfNeeded()
        #expect(page.frame.minX == 0, "the page is not back in place when the hold ends")
        #expect(!page.liesOutsideWindowContent)
        #expect(chromium.visibility.last == true)
        #expect(rig.shown.map(ObjectIdentifier.init) == [ObjectIdentifier(view)], "the painted page tab shows alone")
    }

    /// The Chromium page could not be made while the hold kept its tab out of sight: the page shows in WebKit, which
    /// draws under a clear view where it is, so it is back in place for the rest of the hold.
    @Test(.timeLimit(.minutes(1))) func aPageTabWhoseChromiumPageCannotBeMadeUnderTheHoldIsBackInPlace() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let hosting = FakeChromiumHosting(), gate = Gate()
        hosting.beforeMaking = { await gate.wait() }
        let (view, page) = try await rig.pageTab(chromium: hosting, started: false)
        defer { gate.open(); page.close() }
        rig.show(view)
        try #require(rig.pane.paintHold.kept === rig.before, "setup: the pane did not keep the tab before the page")
        try #require(view.pagePlacement.isUnseen, "setup: the page tab does not draw out of sight under the hold")

        page.fallBackToWebKit(.chromiumFailed, detail: "the test's Chromium page was never made")
        rig.pane.layoutSubtreeIfNeeded()

        #expect(!page.isOnChromium)
        #expect(!view.pagePlacement.isUnseen, "a WebKit page stayed outside the window for the hold")
        #expect(page.frame.minX == 0)
        #expect(rig.pane.paintHold.kept === rig.before, "the hold ended before the page painted")
        page.notePainted()
        #expect(rig.pane.paintHold.kept == nil)
        #expect(view.alphaValue == 1)
        #expect(rig.shown.map(ObjectIdentifier.init) == [ObjectIdentifier(view)])
    }

    @Test(.timeLimit(.minutes(1))) func aChromiumPageTabDrawsOutOfSightUntilItsFirstFrameEndsTheHold() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let hosting = FakeChromiumHosting()
        let (view, page) = try await rig.pageTab(chromium: hosting)
        defer { page.close() }
        let chromium = try #require(hosting.made.first)
        try #require(page.showsChromium, "setup: the page does not show in Chromium")

        rig.show(view)

        try #require(rig.pane.paintHold.kept === rig.before, "setup: the pane did not keep the tab before the page")
        #expect(rig.shown.contains { $0 === rig.before })
        #expect(view.alphaValue == 0)
        #expect(view.pagePlacement.isUnseen, "the page stayed in place under the hold's clear view, where Chromium draws nothing")
        let unseen = page.frame
        #expect(unseen.width == view.bounds.width, "the page out of sight is not as wide as its pane: its first frame is laid out for another size")
        #expect(unseen.maxX < 0)
        #expect(page.liesOutsideWindowContent)
        #expect(chromium.visibility.last == true, "a page tab under its pane's paint hold was told hidden: its first frame cannot come and the hold lasts its limit")

        page.notePainted()

        #expect(rig.pane.paintHold.kept == nil, "the hold did not end with the page's first frame")
        #expect(view.alphaValue == 1)
        #expect(!view.pagePlacement.isUnseen)
        rig.pane.layoutSubtreeIfNeeded()
        #expect(page.frame.size == unseen.size, "the page drew at another size than it shows at")
        #expect(page.frame.origin == NSPoint(x: unseen.minX - PageUnseenPlacement.offset, y: unseen.minY), "the page is not back in place when the hold ends")
        #expect(!page.liesOutsideWindowContent)
        #expect(chromium.visibility.last == true)
        #expect(rig.shown.map(ObjectIdentifier.init) == [ObjectIdentifier(view)], "the painted page tab shows alone")
    }

    /// The person went on to another tab before the page painted: the hold goes to that switch, and the page that
    /// never showed leaves the pane laid out in place, not outside the window (page tabs are shown again).
    @Test(.timeLimit(.minutes(1))) func aHoldHandedToTheNextSwitchPutsThePageBackInPlace() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let hosting = FakeChromiumHosting()
        let (first, firstPage) = try await rig.pageTab(chromium: hosting)
        let (second, secondPage) = try await rig.pageTab(chromium: hosting)
        defer { firstPage.close(); secondPage.close() }

        rig.show(first)
        try #require(first.pagePlacement.isUnseen, "setup: the first page tab does not draw out of sight under the hold")
        rig.show(second)

        #expect(rig.pane.paintHold.kept === rig.before, "the switch showed a page that has not painted, or an empty pane")
        #expect(!first.pagePlacement.isUnseen, "a page tab that left with a handed-off hold stayed outside the window")
        #expect(first.alphaValue == 1)
        #expect(firstPage.frame.minX == 0)
        #expect(second.pagePlacement.isUnseen)
        secondPage.notePainted()
        #expect(rig.pane.paintHold.kept == nil)
        #expect(!second.pagePlacement.isUnseen)
        #expect(rig.shown.map(ObjectIdentifier.init) == [ObjectIdentifier(second)])
    }

    /// A WebKit page draws under a clear view as it is: it stays in place for the hold.
    @Test(.timeLimit(.minutes(1))) func aWebKitPageTabStaysInPlaceUnderTheHold() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let (view, page) = try await rig.pageTab(chromium: nil)
        defer { page.close() }
        try #require(!page.showsChromium, "setup: the page shows in Chromium")

        rig.show(view)

        try #require(rig.pane.paintHold.kept === rig.before, "setup: the pane did not keep the tab before the page")
        #expect(!view.pagePlacement.isUnseen)
        #expect(page.frame.minX == 0)
        page.notePainted()
        #expect(rig.pane.paintHold.kept == nil)
        #expect(view.alphaValue == 1)
        #expect(rig.shown.map(ObjectIdentifier.init) == [ObjectIdentifier(view)])
    }
}
