#if DEBUG
import AppKit
import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A New Tab page out of sight keeps the frame it drew last and draws no other until something waits for one. Given
/// another folder's context there, it took the context and kept the old frame: in the pane it moved into it stood as
/// the screen before for some refreshes, then drew its own (the film of 2026-12-07: after Cmd-T from a browser tab
/// and from a chat the page was "No folder" for three refreshes, then its folder's trust question came and the
/// composer jumped down by the question's height).
///
/// A painted page given a context of another screen owes a frame (`AgentPaneView.oweNewTabFrame`): it is asked for it
/// as it takes the context, and a move into a pane before that frame keeps the page out of the pane until it drew.
/// The frame that pays is one drawn after the page said its folder's trust question is in place, so the composer does
/// not move after the page shows; a page that never answers pays at a limit.
@Suite(.serialized, .closesItsWindows)
@MainActor
struct NewTabOwedFrameTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// The frame waits a page was asked for and has not been answered, oldest first: the test draws them.
    @MainActor
    private final class Frames {
        var asked: [() -> Void] = []

        /// The page drew the frame of its oldest wait.
        func draw() {
            guard !asked.isEmpty else { return }
            asked.removeFirst()()
        }
    }

    /// A pane's picture cover that draws nothing: where a moved page asks for its cover.
    private final class Pane: NSView, AgentPaneMoveCoverHost {
        var launchImageView: NSView?
        var launchImageInvokesResizeCallback = true
        var onLaunchImageCleared: (() -> Void)?

        func showLaunchImage(_: NSImage, at _: CGRect?, limit _: Duration) {
            let cover = NSView(frame: bounds)
            addSubview(cover, positioned: .below, relativeTo: nil)
            launchImageView = cover
        }

        func clearLaunchImage(ifShowing image: NSView) {
            guard launchImageView === image else { return }
            image.removeFromSuperview()
            launchImageView = nil
            let cleared = onLaunchImageCleared
            onLaunchImageCleared = nil
            cleared?()
        }
    }

    private static let size = NSSize(width: 800, height: 600)
    /// Two folders no other suite draws: each is a screen of its own.
    private static let here = AgentPaneNewTab(kind: .agent, cwd: "/owed-frame/here")
    private static let there = AgentPaneNewTab(kind: .agent, cwd: "/owed-frame/there")

    /// ``here`` as another key gives it: the same screen under another input token.
    private static var hereAgain: AgentPaneNewTab {
        var page = here
        page.inputToken = "owed-frame-token"
        return page
    }

    /// A New Tab page of ``here`` in no window, ``size`` large, its handshake done and (`painted`) its first paint
    /// too, whose frame waits the test answers. `chromium`: shown in Chromium and laid out there, as a parked spare.
    private func makePage(chromium: Bool = false, painted: Bool = true) async throws -> (view: AgentPaneView, chromium: FakeChromiumPage?, frames: Frames) {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        let model = AgentPaneModel(host: NoHost(), newTab: Self.here)
        let made = chromium
            ? AgentPaneView(model: model, source: .bundled(file), pageHost: true, testRoot: true, chromium: hosting)
            : AgentPaneView(model: model, source: .bundled(file), pageHost: false, testRoot: true, chromium: nil)
        let view = try #require(made)
        view.frame = NSRect(origin: .zero, size: Self.size)
        view.layoutSubtreeIfNeeded()
        if chromium {
            let deadline = Date().addingTimeInterval(5)
            while !view.debugShowsChromium, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(view.debugShowsChromium, "fixture: the page does not show in Chromium")
            // The layout that is due once the page shows in Chromium (its view is one point taller there).
            view.layoutSubtreeIfNeeded()
        }
        model.hasHandshake = true
        if painted { model.markPainted() }
        let frames = Frames()
        view.redraw.nextFrameOverride = { frames.asked.append($0) }
        // The page's word that its trust question is in place: at once, unless a test keeps it back. No test but the
        // limit's own runs into the debt's limit, however slow the Mac.
        model.newTabOwedFrame.trustRead = { $0() }
        model.newTabOwedFrame.limit = .seconds(30)
        return (view, chromium ? hosting.made.last : nil, frames)
    }

    private func makeWindow(_ size: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: NSRect(origin: .zero, size: size))
        return window
    }

    /// The waits a page's move asked for a frame at its pane's size (`PageWebView.afterFrame(at:)`).
    private func sizeWaits(_ page: FakeChromiumPage) -> Int {
        page.calls.filter { $0.method == "Runtime.evaluate" && ($0.params["expression"] as? String)?.contains("innerWidth") == true }.count
    }

    // MARK: The debt

    @Test func aPageGivenAnotherScreenAheadOfAKeyIsAskedForItsFrameAndOwesItUntilItDrew() async throws {
        let (view, _, frames) = try await makePage()
        #expect(!view.owesNewTabFrame)

        // The screen it draws already (another key's token): nothing to draw, nothing owed, no frame asked.
        #expect(!view.prepareNewTab(Self.hereAgain))
        #expect(!view.owesNewTabFrame)
        #expect(frames.asked.isEmpty, "a page that draws its screen already was asked for a frame")

        #expect(view.prepareNewTab(Self.there))
        #expect(view.owesNewTabFrame, "the page took another folder's context and counts as drawn: a pane shows its old frame")
        #expect(frames.asked.count == 1, "the page was not asked for a frame where it waits: it draws its new screen only in a pane")

        // The first frame can be one asked for before the context: it pays nothing, and the next is asked after it.
        frames.draw()
        #expect(view.owesNewTabFrame, "one frame paid: a wait in flight before the context answers with a frame of the screen before")
        #expect(frames.asked.count == 1)
        frames.draw()
        #expect(!view.owesNewTabFrame)
        #expect(frames.asked.isEmpty, "a page that drew its screen is asked for frames in turns nothing changed in")
    }

    @Test func aTabsAdoptionOwesAFrameOnlyWhenAPaintedPageDrewAnotherScreen() async throws {
        // A page that has not painted keeps no frame: its loading state covers it until it paints.
        let (unpainted, _, unpaintedFrames) = try await makePage(painted: false)
        unpainted.adoptNewTab(Self.there)
        #expect(!unpainted.owesNewTabFrame)
        #expect(unpaintedFrames.asked.isEmpty)

        let (view, _, frames) = try await makePage()
        // The key's context for the screen the page draws (the spare was prepared with it): no wait under the key.
        view.adoptNewTab(Self.hereAgain)
        #expect(!view.owesNewTabFrame, "an adoption that changes no screen holds the page back at every Cmd-T")
        #expect(frames.asked.isEmpty)

        // Another folder's context at the key: the page remounts its screen, a frame or more later.
        view.adoptNewTab(Self.there)
        #expect(view.owesNewTabFrame, "the page shows the screen before in its pane until it remounts")
        #expect(frames.asked.count == 1)

        // Back before any frame: the frames asked for the first context do not pay for the second.
        view.adoptNewTab(Self.here)
        #expect(frames.asked.count == 2)
        frames.draw() // the first context's first frame: its second is asked
        frames.draw() // the second context's first frame: its second is asked
        frames.draw() // the first context's second frame
        #expect(view.owesNewTabFrame, "a frame asked for an earlier context paid for a later one")
        frames.draw()
        #expect(!view.owesNewTabFrame)
        #expect(frames.asked.isEmpty)
    }

    /// A folder the page has no answer for is read first, and its trust question is drawn a read after the context
    /// (the film of 2026-12-07: "then the trust question came and the composer jumped down"). The frame that pays is
    /// asked for only once the page said the question is in place, whichever of that word and the first frame is late.
    @Test func theFrameThatPaysIsAskedOnceThePageSaidItsTrustQuestionIsInPlace() async throws {
        let (view, _, frames) = try await makePage()
        var said: [() -> Void] = []
        view.model.newTabOwedFrame.trustRead = { said.append($0) }

        // The read outlasts the first frame.
        #expect(view.prepareNewTab(Self.there))
        try #require(view.owesNewTabFrame && frames.asked.count == 1 && said.count == 1)
        frames.draw()
        #expect(view.owesNewTabFrame)
        #expect(frames.asked.isEmpty, "a frame from before the trust question was asked for as the one that pays: the composer moves after the page shows")
        said.removeFirst()()
        #expect(frames.asked.count == 1)
        #expect(view.owesNewTabFrame)
        frames.draw()
        #expect(!view.owesNewTabFrame)

        // The page's word comes before the first frame.
        view.adoptNewTab(Self.here)
        try #require(view.owesNewTabFrame && frames.asked.count == 1 && said.count == 1)
        said.removeFirst()()
        #expect(frames.asked.count == 1, "the frame that pays was asked for while the first was on the way: it is answered with that one's frame")
        frames.draw()
        #expect(view.owesNewTabFrame && frames.asked.count == 1)
        frames.draw()
        #expect(!view.owesNewTabFrame)
        #expect(frames.asked.isEmpty && said.isEmpty)
    }

    @Test func aPageThatNeverAnswersPaysAtTheLimitAndItsLateFramePaysNothing() async throws {
        let (view, _, frames) = try await makePage()
        view.model.newTabOwedFrame.limit = .milliseconds(50)
        #expect(view.prepareNewTab(Self.there))
        try #require(view.owesNewTabFrame && frames.asked.count == 1)
        let deadline = Date().addingTimeInterval(5)
        while view.owesNewTabFrame, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!view.owesNewTabFrame, "a page that never draws keeps every pane it moves into waiting")

        // The next context owes again, and the late frames of the one before pay nothing for it.
        view.model.newTabOwedFrame.limit = .seconds(30)
        view.adoptNewTab(Self.here)
        try #require(view.owesNewTabFrame && frames.asked.count == 2)
        frames.draw() // the first context's first frame: its second is asked
        frames.draw() // the second context's first frame: its second is asked
        frames.draw() // the first context's second frame
        #expect(view.owesNewTabFrame, "a frame asked for an earlier context paid for a later one")
        frames.draw()
        #expect(!view.owesNewTabFrame)
    }

    /// The page's own remembered picture (`AgentPageRedraw.rememberFrame`) is the screen it drew. Its store is the
    /// app's one (`AgentPaneNewTabFrame.shared`), which other suites of the process also change: a run in which one
    /// did so between the picture and its use proves nothing here and stops.
    @Test func anAdoptionOfAnotherScreenForgetsThePagesOwnPictureAndOneOfTheSameScreenKeepsIt() async throws {
        let (view, _, _) = try await makePage()
        let shared = AgentPaneNewTabFrame.shared
        defer { view.redraw.snapshotOverride = { nil } }
        view.redraw.snapshotOverride = { NSImage(size: Self.size) }
        shared.pageMade(view.model)
        shared.chatsAnswered(.init(chats: [], nextCursor: nil, ready: true, enabled: true, design: UUID().uuidString),
                             query: .init(text: nil, cursor: nil, limit: 50), to: view.model)
        let today = shared.generation
        let remember: @MainActor () async -> Void = {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                view.redraw.rememberFrame(of: view, appearance: .darkAqua) { done.resume() }
            }
        }

        await remember()
        guard shared.generation == today else { return }
        view.adoptNewTab(Self.hereAgain)
        #expect(view.redraw.takeRememberedFrame(size: Self.size, appearance: .darkAqua) != nil,
                "the right picture of a prepared spare was dropped at its key")

        await remember()
        guard shared.generation == today else { return }
        view.adoptNewTab(Self.there)
        #expect(view.redraw.takeRememberedFrame(size: Self.size, appearance: .darkAqua) == nil,
                "the picture of the folder before covers this folder's page")
    }

    // MARK: A move into a pane

    /// Which painted pages go into a pane by the move's cover and wait: a parked one, and one that owes its frame and
    /// comes from another place (a page view taken from a tab that no pane shows). Never the page that lies in the
    /// pane already, never one that has not painted.
    @Test func aPageThatOwesItsFrameArrivesByMoveFromAnyPlaceButItsOwnPane() async throws {
        let (view, _, frames) = try await makePage()
        let host = Pane(frame: NSRect(origin: .zero, size: Self.size))
        #expect(!view.arrivesByMove(into: host), "a page that drew its screen and lies in no parking moved in over a cover")

        let parking = PageOffscreenParking()
        parking.addSubview(view)
        #expect(view.arrivesByMove(into: host), "a parked page went into its pane with no cover")
        view.removeFromSuperview()

        view.adoptNewTab(Self.there)
        try #require(view.owesNewTabFrame)
        #expect(view.arrivesByMove(into: host), "a page taken from another tab went into its pane with the frame of the screen before")
        host.addSubview(view)
        #expect(!view.arrivesByMove(into: host), "the page a pane shows already was taken out of it for its own move")
        view.removeFromSuperview()

        frames.draw()
        frames.draw()
        try #require(!view.owesNewTabFrame)
        #expect(!view.arrivesByMove(into: host))

        let (fresh, _, _) = try await makePage(painted: false)
        parking.addSubview(fresh)
        #expect(!fresh.arrivesByMove(into: host), "a page that has not painted has its own road: the picture of its last page")
        fresh.removeFromSuperview()
    }

    @Test func aChromiumPageThatOwesItsFrameStaysOutOfItsPaneUntilItDrew() async throws {
        let (view, chromium, frames) = try await makePage(chromium: true)
        let fake = try #require(chromium)
        #expect(view.prepareNewTab(Self.there))
        try #require(view.owesNewTabFrame && frames.asked.count == 1)

        // The key comes before the frame: the page moves into a pane of the size it waited at.
        let window = makeWindow(Self.size)
        defer { window.close() }
        let host = Pane(frame: NSRect(origin: .zero, size: Self.size))
        window.contentView?.addSubview(host)
        var marks: [String] = []
        view.coverMove(in: host, size: Self.size, limit: .seconds(3)) { marks.append($0) }
        #expect(marks.contains("newTab.cover.owed"))
        host.addSubview(view)
        view.frame = host.bounds
        #expect(view.movedPageWaits, "the pane drops the tab it shows for a page that is not in it yet")
        view.layoutSubtreeIfNeeded()
        #expect(view.holdsPageAway, "the page shows in its pane's first layout with the frame of the screen before")
        #expect(view.pageContent.frame != view.topBar.pageFrame(in: view.bounds))

        // The move's own frame at the pane's size is answered, and can be the frame from before the context: it does
        // not bring the page in (the film of 2026-12-08, Cmd-T from a terminal tab: one refresh of the folder the
        // page waited in, between its picture and its own screen).
        let asked = Date().addingTimeInterval(5)
        while sizeWaits(fake) < 1, Date() < asked { try await Task.sleep(for: .milliseconds(10)) }
        try #require(sizeWaits(fake) == 1)
        let early = Date().addingTimeInterval(1)
        while view.holdsPageAway, Date() < early { try await Task.sleep(for: .milliseconds(10)) }
        #expect(view.holdsPageAway, "the move's frame at its pane's size showed a page that owes its frame: the screen before, for a refresh")
        #expect(view.owesNewTabFrame)
        #expect(frames.asked.count == 1)

        // The two frames it owes, the second asked for after the context: the move asks for its frame once more,
        // and that one brings the page back in place.
        frames.draw()
        #expect(view.holdsPageAway && sizeWaits(fake) == 1, "one frame paid: it can still be the screen before")
        frames.draw()
        try #require(!view.owesNewTabFrame)
        let deadline = Date().addingTimeInterval(5)
        while view.holdsPageAway, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sizeWaits(fake) == 2)
        #expect(!view.holdsPageAway)
        #expect(!view.movedPageWaits)
    }

    /// The daemon's pane takes a create's stand-in pane over and the page of their one tab moves between them
    /// (`keepsDrawnFrame`): a page that still owes its frame keeps showing what it drew, at the size it drew it, rather
    /// than leave the new pane to its bare ground until it drew. Its debt stays until it drew.
    @Test func aChromiumPageMovedFromItsStandInsPaneKeepsWhatItDrewWhileItOwesItsFrame() async throws {
        let (view, chromium, frames) = try await makePage(chromium: true)
        let fake = try #require(chromium)
        #expect(view.prepareNewTab(Self.there))
        try #require(view.owesNewTabFrame && frames.asked.count == 1)

        let window = makeWindow(Self.size)
        defer { window.close() }
        let host = Pane(frame: NSRect(origin: .zero, size: Self.size))
        window.contentView?.addSubview(host)
        var marks: [String] = []
        view.coverMove(in: host, size: Self.size, limit: .seconds(3), keepsDrawnFrame: true) { marks.append($0) }
        #expect(marks.contains("newTab.cover.owed"))
        host.addSubview(view)
        view.frame = host.bounds
        #expect(!view.movedPageWaits, "the page from the stand-in's pane waits out of its new pane for the frame it owes")
        view.layoutSubtreeIfNeeded()
        #expect(!view.holdsPageAway, "the new pane shows its bare ground while the page it took over owes its frame")
        #expect(sizeWaits(fake) == 0)
        #expect(view.owesNewTabFrame, "the move paid a debt the page has not drawn")
    }

    /// A stand-in's page that draws out of sight for the window's hold (`owing`: it owes the frame of the new
    /// workspace's screen), taken over by the daemon's pane, of `size`, while the hold runs.
    private func pageTakenOverDuringAHold(owing: Bool, size: NSSize) async throws -> (view: AgentPaneView, chromium: FakeChromiumPage, window: NSWindow) {
        let (view, chromium, frames) = try await makePage(chromium: true)
        let fake = try #require(chromium)
        if owing {
            #expect(view.prepareNewTab(Self.there))
            try #require(view.owesNewTabFrame && frames.asked.count == 1)
        }
        let window = makeWindow(Self.size)
        // The stand-in's pane shows it first; the window's hold has it draw out of sight.
        let standIn = Pane(frame: NSRect(origin: .zero, size: Self.size))
        window.contentView?.addSubview(standIn)
        standIn.addSubview(view)
        view.frame = standIn.bounds
        view.layoutSubtreeIfNeeded()
        try #require(view.drawUnseenForPaintHold(), "fixture: the page does not draw out of sight for the hold")

        // The daemon's pane takes the tab over while the hold runs.
        let taken = Pane(frame: NSRect(origin: .zero, size: size))
        window.contentView?.addSubview(taken)
        view.coverMove(in: taken, size: size, limit: .seconds(3), keepsDrawnFrame: true) { _ in }
        taken.addSubview(view)
        view.frame = taken.bounds
        view.layoutSubtreeIfNeeded()
        #expect(view.holdsPageAway, "the page left the place it draws in for the hold before the hold ended")
        return (view, fake, window)
    }

    /// A New Workspace key from a chat: the window's hold keeps the chat while the new workspace's page owes its frame,
    /// the page draws out of sight for the hold, and the daemon's pane takes it over from the stand-in's meanwhile. Its
    /// frame comes later than the hold's limit (a slow trust read, a loaded Mac). When the hold ends, the page shows in
    /// its pane with what it drew there, not the pane's bare ground until its frame.
    @Test func aPageTakenOverFromItsStandInDuringAHoldShowsWhatItDrewWhenTheHoldEndsBeforeItsFrame() async throws {
        let (view, fake, window) = try await pageTakenOverDuringAHold(owing: true, size: Self.size)
        defer { window.close() }
        // It drew at its pane's size out of sight (the screen before: it still owes its own).
        let asked = Date().addingTimeInterval(5)
        while sizeWaits(fake) < 1, Date() < asked { try await Task.sleep(for: .milliseconds(10)) }
        try #require(sizeWaits(fake) == 1)
        try await Task.sleep(for: .milliseconds(200))
        try #require(view.holdsPageAway, "fixture: the move's frame showed a page that owes its frame")

        // The hold's limit passes before the page drew its new screen.
        view.endDrawingUnseen()
        view.layoutSubtreeIfNeeded()
        #expect(view.owesNewTabFrame, "fixture: the page paid its frame before the hold ended")
        #expect(!view.holdsPageAway, "the hold ended and the new pane shows its bare ground until the page's frame")
        #expect(view.pageContent.frame == view.topBar.pageFrame(in: view.bounds), "the page is not in its place in the pane")
    }

    /// A run of New Workspace keys, or the group's "+": the hold ends (handed to the next key, or at its limit) before
    /// the page taken over drew anything at its new pane's size. In place it would show the tab row on blank ground,
    /// so it stays out until that frame, then shows with it (owing: without waiting for the frame of its new screen).
    @Test(arguments: [true, false])
    func aPageTakenOverDuringAHoldThatDrewNothingAtItsPanesSizeStaysOutUntilItDid(owing: Bool) async throws {
        let size = NSSize(width: 640, height: 480)
        let (view, fake, window) = try await pageTakenOverDuringAHold(owing: owing, size: size)
        defer { window.close() }
        try #require(sizeWaits(fake) <= 1)

        // The hold ends before the page's frame at its pane's size came.
        view.endDrawingUnseen()
        view.layoutSubtreeIfNeeded()
        #expect(view.holdsPageAway, "the hold ended and the page showed in its pane before it drew there: the tab row on blank ground")

        // Its frame at the pane's size brings it in.
        let deadline = Date().addingTimeInterval(5)
        while view.holdsPageAway, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sizeWaits(fake) == 1)
        #expect(!view.holdsPageAway, "the page drew at its pane's size and stayed out")
        #expect(view.pageContent.frame == view.topBar.pageFrame(in: view.bounds))
        if owing { #expect(view.owesNewTabFrame, "fixture: the page paid its frame") }
    }

    /// A page moved into a new workspace's stand-in pane while it owes its frame: the move waits, out of the window, for
    /// that frame (no kept drawn frame: the page came from where pages wait). The window's hold has it draw out of
    /// sight. It drew at its pane's size, still owing. Returns once that frame came.
    private func pageMovedIntoAStandInDuringAHold() async throws -> (view: AgentPaneView, chromium: FakeChromiumPage, frames: Frames, pane: Pane, window: NSWindow) {
        let (view, chromium, frames) = try await makePage(chromium: true)
        let fake = try #require(chromium)
        #expect(view.prepareNewTab(Self.there))
        try #require(view.owesNewTabFrame && frames.asked.count == 1)
        let window = makeWindow(Self.size)
        let standIn = Pane(frame: NSRect(origin: .zero, size: Self.size))
        window.contentView?.addSubview(standIn)
        view.coverMove(in: standIn, size: Self.size, limit: .seconds(3)) { _ in }
        standIn.addSubview(view)
        view.frame = standIn.bounds
        view.layoutSubtreeIfNeeded()
        try #require(view.holdsPageAway, "fixture: the page that owes its frame showed in the stand-in's pane")
        try #require(view.drawUnseenForPaintHold(), "fixture: the page does not draw out of sight for the window's hold")
        let asked = Date().addingTimeInterval(5)
        while sizeWaits(fake) < 1, Date() < asked { try await Task.sleep(for: .milliseconds(10)) }
        try #require(sizeWaits(fake) == 1)
        try await Task.sleep(for: .milliseconds(200)) // its frame at the pane's size came, the screen before
        try #require(view.holdsPageAway && view.owesNewTabFrame)
        return (view, fake, frames, standIn, window)
    }

    /// A run of New Workspace keys: the window's hold reaches its limit just after the page in the new workspace drew
    /// the frame it owed, while its move asks once more for a frame at its pane's size. It drew its new screen there
    /// already: it shows as the hold ends, not the pane's bare ground until that last answer (6 refreshes in a take).
    @Test func aPageThatPaidItsFrameShowsWhenTheHoldEndsBeforeItsMovesLastAnswer() async throws {
        let (view, _, frames, _, window) = try await pageMovedIntoAStandInDuringAHold()
        defer { window.close() }
        frames.draw()
        frames.draw()
        try #require(!view.owesNewTabFrame, "fixture: the page still owes its frame")

        // The hold's limit passes in the same turn: the move's last answer has not come.
        view.endDrawingUnseen()
        view.layoutSubtreeIfNeeded()
        #expect(!view.holdsPageAway, "the hold ended and the new pane shows its bare ground until the move's last answer")
        #expect(view.pageContent.frame == view.topBar.pageFrame(in: view.bounds))
    }

    /// A run of New Workspace keys: the daemon's pane takes over a stand-in whose page still waits for the frame it
    /// owes. The takeover keeps what the page drew, as any other; then the hold reaches its limit before that frame. The
    /// page shows with what it drew at its pane's size, not the pane's bare ground until its frame (11 refreshes).
    @Test func aStandInsPageTakenOverWhileItsMoveWaitsKeepsWhatItDrewWhenTheHoldEnds() async throws {
        let (view, _, _, standIn, window) = try await pageMovedIntoAStandInDuringAHold()
        defer { window.close() }

        // The daemon's pane takes the tab over while the move still waits.
        let taken = Pane(frame: NSRect(origin: .zero, size: Self.size))
        window.contentView?.addSubview(taken)
        view.coverMove(in: taken, size: Self.size, limit: .seconds(3), keepsDrawnFrame: true) { _ in }
        view.removeFromSuperview()
        standIn.removeFromSuperview()
        taken.addSubview(view)
        view.frame = taken.bounds
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200)) // its frame at the new pane's size, still the screen before
        try #require(view.holdsPageAway && view.owesNewTabFrame)

        view.endDrawingUnseen()
        view.layoutSubtreeIfNeeded()
        #expect(!view.holdsPageAway, "the hold ended and the taken-over pane shows its bare ground until the page's frame")
        #expect(view.pageContent.frame == view.topBar.pageFrame(in: view.bounds))
    }

    /// A workspace's view that has not painted: the window's hold keeps the one before it.
    private final class UnpaintedWorkspace: NSView, PaneFirstPaintGated {
        var awaitsFirstPaint: Bool { true }
        func whenFirstPainted(_ body: @escaping () -> Void) {}
    }

    /// A run of New Workspace keys under load: the page in a new workspace's stand-in pane, whose create is still in
    /// flight and which no pane took over, owes the frame of its new screen past the window hold's limit. It drew at
    /// its pane's size (the screen before). The hold's end shows it with that frame, not the pane's bare ground until
    /// its debt is paid (44 refreshes in a take: the next key's hold kept that bare workspace).
    @Test func aPageInACreatesStandInPaneShowsWhatItDrewWhenTheWindowHoldEndsWhileItOwes() async throws {
        let (view, chromium, frames) = try await makePage(chromium: true)
        let fake = try #require(chromium)
        #expect(view.prepareNewTab(Self.there))
        try #require(view.owesNewTabFrame && frames.asked.count == 1)
        let window = makeWindow(Self.size)
        defer { window.close() }
        let content = try #require(window.contentView)
        // The workspace before, kept on screen; the new one (`root`) with the stand-in's pane, clear under the hold.
        let before = NSView(frame: content.bounds)
        content.addSubview(before)
        let root = UnpaintedWorkspace(frame: content.bounds)
        content.addSubview(root)
        let standIn = Pane(frame: root.bounds)
        root.addSubview(standIn)
        view.coverMove(in: standIn, size: Self.size, limit: .seconds(3)) { _ in }
        standIn.addSubview(view)
        view.frame = standIn.bounds
        view.layoutSubtreeIfNeeded()
        try #require(view.holdsPageAway, "fixture: the page that owes its frame showed in the stand-in's pane")
        let hold = PanePaintHold(owner: "test.window-hold")
        hold.begin(outgoing: before, incoming: root, in: content, release: { $0.removeFromSuperview() })
        try #require(hold.kept === before, "fixture: the hold keeps nothing")
        let owed = OwedNewTabPages(in: root)
        try #require(owed.pages.count == 1, "fixture: the window does not wait for the page")
        owed.drawUnseen(while: hold)
        try #require(view.drawsUnseenForHold)
        let asked = Date().addingTimeInterval(5)
        while sizeWaits(fake) < 1, Date() < asked { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(200)) // its frame at the pane's size came, the screen before
        try #require(view.holdsPageAway && view.owesNewTabFrame)

        // The hold reaches its limit while the page still owes its frame.
        hold.end()
        view.layoutSubtreeIfNeeded()
        #expect(!view.holdsPageAway, "the hold ended and the new workspace's pane shows its bare ground until the page's debt is paid")
        #expect(view.pageContent.frame == view.topBar.pageFrame(in: view.bounds))
    }

    /// The daemon's pane takes a tab over and lays its page out once at a size of nothing (a pane not sized yet) before
    /// its own: the page's wait goes there and back. What the page drew at its pane's size before still counts when
    /// the hold ends; it is not left out for one more frame at the size it had all along.
    @Test func aTakeoverThroughASizeOfNothingKeepsWhatThePageDrewAtItsSize() async throws {
        let (view, fake, window) = try await pageTakenOverDuringAHold(owing: true, size: Self.size)
        defer { window.close() }
        let asked = Date().addingTimeInterval(5)
        while sizeWaits(fake) < 1, Date() < asked { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(200)) // its frame at the pane's size came, still owing
        try #require(view.holdsPageAway && view.owesNewTabFrame)
        let pane = try #require(view.superview)

        // One layout at a size of nothing, then its own.
        view.frame = NSRect(x: 0, y: 0, width: 0, height: 1)
        view.layoutSubtreeIfNeeded()
        view.frame = pane.bounds
        view.layoutSubtreeIfNeeded()

        view.endDrawingUnseen()
        view.layoutSubtreeIfNeeded()
        #expect(!view.holdsPageAway, "a layout at a size of nothing made the page wait once more: the pane's bare ground")
    }

    @Test func aChromiumPageThatDrewItsScreenShowsInItsPanesFirstLayout() async throws {
        let (view, chromium, frames) = try await makePage(chromium: true)
        let fake = try #require(chromium)
        #expect(view.prepareNewTab(Self.there))
        // The two frames it was asked for where it waited.
        frames.draw()
        frames.draw()
        try #require(!view.owesNewTabFrame)

        let window = makeWindow(Self.size)
        defer { window.close() }
        let host = Pane(frame: NSRect(origin: .zero, size: Self.size))
        window.contentView?.addSubview(host)
        var marks: [String] = []
        view.coverMove(in: host, size: Self.size, limit: .seconds(3)) { marks.append($0) }
        #expect(!marks.contains("newTab.cover.owed"))
        host.addSubview(view)
        view.frame = host.bounds
        #expect(!view.movedPageWaits, "a page that drew its screen where it waited holds its pane back at the key")
        view.layoutSubtreeIfNeeded()
        #expect(!view.holdsPageAway)
        #expect(sizeWaits(fake) == 0)
    }
}
#endif
