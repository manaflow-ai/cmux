#if DEBUG
import AppKit
import CmuxNextDesign
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Leo 2026-11-03: "when i make a new workspace (new tab area) it is blank for a split second then the
/// composer comes for a split second and it grows or shrinks to a size for a split second". The New Tab
/// spare shows in Chromium, whose page draws in its own window: moved into a pane, that window must be
/// told to follow it in the first layout there, and a page parked at another size must not show until
/// it drew at the pane's size.
@Suite(.serialized, .closesItsWindows)
@MainActor
struct AgentPaneChromiumMoveTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// A Chromium page parked at 800 x 600, out of any window, laid out there as a Chromium page.
    private func parkedChromiumPage() async throws -> (AgentPaneView, FakeChromiumPage) {
        let file = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file), pageHost: true, testRoot: true,
                                              chromium: hosting))
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.layoutSubtreeIfNeeded()
        let deadline = Date().addingTimeInterval(5)
        while !view.debugShowsChromium, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(view.debugShowsChromium)
        // The page's place depends on its engine (#40286: a Chromium page's view is one point taller), and the layout
        // above ran before Chromium showed. The pane itself must ask for its layout when its page starts to show in
        // Chromium: the rig marks nothing, it only runs the layout that is due, as the parking window does each turn.
        // Without that, the app's parked spare stays one point short, and each take of it waits outside the window.
        view.layoutSubtreeIfNeeded()
        #expect(view.pageContent.frame == pagePlace(view, in: view.bounds), "the parked page is not laid out as a Chromium page")
        return (view, try #require(hosting.made.last))
    }

    /// Where a Chromium page's view lies in a pane of `bounds` (#40286): the content area, and the point above it,
    /// where the page window draws Chrome's frame and the pane clips it away (no hairline under the tab bar).
    private func pagePlace(_ view: AgentPaneView, in bounds: NSRect) -> NSRect {
        let content = view.topBar.contentFrame(in: bounds), band = AgentPaneTopBar.chromiumFrameBand
        return NSRect(x: content.minX, y: view.isFlipped ? content.minY - band : content.minY, width: content.width, height: content.height + band)
    }

    private func pane(_ size: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: NSRect(origin: .zero, size: size))
        return window
    }

    private func sizeWaits(_ page: FakeChromiumPage) -> Int {
        page.calls.filter { $0.method == "Runtime.evaluate" && ($0.params["expression"] as? String)?.contains("innerWidth") == true }.count
    }

    private final class CoveredPane: NSView, AgentPaneMoveCoverHost {
        var launchImageView: NSView?
        var launchImageInvokesResizeCallback = true
        var onLaunchImageCleared: (() -> Void)?
        func showLaunchImage(_ image: NSImage, at _: CGRect?, limit _: Duration) {
            let cover = NSImageView(frame: bounds)
            cover.image = image
            addSubview(cover)
            launchImageView = cover
        }

        func clearLaunchImage(ifShowing image: NSView) {
            guard launchImageView === image else { return }
            image.removeFromSuperview()
            launchImageView = nil
            onLaunchImageCleared?()
        }
    }

    @Test func splitCoverStaysUntilChromiumDrawsAtTheSplitSize() async throws {
        let (view, page) = try await parkedChromiumPage()
        let size = NSSize(width: 413, height: 587)
        let window = pane(size)
        defer { window.close() }
        let host = CoveredPane(frame: NSRect(origin: .zero, size: size))
        window.contentView?.addSubview(host)
        let frames = AgentPaneNewTabFrame.shared
        let appearance = host.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
        frames.store(NSImage(size: size), size: size, appearance: appearance, generation: frames.generation)
        view.coverMove(in: host, size: size, limit: .seconds(3), mark: { _ in })
        #expect(host.launchImageView != nil, "the first split frame uses the exact-size cached composer")
        var sawCoverWhileWaiting = false
        page.answer = { method, params in
            if method == "Runtime.evaluate", (params["expression"] as? String)?.contains("innerWidth") == true {
                sawCoverWhileWaiting = host.launchImageView != nil
            }
            return nil
        }
        host.addSubview(view)
        view.frame = host.bounds
        view.layoutSubtreeIfNeeded()
        #expect(host.launchImageView != nil)
        #expect(view.holdsPageAway)
        let deadline = Date().addingTimeInterval(5)
        while view.holdsPageAway, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sawCoverWhileWaiting)
        #expect(host.launchImageView == nil)
        #expect(!view.holdsPageAway)
        #expect(sizeWaits(page) == 1)
    }

    @Test func aPageParkedAtThePanesSizeShowsInPlaceInItsFirstLayout() async throws {
        let (view, page) = try await parkedChromiumPage()
        var moves = 0
        view.placeMovedChromiumPage { moves += 1 }
        let window = pane(NSSize(width: 800, height: 600))
        defer { window.close() }
        window.contentView?.addSubview(view)
        view.frame = window.contentView!.bounds
        view.layoutSubtreeIfNeeded()

        #expect(moves == 1)
        #expect(!view.holdsPageAway)
        #expect(view.pageContent.frame == pagePlace(view, in: view.bounds))
        #expect(sizeWaits(page) == 0)
        // Later layouts do not tell the window again.
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        #expect(moves == 1)
    }

    /// Undo of a Cmd-W takes the closed chat's kept page back. Its pane hid the page when the tab closed, and Chromium
    /// was told it is hidden; the page has not drawn since when Undo shows it again at the size it showed at. Shown in
    /// place in its first layout, the reopened chat's first frames were its pane without the transcript for 3 to 4
    /// refreshes. The page waits outside the window for its first frame after the show, and the hold waits for it.
    @Test func aPageHiddenInItsPaneWaitsForItsFrameWhenShownAgainAtTheSameSize() async throws {
        let (view, page) = try await parkedChromiumPage()
        let window = pane(NSSize(width: 800, height: 600))
        defer { window.close() }
        let root = try #require(window.contentView)
        root.addSubview(view)
        view.frame = root.bounds
        view.layoutSubtreeIfNeeded()
        view.page?.notePainted()
        view.model.markPainted()
        PageWebView.syncChromiumVisibility(in: view)
        try #require(page.visibility.last == true, "the chat did not show in its pane")
        // Cmd-W: the pane hides the page, then lets it go.
        view.isHidden = true
        PageWebView.syncChromiumVisibility(in: view)
        try #require(page.visibility.last == false)
        view.removeFromSuperview()
        view.isHidden = false
        let waitsBefore = sizeWaits(page)

        // Undo: the pane takes it back at the size it showed at.
        view.placeMovedChromiumPage()
        root.addSubview(view)
        view.frame = root.bounds
        #expect(view.movedPageWaits, "the hold ends on a page that has drawn no frame since it was hidden")
        view.layoutSubtreeIfNeeded()
        #expect(view.holdsPageAway, "the page showed in place with no frame since it was hidden")

        let deadline = Date().addingTimeInterval(5)
        while view.holdsPageAway, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!view.holdsPageAway)
        #expect(sizeWaits(page) == waitsBefore + 1)
        #expect(page.visibility.last == true)
        view.layoutSubtreeIfNeeded()
        #expect(view.pageContent.frame == pagePlace(view, in: view.bounds))
    }

    /// The kept page of a closed chat waits in its window's parking, out of sight (``AgentPageRetirer``), where it draws
    /// a frame and then reports hidden again. That frame out of sight is not one Undo's pane can show: the page still
    /// waits outside the window for its frame when the move brings it back.
    @Test func aHiddenPageThatDrewOnlyInItsParkingStillWaitsForItsFrameWhenShownAgain() async throws {
        let (view, page) = try await parkedChromiumPage()
        let window = pane(NSSize(width: 800, height: 600))
        defer { window.close() }
        let root = try #require(window.contentView)
        root.addSubview(view)
        view.frame = root.bounds
        view.layoutSubtreeIfNeeded()
        view.page?.notePainted()
        view.model.markPainted()
        PageWebView.syncChromiumVisibility(in: view)
        try #require(page.visibility.last == true, "the chat did not show in its pane")
        // Cmd-W: the pane hides the page, then the retirer parks it in its window, out of sight, where it draws once.
        view.isHidden = true
        PageWebView.syncChromiumVisibility(in: view)
        try #require(page.visibility.last == false)
        let parking = PageOffscreenParking(frame: PageOffscreenParking.frame(in: root.bounds, size: view.frame.size))
        root.addSubview(parking)
        parking.addSubview(view)
        view.frame = CGRect(origin: .zero, size: parking.frame.size)
        view.isHidden = false
        PageWebView.syncChromiumVisibility(in: view)
        let drewAway = Date().addingTimeInterval(5)
        while sizeWaits(page) == 0, Date() < drewAway { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        try #require(sizeWaits(page) == 1, "the parked page did not draw out of sight")
        let waitsBefore = sizeWaits(page)

        // Undo: the pane takes it back at the size it showed at.
        view.placeMovedChromiumPage()
        root.addSubview(view)
        view.frame = root.bounds
        #expect(view.movedPageWaits, "the hold ends on a page whose only frame since it was hidden was drawn out of sight")
        view.layoutSubtreeIfNeeded()
        #expect(view.holdsPageAway, "the page showed in place with no frame in its pane since it was hidden")
        let deadline = Date().addingTimeInterval(5)
        while view.holdsPageAway, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!view.holdsPageAway)
        #expect(sizeWaits(page) == waitsBefore + 1)
        #expect(!view.movedPageWaits)
        parking.removeFromSuperview()
    }

    /// The common switch: a tab switch away parks the chat drawn (``AgentPageDrawnParking``), never hidden, and the
    /// switch back shows it in place in its first layout, with no frame wait. The owed frame of a page hidden in its
    /// pane must add none here.
    @Test func aDrawnParkedChatComesBackWithNoFrameWait() async throws {
        let (view, page) = try await parkedChromiumPage()
        let window = pane(NSSize(width: 800, height: 600))
        defer { window.close() }
        let root = try #require(window.contentView)
        let host = CoveredPane(frame: root.bounds)
        root.addSubview(host)
        host.addSubview(view)
        view.frame = host.bounds
        view.layoutSubtreeIfNeeded()
        view.page?.notePainted()
        view.model.markPainted()
        PageWebView.syncChromiumVisibility(in: view)
        try #require(page.visibility.last == true, "the chat did not show in its pane")
        try #require(AgentPageDrawnParking.park(view), "the chat was not kept drawn")
        #expect(view.page?.hiddenSinceDrawn == false, "a drawn park counted as hidden")
        let waitsBefore = sizeWaits(page)

        try #require(AgentPageDrawnParking.install(view, in: host, at: host.bounds, fills: true, cover: host))
        #expect(!view.movedPageWaits, "the switch back waits for a frame")
        view.layoutSubtreeIfNeeded()
        #expect(!view.holdsPageAway, "the switch back holds the chat out of its pane")
        #expect(sizeWaits(page) == waitsBefore, "the switch back asked the page for a frame")
    }

    @Test func aReservedPageWaitsForItsFrameEvenWhenItsNativeSizeAlreadyMatches() async throws {
        let (view, page) = try await parkedChromiumPage()
        view.placeMovedChromiumPage(requiringFrame: true)
        let window = pane(NSSize(width: 800, height: 600))
        defer { window.close() }
        let root = try #require(window.contentView)
        root.addPrewarmedSubview(view)
        try #require(view.holdsPageAway, "native size alone cannot release a workspace reservation")
        let deadline = Date().addingTimeInterval(5)
        while view.holdsPageAway, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sizeWaits(page) == 1)
        #expect(!view.holdsPageAway)
        #expect(page.visibility.last == true)
    }

    @Test func aPageParkedAtAnotherSizeWaitsOutsideTheWindowUntilItDrewThere() async throws {
        let (view, page) = try await parkedChromiumPage()
        var asked = false
        page.answer = { method, params in
            guard method == "Runtime.evaluate", (params["expression"] as? String)?.contains("innerWidth") == true else { return nil }
            asked = true
            return nil
        }
        var moves = 0
        view.placeMovedChromiumPage { moves += 1 }
        let window = pane(NSSize(width: 1000, height: 700))
        defer { window.close() }
        window.contentView?.addSubview(view)
        view.frame = window.contentView!.bounds
        view.layoutSubtreeIfNeeded()

        // Laid out at the pane's size, outside the window, its window told: nothing of it shows yet.
        let final = pagePlace(view, in: view.bounds)
        #expect(moves == 1)
        #expect(view.holdsPageAway)
        #expect(view.pageContent.frame == AgentPaneView.awayFrame(of: final))

        // Once the page drew at that size it comes back in place, its window told again.
        let deadline = Date().addingTimeInterval(5)
        while view.holdsPageAway, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(asked)
        #expect(sizeWaits(page) == 1)
        #expect(!view.holdsPageAway)
        #expect(moves == 2)
        view.layoutSubtreeIfNeeded()
        #expect(view.pageContent.frame == final)
    }

    @Test func aFrameAtThePreviousWidthCannotRevealAPageBeforeItsNextLayout() async throws {
        let (view, page) = try await parkedChromiumPage()
        var resized = false
        page.answer = { method, params in
            guard method == "Runtime.evaluate",
                  (params["expression"] as? String)?.contains("innerWidth") == true, !resized else { return nil }
            // Cmd-N can give the page its workspace's width while a frame requested at the split's width returns.
            resized = true
            view.frame.size.width = 1400
            return nil
        }
        var moves = 0
        view.placeMovedChromiumPage { moves += 1 }
        let window = pane(NSSize(width: 1000, height: 700))
        defer { window.close() }
        window.contentView?.addSubview(view)
        view.frame = window.contentView!.bounds
        view.layoutSubtreeIfNeeded()
        try #require(view.holdsPageAway)

        let deadline = Date().addingTimeInterval(5)
        while !resized, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(resized, "the page never answered the first size wait")
        try await Task.sleep(for: .milliseconds(200)) // let the fake's old-size answer return before the next layout
        #expect(view.holdsPageAway, "the old-width frame revealed the page at the workspace's new width")
        #expect(moves == 1, "the page moved into view before it drew at the new width")

        view.layoutSubtreeIfNeeded()
        let final = pagePlace(view, in: view.bounds)
        #expect(view.pageContent.frame == AgentPaneView.awayFrame(of: final))
        while view.holdsPageAway, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sizeWaits(page) == 2)
        #expect(!view.holdsPageAway)
        #expect(view.pageContent.frame == final)
    }

    @Test(arguments: [800.0, 1280.0])
    func aPrewarmedWorkspacePageRendersAtItsFinalSizeBeforeItShows(width: Double) async throws {
        let (view, page) = try await parkedChromiumPage()
        let window = pane(NSSize(width: width, height: 600))
        defer { window.close() }
        let root = try #require(window.contentView)
        root.addPrewarmedSubview(view)
        let final = pagePlace(view, in: view.bounds)
        #expect(view.window === window)
        #expect(!view.isHiddenOrHasHiddenAncestor)
        #expect(view.alphaValue == 0)
        #expect(!view.frame.intersects(root.bounds))
        #expect(page.visibility.last == true, "offscreen prewarming paused Chromium")
        #expect(view.pageContent.frame == final)

        view.frame = root.bounds
        view.alphaValue = 1
        view.layoutSubtreeIfNeeded()
        #expect(view.pageContent.frame == final, "showing the pre-rendered page resized it")
        #expect(sizeWaits(page) == 0)
    }

    /// cmuxterm-hq#19032 (Leo 2026-11-22: "the content within neeeds to be ... settling ... instantly"): a chat moved
    /// into a pane that showed another chat left the pane's bare ground for about 130 ms (23 blank frames on half-chat
    /// `move_to_pane`, fleet job 9c35cd0a). The moved page waits outside the window for its frame at the new size, and
    /// no paint hold kept the chat before it: the page counted as shown (in its window, not hidden). It now says it
    /// waits, the hold takes it out of sight at once (a page in place under the hold's clear pane is hidden to
    /// Chromium and draws nothing), the hold's wait ends when it drew, and the page comes back only as the hold ends.
    @Test func aPageMovedAtAnotherSizeKeepsThePanesPaintHoldUntilItDrewThere() async throws {
        let (view, page) = try await parkedChromiumPage()
        view.model.markPainted()
        var frameAsked = false
        page.answer = { method, params in
            if method == "Runtime.evaluate", (params["expression"] as? String)?.contains("innerWidth") == true { frameAsked = true }
            return nil
        }
        #expect(!view.movedPageWaits, "a page with no move says it waits")
        view.placeMovedChromiumPage {}
        let window = pane(NSSize(width: 1000, height: 700))
        defer { window.close() }
        window.contentView?.addSubview(view)
        view.frame = window.contentView!.bounds
        #expect(view.movedPageWaits, "a page moved in at another size does not keep the tab before it")

        // The pane's hold starts, before the page's first layout there.
        var shown = 0
        #expect(view.whenMovedPageShows { shown += 1 })
        #expect(view.drawUnseenForPaintHold())
        #expect(view.holdsPageAway, "the page stays in place under the hold's clear pane, where Chromium draws nothing")
        view.layoutSubtreeIfNeeded()
        let final = pagePlace(view, in: view.bounds)
        #expect(view.pageContent.frame == AgentPaneView.awayFrame(of: final))

        let deadline = Date().addingTimeInterval(5)
        while shown == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(frameAsked)
        #expect(shown == 1, "the hold's wait did not end when the page drew at its pane's size")
        #expect(view.holdsPageAway, "the page came back before the hold ended: the pane shows neither chat")

        view.endDrawingUnseen()
        #expect(!view.holdsPageAway)
        view.layoutSubtreeIfNeeded()
        #expect(view.pageContent.frame == final)
        #expect(!view.movedPageWaits)
    }

    @Test func aPageMovedAtThePanesSizeTakesNoHold() async throws {
        let (view, _) = try await parkedChromiumPage()
        view.model.markPainted()
        view.placeMovedChromiumPage {}
        let window = pane(NSSize(width: 800, height: 600))
        defer { window.close() }
        window.contentView?.addSubview(view)
        view.frame = window.contentView!.bounds
        #expect(!view.movedPageWaits, "a page that shows in its first layout keeps the tab before it for a hold")
        var shown = 0
        #expect(view.whenMovedPageShows { shown += 1 })
        view.layoutSubtreeIfNeeded()
        #expect(shown == 1, "a hold that waits for a page shown in place lasts its limit")
        #expect(!view.whenMovedPageShows {})
    }

    /// A pane on its split's spring: it shows at `bounds` now and will rest at `rest` (`RestingPlacement`).
    private final class SpringingPane: NSView, RestingPlacement {
        var rest = NSSize.zero
        var restOffset: CGVector { CGVector(dx: 0, dy: bounds.height - rest.height) }
        var restContentSizeChange: CGSize? {
            let change = CGSize(width: rest.width - bounds.width, height: rest.height - bounds.height)
            return change == .zero ? nil : change
        }
    }

    /// The size (points) a size wait asks the page for: the function's arguments are `[height, width]` (sorted names).
    private static func sizeAsked(_ expression: String) -> NSSize? {
        guard let open = expression.range(of: ".apply(null, [", options: .backwards), let close = expression.lastIndex(of: "]") else { return nil }
        let values = expression[open.upperBound..<close].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        return values.count == 2 ? NSSize(width: values[1], height: values[0]) : nil
    }

    /// SPLIT OPEN (2026-11-10, films of #39993 on aws-m4pro-8, 120 Hz): Cmd-Shift-D's new pane showed no chat for 75 to
    /// 84 frames (about 650 ms). Its New Tab spare is moved into the pane while the pane is on its split's spring, so
    /// its first layout there is at a size the pane leaves in the next frame (242 pt of 459 in the film's trace). The
    /// page waited outside the window for a frame at THAT size, got each later size of the spring and never drew
    /// one: the wait ended only at its bound of 60 frames. The page takes the size its pane will REST at, once, in
    /// that first layout, keeps it while the pane grows, and waits for its frame at that size.
    @Test func aPageMovedIntoAPaneOnItsSplitSpringWaitsForTheSizeThePaneRestsAt() async throws {
        let (view, page) = try await parkedChromiumPage()
        var asked: [NSSize] = []
        page.answer = { method, params in
            guard method == "Runtime.evaluate", let expression = params["expression"] as? String, expression.contains("innerWidth") else { return nil }
            if let size = Self.sizeAsked(expression) { asked.append(size) }
            return nil
        }
        view.placeMovedChromiumPage {}
        let rest = NSSize(width: 1000, height: 700)
        let window = pane(rest)
        defer { window.close() }
        // The split's first frame with the chat in it: the pane shows 300 pt of the 700 pt it will rest at.
        let springing = SpringingPane(frame: NSRect(x: 0, y: 0, width: 1000, height: 300))
        springing.rest = rest
        window.contentView?.addSubview(springing)
        springing.addSubview(view)
        view.frame = springing.bounds
        view.layoutSubtreeIfNeeded()

        let atRest = pagePlace(view, in: NSRect(origin: .zero, size: rest)).size
        try #require(view.holdsPageAway, "the moved page shows at once: the test no longer reaches the wait")
        #expect(view.pageContent.frame.size == atRest,
                "the held page is laid out at \(view.pageContent.frame.size), a size of the spring, not the size its pane rests at \(atRest)")

        // The spring's next frames, in this turn (the page has not answered): the pane grows, the held page keeps the
        // one size it will show at.
        for height in [500.0, 650, 700] {
            springing.frame.size.height = height
            view.frame = springing.bounds
            view.layoutSubtreeIfNeeded()
            try #require(view.holdsPageAway)
            #expect(view.pageContent.frame.size == atRest, "the held page got the spring's size \(view.pageContent.frame.size) at pane height \(height)")
        }

        // The wait it started asks the page for a frame at the rest size, not at the first frame's size.
        let deadline = Date().addingTimeInterval(5)
        while asked.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let zoom = max(try #require(view.page).pageZoom, 0.01)
        let wanted = NSSize(width: atRest.width / zoom, height: atRest.height / zoom)
        let first = try #require(asked.first, "no size wait was asked of the page")
        #expect(abs(first.width - wanted.width) <= 1 && abs(first.height - wanted.height) <= 1,
                "the page waits for a frame at \(first), not at the size its pane rests at \(wanted): it never draws one and shows after the wait's bound")

        // Once it drew there it comes back in place at the pane's size.
        while view.holdsPageAway, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!view.holdsPageAway)
        view.layoutSubtreeIfNeeded()
        #expect(view.pageContent.frame == pagePlace(view, in: view.bounds))
    }

    /// A page that drew its frame while its pane is still on the spring does not come in at a size of the spring (it
    /// would get a new size in each of the spring's next frames): it shows in the layout the pane lands in.
    @Test func aPageThatDrewWhileItsPaneIsOnItsSpringShowsWhenThePaneLands() async throws {
        let (view, page) = try await parkedChromiumPage()
        var asked = 0
        page.answer = { method, params in
            if method == "Runtime.evaluate", let expression = params["expression"] as? String, expression.contains("innerWidth") { asked += 1 }
            return nil
        }
        view.placeMovedChromiumPage {}
        let rest = NSSize(width: 1000, height: 700)
        let window = pane(rest)
        defer { window.close() }
        let springing = SpringingPane(frame: NSRect(x: 0, y: 0, width: 1000, height: 300))
        springing.rest = rest
        window.contentView?.addSubview(springing)
        springing.addSubview(view)
        view.frame = springing.bounds
        view.layoutSubtreeIfNeeded()
        try #require(view.holdsPageAway, "the moved page shows at once: the test no longer reaches the wait")

        // The page answers its size wait (the fake answers at once) while the pane is at 300 pt of 700.
        let deadline = Date().addingTimeInterval(5)
        while asked == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(asked > 0, "no size wait was asked of the page")
        try await Task.sleep(for: .milliseconds(500)) // the fake's answer comes back in a later turn
        let atRest = pagePlace(view, in: NSRect(origin: .zero, size: rest)).size
        #expect(view.holdsPageAway, "the page came in while its pane is on its spring, at \(view.pageContent.frame.size)")
        #expect(view.pageContent.frame.size == atRest)

        // The pane lands: the page shows in that layout, at the pane's size.
        springing.frame.size.height = rest.height
        view.frame = springing.bounds
        view.layoutSubtreeIfNeeded()
        #expect(!view.holdsPageAway, "the page is still outside the window after its pane landed")
        #expect(view.pageContent.frame == pagePlace(view, in: view.bounds))
    }

    /// A page parked at the size its new pane rests at needs no new frame, but its pane is still on its spring: it
    /// does not come in at a size of the spring, and no size wait is asked of it. It shows when the pane lands.
    @Test func aPageParkedAtThePanesRestSizeShowsWhenThePaneLandsWithNoSizeWait() async throws {
        let (view, page) = try await parkedChromiumPage()
        var moves = 0
        view.placeMovedChromiumPage { moves += 1 }
        let rest = NSSize(width: 800, height: 600)
        let window = pane(rest)
        defer { window.close() }
        let springing = SpringingPane(frame: NSRect(x: 0, y: 0, width: 800, height: 250))
        springing.rest = rest
        window.contentView?.addSubview(springing)
        springing.addSubview(view)
        view.frame = springing.bounds
        view.layoutSubtreeIfNeeded()

        let atRest = pagePlace(view, in: NSRect(origin: .zero, size: rest)).size
        #expect(view.holdsPageAway, "the page shows in a pane on its spring: it gets a size in each spring frame")
        #expect(view.pageContent.frame.size == atRest, "the held page is at \(view.pageContent.frame.size), not at its pane's rest size \(atRest)")
        try await Task.sleep(for: .milliseconds(200))
        #expect(sizeWaits(page) == 0, "a page already drawn at the rest size was asked to wait for a size")
        #expect(view.holdsPageAway, "the page came in while its pane is on its spring")

        springing.frame.size.height = rest.height
        view.frame = springing.bounds
        view.layoutSubtreeIfNeeded()
        #expect(!view.holdsPageAway, "the page is still outside the window after its pane landed")
        #expect(view.pageContent.frame == pagePlace(view, in: view.bounds))
        #expect(moves == 2, "the page's window was told \(moves) times, not once out and once back")
    }
}
#endif
