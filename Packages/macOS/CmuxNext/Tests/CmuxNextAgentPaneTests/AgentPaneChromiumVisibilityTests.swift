import AppKit
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Testing
@testable import CmuxNextAgentPane
@testable import CmuxNextPages

/// Chromium follows every alpha hold, including holds outside a pane container.
@Suite(.serialized, .closesItsWindows)
@MainActor
struct AgentPaneChromiumVisibilityTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private final class GatedHost: NSView, PaneFirstPaintGated {
        var awaitsFirstPaint: Bool { true }
        func whenFirstPainted(_ body: @escaping () -> Void) {}
    }

    private func pane() async throws -> (AgentPaneView, FakeChromiumPage, NSWindow) {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file),
                                              pageHost: true, chromium: hosting))
        let page = try #require(view.page)
        await page.chromiumStart?.value
        let chromium = try #require(hosting.made.first)
        let window = NSWindow(contentRect: view.bounds, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        return (view, chromium, window)
    }

    /// The launch image stays until the chat paints: the document's first frame is an empty chat.
    @Test func pagePaintedWaitsForTheChatNotTheDocument() async throws {
        let (view, _, window) = try await pane()
        defer { view.page?.close(); window.close() }
        var ran = false
        view.whenPagePainted { ran = true }
        view.page?.notePainted()
        #expect(!ran, "the document's first frame cleared the launch image before the chat painted")
        view.model.markPainted()
        #expect(ran)
    }

    @Test func aWindowHoldHidesAndRevealsNestedChromium() async throws {
        let (view, chromium, window) = try await pane()
        defer { view.page?.close(); window.close() }
        view.loadingView.leave(over: view.pageContent, fades: false)
        let host = NSView()
        let outgoing = NSView()
        let incoming = GatedHost()
        window.contentView = host
        host.addSubview(outgoing)
        host.addSubview(incoming)
        incoming.addSubview(view)
        #expect(chromium.visibility.last == true)
        let hold = PanePaintHold(owner: "test.window.chromium-hold")
        hold.begin(outgoing: outgoing, incoming: incoming, in: host, release: { $0.removeFromSuperview() })
        #expect(chromium.visibility.last == false)
        hold.end()
        #expect(chromium.visibility.last == true)
        #expect(outgoing.superview == nil)
    }

    /// The loading state waits for the page's first frame: Chromium must keep drawing under it.
    @Test func loadingKeepsChromiumDrawingAndRevealsIt() async throws {
        let (view, chromium, window) = try await pane()
        defer { view.page?.close(); window.close() }
        view.loadingView.leave(over: view.pageContent, fades: false)
        view.beginLoadingState()
        #expect(view.pageContent.alphaValue == 0)
        #expect(chromium.visibility.last == true, "a hidden Chromium page never paints, so the loading state never left")
        view.loadingView.leave(over: view.pageContent, fades: false)
        #expect(view.pageContent.alphaValue == 1)
        #expect(chromium.visibility.last == true)
    }

    /// A move cover waits for the page's next frame: Chromium must keep drawing under it.
    @Test func aMoveCoverKeepsChromiumDrawing() async throws {
        let (view, chromium, window) = try await pane()
        defer { view.page?.close(); window.close() }
        view.loadingView.leave(over: view.pageContent, fades: false)
        view.model.markPainted()
        view.hideMovedPage(until: {})
        #expect(chromium.visibility.last == true)
        view.revealMovedPage()
        #expect(view.pageContent.alphaValue == 1)
        #expect(chromium.visibility.last == true)
    }

    @Test func handingOffAHoldKeepsWithdrawnChromiumHidden() async throws {
        let (view, chromium, window) = try await pane()
        defer { view.page?.close(); window.close() }
        view.loadingView.leave(over: view.pageContent, fades: false)
        let host = NSView()
        let outgoing = NSView()
        let incoming = GatedHost()
        window.contentView = host
        host.addSubview(outgoing)
        host.addSubview(incoming)
        incoming.addSubview(view)
        let hold = PanePaintHold(owner: "test.window.chromium-handoff")
        hold.begin(outgoing: outgoing, incoming: incoming, in: host, release: { $0.removeFromSuperview() })
        hold.handOff { $0.removeFromSuperview() }
        #expect(incoming.alphaValue == 1)
        #expect(chromium.visibility.last == false)
        host.addSubview(incoming)
        #expect(chromium.visibility.last == true)
    }

    /// A spare adopted for an existing chat waits outside the window until it drew the chat
    /// (`AgentPaneView.adoptSession`), under the pane's paint hold. Hidden by that hold's alpha, its
    /// Chromium page was throttled and drew the chat only at the hold's 500 ms limit: the adopted open
    /// came out slower than a cold one (HQ#5914). In place, the hold still hides it (#28002).
    @Test func anAdoptedPageHeldAwayKeepsDrawingUnderAPaintHold() async throws {
        let (view, chromium, window) = try await pane()
        defer { view.page?.close(); window.close() }
        view.loadingView.leave(over: view.pageContent, fades: false)
        let size = NSRect(x: 0, y: 0, width: 800, height: 600)
        let host = NSView(frame: size)
        let outgoing = NSView(frame: size)
        let incoming = GatedHost(frame: size)
        window.setContentSize(size.size)
        window.contentView = host
        host.addSubview(outgoing)
        host.addSubview(incoming)
        view.frame = size
        incoming.addSubview(view)
        view.pageContent.frame = AgentPaneView.awayFrame(of: size)
        let hold = PanePaintHold(owner: "test.window.adopted-away")
        hold.begin(outgoing: outgoing, incoming: incoming, in: host, release: { $0.removeFromSuperview() })
        #expect(chromium.visibility.last == true, "an adopted page held outside the window was hidden by the paint hold and drew late")
        view.pageContent.frame = size
        PageWebView.syncChromiumVisibility(in: view)
        #expect(chromium.visibility.last == false, "a page in place under a paint hold must stay hidden (#28002)")
        hold.end()
        #expect(chromium.visibility.last == true)
    }

    /// A chat that drew, moved to another pane at another size: the pane's paint hold keeps the tab before it until the
    /// chat drew at the new size. In place its Chromium page was hidden for the hold and drew no frame, so the pane
    /// showed the other tab for the hold's whole limit of 500 ms (60 frames at 120 Hz in the split-move bench; Leo
    /// 2026-11-22: "panes moving back and forth between splits ... slow ... jitters"). It draws outside the window for
    /// the hold and is back in place in the turn that ends it.
    private func movedChat() async throws -> (view: AgentPaneView, chromium: FakeChromiumPage, window: NSWindow, host: NSView, outgoing: NSView) {
        let (view, chromium, window) = try await pane()
        view.loadingView.leave(over: view.pageContent, fades: false)
        view.model.markPainted()
        try #require(view.pageDrawsOverCovers, "setup: the page shows in Chromium")
        let size = NSRect(x: 0, y: 0, width: 800, height: 600)
        let host = NSView(frame: size), outgoing = NSView(frame: size)
        window.setContentSize(size.size)
        window.contentView = host
        host.addSubview(outgoing)
        view.frame = size
        host.addSubview(view)
        view.layoutSubtreeIfNeeded()
        return (view, chromium, window, host, outgoing)
    }

    @Test func aPaintedPageUnderItsPanesPaintHoldDrawsOutOfSight() async throws {
        let (view, chromium, window, host, outgoing) = try await movedChat()
        defer { view.page?.close(); window.close() }
        let place = view.pageContent.frame
        let hold = PanePaintHold(owner: "test.pane.moved-chat")
        hold.begin(outgoing: outgoing, incoming: view, in: host, release: { $0.removeFromSuperview() })
        #expect(view.alphaValue == 0)
        #expect(view.pageContent.frame == AgentPaneView.awayFrame(of: place), "the page stayed in place under the hold")
        #expect(chromium.visibility.last == true, "a painted page under its pane's paint hold was hidden: it draws no frame and the hold lasts its limit")
        // A layout during the hold (its pane takes its size) keeps it out of sight, and drawing.
        view.setFrameSize(NSSize(width: 800, height: 400))
        view.layoutSubtreeIfNeeded()
        #expect(view.pageContent.frame.minX < -50_000 && view.pageContent.frame.height < place.height)
        #expect(chromium.visibility.last == true)
        hold.end()
        #expect(view.alphaValue == 1)
        #expect(view.pageContent.frame == view.topBar.pageFrame(in: view.bounds), "the page is not back in place when the hold ends")
        #expect(chromium.visibility.last == true)
        #expect(outgoing.superview == nil)
        // The next layout leaves it in place.
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        #expect(view.pageContent.frame == view.topBar.pageFrame(in: view.bounds))
    }

    @Test func aHandedOffHoldPutsThePageBackInPlace() async throws {
        let (view, _, window, host, outgoing) = try await movedChat()
        defer { view.page?.close(); window.close() }
        let place = view.pageContent.frame
        let hold = PanePaintHold(owner: "test.pane.moved-chat-handoff")
        hold.begin(outgoing: outgoing, incoming: view, in: host, release: { $0.removeFromSuperview() })
        try #require(view.pageContent.frame != place)
        hold.handOff { $0.removeFromSuperview() }
        #expect(view.pageContent.frame == place, "a page that left with a handed-off hold stayed outside the window")
        #expect(view.alphaValue == 1)
    }

    /// A chat or New Tab page that never painted, in a pane that showed another tab (a new chat, Cmd-T with no spare
    /// ready): in place under the hold's clear pane, as it was until 2026-12-07.
    private func newChat() async throws -> (view: AgentPaneView, chromium: FakeChromiumPage, window: NSWindow, host: NSView, outgoing: NSView) {
        let (view, chromium, window) = try await pane()
        view.loadingView.leave(over: view.pageContent, fades: false)
        try #require(view.pageDrawsOverCovers, "setup: the page shows in Chromium")
        try #require(view.neverPainted, "setup: the page painted already")
        let size = NSRect(x: 0, y: 0, width: 800, height: 600)
        let host = NSView(frame: size), outgoing = NSView(frame: size)
        window.setContentSize(size.size)
        window.contentView = host
        host.addSubview(outgoing)
        view.frame = size
        host.addSubview(view)
        view.layoutSubtreeIfNeeded()
        return (view, chromium, window, host, outgoing)
    }

    /// Aziz 2026-12-07: "cmd + t from a browser tab shows the previous browser tab's omnibar state for too long". A new
    /// chat opened from a browser tab kept the browser's address row over an emptied page from the hold's begin to its
    /// end 522 ms later (the bench app at 367fa3a52142, `debug.chat_open_trace`): the hold's limit, whatever the page
    /// took. A page that never painted stayed in place under the hold's clear pane, where Chromium takes it as hidden,
    /// and a hidden page draws no frame: the first frame the hold waited for could not come. It draws outside the
    /// window for the hold, as a painted page does, and its first frame ends the hold with the page back in place.
    @Test func aPageThatNeverPaintedDrawsOutOfSightUnderItsPanesPaintHoldUntilItsFirstFrameEndsIt() async throws {
        let (view, chromium, window, host, outgoing) = try await newChat()
        defer { view.page?.close(); window.close() }
        let place = view.pageContent.frame
        let hold = PanePaintHold(owner: "test.pane.unpainted-chat")
        var ended = 0
        hold.begin(outgoing: outgoing, incoming: view, in: host, release: { $0.removeFromSuperview() }, ended: { ended += 1 })
        #expect(view.alphaValue == 0)
        #expect(hold.kept === outgoing)
        #expect(view.pageContent.frame == AgentPaneView.awayFrame(of: place), "the page stayed in place under the hold, where Chromium draws nothing")
        #expect(chromium.visibility.last == true, "a page that never painted was hidden under its pane's paint hold: its first frame cannot come and the hold lasts its limit")
        // A layout during the hold keeps it out of sight, and drawing.
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        #expect(view.pageContent.frame == AgentPaneView.awayFrame(of: place))
        #expect(chromium.visibility.last == true)

        view.model.markPainted()

        #expect(ended == 1, "the hold did not end with the page's first frame")
        #expect(hold.kept == nil)
        #expect(view.alphaValue == 1)
        #expect(!view.holdsPageAway)
        #expect(view.pageContent.frame == view.topBar.pageFrame(in: view.bounds), "the page is not back in place when the hold ends")
        #expect(chromium.visibility.last == true)
        #expect(outgoing.superview == nil)
    }

    /// The hold's limit passed before the page painted: it shows as it is, in place, as before.
    @Test func aPageThatNeverPaintsIsBackInPlaceWhenItsHoldEnds() async throws {
        let (view, chromium, window, host, outgoing) = try await newChat()
        defer { view.page?.close(); window.close() }
        let place = view.pageContent.frame
        let hold = PanePaintHold(owner: "test.pane.unpainted-chat-limit")
        hold.begin(outgoing: outgoing, incoming: view, in: host, release: { $0.removeFromSuperview() })
        try #require(view.pageContent.frame != place)
        hold.end()
        #expect(view.alphaValue == 1)
        #expect(!view.holdsPageAway)
        #expect(view.pageContent.frame == place, "a page whose hold ran out stayed outside the window")
        #expect(chromium.visibility.last == true)
    }

    /// A new workspace showed its address row over an empty pane, with no composer, until a workspace switch
    /// (Nightly, 2026-12-11). Cmd-N's stand-in pane shows the New Tab page under its paint hold; the daemon's pane takes
    /// the page over in the same window while that hold still has it clear (Chromium hears "hidden"); the stand-in is
    /// torn down a frame later and cancels its hold, which gave the view its alpha back and told Chromium nothing.
    @Test func aPageThatAnotherPaneTookShowsToChromiumWhenItsOldPanesHoldIsCancelled() async throws {
        let (view, chromium, window, standIn, outgoing) = try await newChat()
        defer { view.page?.close(); window.close() }
        let hold = PanePaintHold(owner: "test.pane.stand-in-takeover")
        hold.begin(outgoing: outgoing, incoming: view, in: standIn, release: { $0.removeFromSuperview() })
        try #require(view.alphaValue == 0, "setup: the stand-in's hold keeps the page clear")
        // The daemon's pane takes the page over, in the same window, at the same place.
        let daemonPane = NSView(frame: standIn.frame)
        window.contentView?.addSubview(daemonPane)
        daemonPane.addSubview(view)
        view.layoutSubtreeIfNeeded()
        // The stand-in pane's teardown.
        hold.cancel()
        #expect(view.superview === daemonPane)
        #expect(view.alphaValue == 1)
        #expect(!view.holdsPageAway)
        #expect(view.pageContent.frame == view.topBar.pageFrame(in: view.bounds))
        #expect(chromium.visibility.last == true, "the page shows in its new pane and Chromium was left told it is hidden: a blank New Tab with no composer")
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// The lines a hold under test journals.
    private final class Journal {
        var lines: [String] = []
    }

    /// Bench and DEBUG builds journal each hold (a pane's goes to `debug.journal`): how long it kept the tab before
    /// it, whether the incoming page drew out of sight for it, and whether it ended with the page's paint. The bench
    /// reads a fix of the hold from these lines, base against fix.
    @Test func aHoldJournalsItsLengthAndWhetherItEndedWithThePaint() async throws {
        let (view, _, window, host, outgoing) = try await newChat()
        defer { view.page?.close(); window.close() }
        let journal = Journal()
        let what = "owner=test.pane.journalled-hold view=AgentPaneView never_painted=1 unseen=1"

        let hold = PanePaintHold(owner: "test.pane.journalled-hold", journal: { journal.lines.append($0) })
        hold.begin(outgoing: outgoing, incoming: view, in: host, release: { $0.isHidden = true })
        #expect(journal.lines == ["paint-hold begin \(what)"])
        // The hold runs out before the page painted, then the page paints.
        hold.end()
        #expect(journal.lines.count == 2)
        #expect(journal.lines.last?.hasPrefix("paint-hold end \(what) ms=") == true)
        #expect(journal.lines.last?.hasSuffix(" painted=0") == true)
        view.model.markPainted()
        #expect(journal.lines.count == 3)
        #expect(journal.lines.last?.hasPrefix("paint-hold late-paint \(what) ms_after_end=") == true)
    }

    @Test func aHoldThatEndsWithThePaintJournalsIt() async throws {
        let (view, _, window, host, outgoing) = try await newChat()
        defer { view.page?.close(); window.close() }
        let journal = Journal()

        let hold = PanePaintHold(owner: "test.pane.journalled-paint", journal: { journal.lines.append($0) })
        hold.begin(outgoing: outgoing, incoming: view, in: host, release: { $0.isHidden = true })
        view.model.markPainted()
        #expect(journal.lines.count == 2, "a hold that ended with the paint wrote a late paint, or no end")
        #expect(journal.lines.last?.hasPrefix("paint-hold end owner=test.pane.journalled-paint view=AgentPaneView never_painted=1 unseen=1 ms=") == true)
        #expect(journal.lines.last?.hasSuffix(" painted=1") == true)
    }

    /// A hold given no journal writes nothing and keeps nothing.
    @Test func aHoldWithNoJournalRunsAsBefore() async throws {
        let (view, _, window, host, outgoing) = try await newChat()
        defer { view.page?.close(); window.close() }
        let hold = PanePaintHold(owner: "test.pane.no-journal")
        hold.begin(outgoing: outgoing, incoming: view, in: host, release: { $0.isHidden = true })
        view.model.markPainted()
        #expect(hold.kept == nil)
        #expect(view.alphaValue == 1)
    }
    #endif

    /// Its pane drew its picture under it while the hold had it drawing out of sight (the launch read ended meanwhile,
    /// or the hold's limit asked for the picture): the page stays out of sight for the picture when the hold ends, as a
    /// page over its picture does (`holdChromiumPageUntilPainted`), and comes back when it painted. In place it drew
    /// its see-through text over the picture.
    @Test func aPictureDrawnUnderAPageTheHoldKeepsUnseenKeepsItOutOfSightUntilItPainted() async throws {
        let (view, chromium, window, host, outgoing) = try await newChat()
        defer { view.page?.close(); window.close() }
        let place = view.pageContent.frame
        let hold = PanePaintHold(owner: "test.pane.unpainted-chat-picture")
        hold.begin(outgoing: outgoing, incoming: view, in: host, release: { $0.removeFromSuperview() })
        try #require(view.pageContent.frame == AgentPaneView.awayFrame(of: place))

        view.holdChromiumPageUntilPainted()
        hold.end()

        #expect(view.alphaValue == 1)
        #expect(view.holdsPageAway, "the hold's end put a page that has not painted in place over its picture")
        #expect(view.pageContent.frame == AgentPaneView.awayFrame(of: place))
        #expect(chromium.visibility.last == true, "a page that waits out of sight for its first frame was told hidden")
        view.model.markPainted()
        #expect(!view.holdsPageAway)
        #expect(view.pageContent.frame == view.topBar.pageFrame(in: view.bounds), "the page did not come back when it painted")
    }

    /// A prewarmed spare parked off screen must paint before it is adopted. Hidden by its parking's alpha, a
    /// Chromium spare never painted, and every Cmd-T waited for the pane hold's 500 ms limit (Leo 2026-10-30:
    /// "Man we know what the new tab page looks like how can it be sdlow").
    @Test func anOffscreenParkingKeepsAParkedSpareDrawing() async throws {
        let (view, chromium, window) = try await pane()
        defer { view.page?.close(); window.close() }
        view.loadingView.leave(over: view.pageContent, fades: false)
        let host = NSView()
        let parking = PageOffscreenParking() // the New Tab spare's parking: alpha 0, off screen
        window.contentView = host
        host.addSubview(parking)
        parking.addSubview(view)
        PageWebView.syncChromiumVisibility(in: view)
        #expect(chromium.visibility.last == true, "a parked Chromium spare hidden by its parking's alpha never paints")
        // Any other transparent ancestor (a paint hold) still hides it (#28002).
        parking.alphaValue = 1
        host.alphaValue = 0
        PageWebView.syncChromiumVisibility(in: view)
        #expect(chromium.visibility.last == false)
    }

    /// A Cloud start draws the chat out of sight first (`paintParked`), then moves it into its pane in the same
    /// window at the same size (no window move, no layout). `viewDidMoveToSuperview()` must re-sync Chromium
    /// visibility so the chat does not stay hidden until a workspace switch.
    @Test func aChatTakenFromItsParkingIntoAPaneInTheSameWindowShowsToChromium() async throws {
        let (view, chromium, window) = try await pane()
        defer { view.page?.close(); window.close() }
        view.loadingView.leave(over: view.pageContent, fades: false)
        let size = NSRect(x: 0, y: 0, width: 800, height: 600)
        window.setContentSize(size.size)
        view.layoutSubtreeIfNeeded()
        let page = try #require(view.page)
        let host = NSView(frame: size)
        window.contentView = host
        let parking = PageOffscreenParking(frame: PageOffscreenParking.frame(in: host.bounds, size: size.size))
        (parking.identifier, parking.autoresizingMask) = (AgentPaneView.paintParkingID, [])
        host.addSubview(parking)
        view.frame = parking.bounds
        parking.addSubview(view)
        view.layoutSubtreeIfNeeded()
        page.awayDrawing.drawnSize = page.bounds.size
        page.notePainted()
        view.model.markPainted()
        try #require(view.frame.size == size.size && page.awayDrawing.drawnSize == page.bounds.size)
        try #require(chromium.visibility.last == false)
        try #require(!page.needsLayout)
        host.addSubview(view)
        view.layoutSubtreeIfNeeded()
        #expect(page.window === window && page.bounds.size == page.awayDrawing.drawnSize)
        #expect(chromium.visibility.last == true)
    }

    /// A page view tells a new Chromium page whether it shows in the same run that makes the page its own. Until it
    /// tells, the page counts as not shown, and the lookup of the pane under a page window answers no view for it.
    /// The row reads the page view at each turn of the main actor from the start, and at the first turn that has the
    /// Chromium page it wants the tell made, with the value that a tell gives then.
    @Test func aNewChromiumPageIsToldWhetherItShowsInTheRunThatStartsIt() async throws {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file),
                                              pageHost: true, chromium: hosting))
        let page = try #require(view.page)
        let window = NSWindow(contentRect: view.bounds, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { page.close(); window.close() }
        try #require(!page.showsChromium, "setup: the page view has its Chromium page before the first turn after its start")
        var turns = 0
        let limit = ContinuousClock.now + .seconds(5)
        while !page.showsChromium, ContinuousClock.now < limit {
            await Task.yield()
            turns += 1
        }
        try #require(page.showsChromium, "setup: the page view has no Chromium page after \(turns) turns and 5 s")
        let chromium = try #require(hosting.made.first)
        let told = chromium.visibility, shows = page.chromiumShows
        page.setChromiumVisibility(true)
        print("AgentPaneChromiumVisibilityTests: the first turn that has the Chromium page (turn \(turns)): the page view told it \(told); "
            + "a tell at that turn gives \(page.chromiumShows)")
        #expect(!told.isEmpty, "the page view has a new Chromium page and did not tell it whether it shows")
        #expect(shows == page.chromiumShows, "the page view told its new Chromium page \(shows); a tell at that turn gives \(page.chromiumShows)")
    }
}
