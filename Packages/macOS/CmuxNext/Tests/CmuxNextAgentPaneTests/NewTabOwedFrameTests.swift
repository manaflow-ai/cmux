#if DEBUG
import AppKit
import CmuxNextCompat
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

    /// Cmd-D from a chat in the same folder only adds `startAs`: the folder did not change, so `afterTrustRead`
    /// is skipped, the debt pays in 1 frame instead of 2, and the spare's remembered cover picture stays intact.
    /// Recycling that split page back to a generic spare (`startAs == nil`) still skips `afterTrustRead` (same
    /// folder) and pays in 1 frame, but drops the split's remembered picture.
    @Test func aSplitStartAsInSameFolderSkipsTrustReadPaysInOneFrameAndKeepsCover() async throws {
        let (view, _, frames) = try await makePage()
        let shared = AgentPaneNewTabFrame.shared
        defer { view.redraw.snapshotOverride = { nil } }
        view.redraw.snapshotOverride = { NSImage(size: Self.size) }
        shared.pageMade(view.model)
        if !shared.shows(view.model).0 {
            shared.chatsAnswered(.init(chats: [], nextCursor: nil, ready: true, enabled: true, design: UUID().uuidString),
                                 query: .init(text: nil, cursor: nil, limit: 50), to: view.model)
        }
        let today = shared.generation
        var trustReads = 0
        view.model.newTabOwedFrame.trustRead = { done in
            trustReads += 1
            done()
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            view.redraw.rememberFrame(of: view, appearance: .darkAqua) { done.resume() }
        }

        var split = Self.here
        split.inputToken = "cmd-d-token"
        split.startAs = AgentChatStartPick(harness: "codex", model: "gpt-5.4", place: .local)
        view.adoptNewTab(split)

        #expect(view.owesNewTabFrame)
        #expect(trustReads == 0, "same-folder Cmd-D must not wait on afterTrustRead")
        #expect(frames.asked.count == 1)
        frames.draw()
        #expect(!view.owesNewTabFrame, "same-folder Cmd-D must pay in one frame, not two")
        #expect(frames.asked.isEmpty)
        if shared.generation == today {
            #expect(view.redraw.takeRememberedFrame(size: Self.size, appearance: .darkAqua) != nil,
                    "same-folder Cmd-D must keep the spare's remembered cover picture")
        }

        // Recycling back to a generic spare (startAs -> nil) in the same folder skips trustRead and pays in 1 frame,
        // but drops the split page's remembered picture.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            view.redraw.rememberFrame(of: view, appearance: .darkAqua) { done.resume() }
        }
        view.adoptNewTab(Self.here)
        #expect(view.owesNewTabFrame)
        #expect(trustReads == 0)
        #expect(frames.asked.count == 1)
        frames.draw()
        #expect(!view.owesNewTabFrame)
        if shared.generation == today {
            #expect(view.redraw.takeRememberedFrame(size: Self.size, appearance: .darkAqua) == nil,
                    "clearing startAs must drop the split's remembered cover picture")
        }
    }

    /// A spare prepared for folder B whose trust read has not finished yet must keep waiting on trust read
    /// if Cmd-D adopts folder B with `startAs` before the read completes.
    @Test func aSplitStartAsPreservesAnUnfinishedTrustReadWait() async throws {
        let (view, _, frames) = try await makePage()
        var pendingTrust: [() -> Void] = []
        view.model.newTabOwedFrame.trustRead = { pendingTrust.append($0) }

        #expect(view.prepareNewTab(Self.there))
        try #require(view.owesNewTabFrame && pendingTrust.count == 1 && frames.asked.count == 1)

        var split = Self.there
        split.inputToken = "cmd-d-pending-trust"
        split.startAs = AgentChatStartPick(harness: "codex", model: "gpt-5.4", place: .local)
        view.adoptNewTab(split)
        try #require(view.owesNewTabFrame && pendingTrust.count == 2 && frames.asked.count == 2)

        // First frames for both contexts arrive while trust read is still pending: debt must stay owed.
        frames.draw()
        frames.draw()
        #expect(view.owesNewTabFrame, "same-folder Cmd-D must not drop an unfinished folder trust read")
        #expect(frames.asked.isEmpty)

        // Stale trust callback from prepareNewTab does not pay for the newer serial; current trust read asks final frame.
        pendingTrust.removeFirst()()
        frames.draw() // stale serial's second frame
        #expect(view.owesNewTabFrame)
        pendingTrust.removeFirst()()
        #expect(frames.asked.count == 1)
        frames.draw()
        #expect(!view.owesNewTabFrame)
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

    /// The recording of 2027-01-01: Cmd-N showed the composer, the daemon's tab took the stand-in's place 0.3 s later,
    /// and the composer went for 1.6 s. The page still waited for its folder's trust read, so the daemon's pane held it
    /// out. A page the person sees moves to that pane as it is; one in no window keeps its debt and its cover.
    @Test func aShownPageThatOwesItsFrameStaysShownWhenTheDaemonsTabTakesItsPlace() async throws {
        let (view, _, _) = try await makePage(chromium: true)
        view.shownPushes.isHidden = { _ in false } // the test window is never in sight by itself
        view.model.newTabOwedFrame.trustRead = { _ in } // a busy daemon: the read has not answered
        let daemons = Pane(frame: NSRect(origin: .zero, size: Self.size))
        view.adoptNewTab(Self.there)
        try #require(view.owesNewTabFrame)
        AgentPaneNewTabOwedFrame.shownTabTookDaemonID(view)
        #expect(view.owesNewTabFrame, "a page in no window lost its debt: its pane shows the screen before")

        let window = makeWindow(Self.size)
        defer { window.close() }
        let standIn = Pane(frame: NSRect(origin: .zero, size: Self.size))
        window.contentView?.addSubview(standIn)
        window.contentView?.addSubview(daemons)
        standIn.addSubview(view)
        view.layoutSubtreeIfNeeded()
        try #require(!view.holdsPageAway)
        #expect(view.arrivesByMove(into: daemons), "fixture: the debt does not hold the page out of the next pane")

        standIn.isHidden = true
        AgentPaneNewTabOwedFrame.shownTabTookDaemonID(view)
        #expect(view.owesNewTabFrame, "a page in a hidden pane lost its debt")
        standIn.isHidden = false
        view.shownPushes.isHidden = { _ in true }
        AgentPaneNewTabOwedFrame.shownTabTookDaemonID(view)
        #expect(view.owesNewTabFrame, "a page in a covered window lost its debt: the window comes back with the screen before")

        view.shownPushes.isHidden = { _ in false }
        let deadline = try #require(view.model.newTabOwedFrame.deadline)
        #expect(deadline.isScheduled)
        AgentPaneNewTabOwedFrame.shownTabTookDaemonID(view)
        #expect(!view.owesNewTabFrame)
        #expect(!deadline.isScheduled, "the paid debt's deadline still wakes the app")
        #expect(!view.arrivesByMove(into: daemons), "the daemon's pane takes the composer off the screen until the page's read answers")
        daemons.addSubview(view)
        view.layoutSubtreeIfNeeded()
        #expect(!view.holdsPageAway && !view.movedPageWaits)
    }

    /// A `cd` or a folder pick moves no focus and no layout: the prepare of the next workspace's page hears of it here.
    @Test func thePreparerTellsOnceWhenTheFolderItReadChanges() async throws {
        let (view, _, _) = try await makePage(chromium: true)
        var preparer = AgentPaneNewTabPreparer()
        let told = Told()
        view.model.pickedFolder = "/work/one"
        let read = { view.model.pickedFolder }
        #expect(preparer.folder(read, changed: { told.count += 1 }) == "/work/one")
        #expect(preparer.folder(read, changed: { told.count += 1 }) == "/work/one")
        view.model.pickedFolder = "/work/two"
        let deadline = Date().addingTimeInterval(5)
        while told.count == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(told.count == 1, "each read left its own registration behind")
        #expect(preparer.folder(read, changed: {}) == "/work/two")
    }

    @MainActor private final class Told { var count = 0 }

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
