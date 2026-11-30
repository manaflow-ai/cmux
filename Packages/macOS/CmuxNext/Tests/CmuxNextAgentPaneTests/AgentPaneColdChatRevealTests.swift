import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane
#if DEBUG
@testable import CmuxNextWakeups
#endif

/// Leo 2026-10-14, as the Claude app switches chats: a chat the pane has not drawn yet holds its
/// page background for a beat with no busy mark popping up, then its page fades in (quick but
/// seen); a New Tab page and a chat already drawn show at once.
@Suite(.serialized, .closesItsWindows)
@MainActor
struct AgentPaneColdChatRevealTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static func pane(newTab: AgentPaneNewTab? = nil) throws -> (AgentPaneView, NSWindow) {
        _ = NSApplication.shared
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), newTab: newTab),
                                              source: .bundled(URL(filePath: "/dev/null"))))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        window.contentView = view
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        return (view, window)
    }

    /// Whether the busy mark draws: in the loading view and not hidden.
    private static func markShows(_ view: AgentPaneView) -> Bool {
        let mark = view.loadingView.indicator
        return mark.superview != nil && !mark.isHidden
    }

    /// How long a wait here may take before it reports. Not a timing these tests check: each wait
    /// ends on its condition, and in the full parallel CmuxNextAppTests run a starved main actor
    /// (tests there report 100 to 500 s) held a 120 ms fade's completion past the 2 s this was.
    /// It only keeps a condition that never comes from holding the run.
    private static let hangBound: Duration = .seconds(60)

    private static func settle(until done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + hangBound
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// Waits for the loading state to leave the pane: the fade's own completion
    /// (``AgentPaneLoadingView/whenRevealed(_:)``), or at once when it shows in one frame. False
    /// when it has not left by ``hangBound``.
    private static func revealed(_ view: AgentPaneView) async -> Bool {
        let once = Once()
        return await withCheckedContinuation { continuation in
            once.continuation = continuation
            // Armed before the reveal can answer, so its answer cancels it; it stops either way.
            once.deadline = Task { @MainActor in
                try? await Task.sleep(for: hangBound)
                once.finish(false)
            }
            view.loadingView.whenRevealed { once.finish(true) }
        }
    }

    /// One answer for `revealed`: the reveal or the bound, whichever comes first; the other does nothing.
    @MainActor private final class Once {
        var continuation: CheckedContinuation<Bool, Never>?
        var deadline: Task<Void, Never>?

        func finish(_ value: Bool) {
            guard let continuation else { return }
            self.continuation = nil
            deadline?.cancel()
            continuation.resume(returning: value)
        }
    }

    @Test func aColdChatLoadingCoverHasNoTranscriptSkeleton() throws {
        let (view, window) = try Self.pane()
        defer { window.close() }

        // The loading cover is deliberately just the pane background and its delayed busy mark.
        // Transcript-shaped bars are a skeleton and must never return to the chat-open path.
        // The sight probe (``AgentPaneVisibilityProbe``) has no size and draws nothing.
        #expect(view.loadingView.subviews.allSatisfy { $0 === view.loadingView.indicator || $0 is AgentPaneVisibilityProbe },
                "a cold chat loading cover drew a transcript skeleton")
    }

    @Test func aColdChatHoldsItsBackgroundWithoutAMarkThenFadesIn() async throws {
        let (view, window) = try Self.pane()
        defer { window.close() }
        #expect(view.showsLoadingState, "a chat that has not drawn showed its page's unpainted frames")
        #expect(!Self.markShows(view), "the busy mark popped up the moment the chat was opened")

        view.model.markPainted()
        #expect(view.pageContent.alphaValue == 1, "the page stayed clear under its loading state")
        if Motion.canAnimate(in: view), Motion.home.duration(.fadeIn) > 0 {
            #expect(view.loadingView.superview != nil, "the chat's page replaced its loading state in one frame, with no fade")
        }
        #expect(await Self.revealed(view))
        #expect(view.loadingView.superview == nil, "the fade never ended")
    }

    @Test func aSlowChatShowsTheMarkAfterABeat() async throws {
        let (view, window) = try Self.pane()
        defer { window.close() }
        try await Self.settle { Self.markShows(view) }
        #expect(Self.markShows(view), "a chat still loading after the beat showed no busy mark")
        view.model.markPainted()
        #expect(!Self.markShows(view), "the busy mark stayed while the page faded in")
    }

    #if DEBUG
    /// G (BrowserPaneMotionPointerAreasTests, feat tip 2026-11-12): a New Tab page keeps its loading cover hidden
    /// (AgentTabStore.makeView), and the cover's delay still ran: 0.8 s after each such page was made, a timer woke
    /// the main thread and put the busy mark in a cover nobody sees, and AppKit invalidates a view's cursor rects at
    /// each `addSubview` (3 hidden covers did it inside one key resize, display step cff05190268c). A hidden cover
    /// has no mark and no delay; shown, its delay starts.
    @Test func aHiddenCoverHasNoMarkAndNoDelay() async throws {
        let (view, window) = try Self.pane(newTab: AgentPaneNewTab(kind: .agent))
        defer { window.close() }
        view.loadingView.paintCheckInterval = Self.hangBound * 2 // the give-up never ends the cover in this test
        view.showsLoadingState = false // as AgentTabStore.makeView does for a New Tab page
        #expect(view.loadingView.superview != nil && view.loadingView.isHidden, "fixture: the cover is in the pane, hidden")
        #expect(!view.loadingView.markIsPending, "a hidden cover's mark delay still runs: it will wake the main thread for a mark nobody sees")
        // Past the delay in real time, as the app's timer runs: one-sided, a slow host only waits longer.
        try await Task.sleep(for: AgentPaneLoadingView.markDelay + .milliseconds(200))
        #expect(view.loadingView.indicator.superview == nil, "a hidden cover got a busy mark after the delay")

        view.showsLoadingState = true
        #expect(view.loadingView.markIsPending, "a cover that shows again never gets its busy mark")
        try await Self.settle { Self.markShows(view) }
        #expect(Self.markShows(view), "a cover shown after it was hidden showed no busy mark after the beat")
    }

    /// A picture comes to stand under a chat whose mark already shows (``AgentPaneView/standOverPicture()``): the
    /// mark leaves with the cover, and no delay is left to put one back.
    @Test func aCoverThatHidesTakesItsMarkOut() async throws {
        let (view, window) = try Self.pane()
        defer { window.close() }
        view.loadingView.paintCheckInterval = Self.hangBound * 2 // the give-up never ends the cover in this test
        try await Self.settle { Self.markShows(view) }
        try #require(Self.markShows(view), "fixture: the chat's mark never showed")
        view.standOverPicture()
        #expect(view.loadingView.isHidden, "fixture: the cover is hidden over the picture")
        #expect(view.loadingView.indicator.superview == nil, "a cover hidden over a picture kept its busy mark")
        #expect(!view.loadingView.markIsPending, "a cover hidden over a picture kept a mark delay")

        view.pictureBelowWent()
        #expect(!Self.markShows(view), "the busy mark popped up the moment the picture went")
        try await Self.settle { Self.markShows(view) }
        #expect(Self.markShows(view), "a chat still loading after its picture went showed no busy mark after the beat")
    }
    #endif

    /// The mark's timer claims its fire off the main thread and then hops to the main actor. A cover that hid in
    /// between (``AgentPaneView/standOverPicture()``) gets no mark from that fire, and neither does the cover when
    /// it shows again: its own new delay puts the mark in.
    @Test func aDelayThatEndedBeforeItsCoverHidPutsNoMarkIn() throws {
        let (view, window) = try Self.pane()
        defer { window.close() }
        let claimed = view.loadingView.markTurn // the delay the pane started with its cover
        view.standOverPicture()
        view.loadingView.markDelayEnded(claimed)
        #expect(view.loadingView.indicator.superview == nil, "a fire claimed before the cover hid put a busy mark in the hidden cover")

        view.pictureBelowWent()
        view.loadingView.markDelayEnded(claimed)
        #expect(!Self.markShows(view), "a fire claimed before the cover hid put the busy mark in the moment the cover showed again")
        view.loadingView.markDelayEnded(view.loadingView.markTurn)
        #expect(Self.markShows(view), "the cover's own delay ended and no busy mark showed")
    }

    /// cx-txnr: after a relaunch a page that never reported its first paint (WebKit holds an
    /// occluded window's animation frames) kept the pane on its loading state, a spinner over a
    /// clear page, for good. Seen unpainted at two checks in a row, the page counts as painted.
    @Test func aPageThatNeverPaintsDropsItsLoadingStateAtTheDeadline() async throws {
        let (view, window) = try Self.pane()
        defer { window.close() }
        view.loadingView.paintCheckInterval = .milliseconds(100)
        #expect(view.showsLoadingState)
        #expect(await Self.revealed(view))
        #expect(view.loadingView.superview == nil, "a page that never painted kept its loading state")
        #expect(view.pageContent.alphaValue == 1, "the page stayed clear after the loading state gave up")
        #expect(view.model.hasPainted, "the pane still waits on a paint it gave up on")
    }

    /// Leo 2026-10-22: "the initial load is kinda slow it like flickers the initial thing/paints
    /// and renders it... and then it just goes to black screen for a while". A page that answered
    /// the handshake is not the stuck page this give-up is for: it is waiting on its own chat and
    /// reports its first paint by `CHAT_DRAW_HOLD_MS` either way. Revealing it at the silent bound
    /// showed that black screen, so it keeps its loading state past that bound.
    ///
    /// `aHandshakedPageStillShowsAsItIsAtItsOwnBound` is the canary for this one: both drive the
    /// same timer, so a host where no check ran at all fails there rather than passing here.
    @Test func aHandshakedPageKeepsItsLoadingStatePastTheSilentBound() async throws {
        let (view, window) = try Self.pane()
        defer { window.close() }
        view.model.hasHandshake = true
        let tick = Duration.milliseconds(120)
        view.loadingView.paintCheckInterval = tick
        // Past the silent bound with a check to spare, short of the handshaked page's own bound.
        try await Task.sleep(for: tick * 3)
        #expect(view.loadingView.superview != nil,
                "the pane revealed a page that was still inside its own first-paint budget")
        #expect(!view.model.hasPainted)
    }

    /// The longer bound is still a bound: a page that answers the handshake and then hangs shows
    /// as it is too, rather than holding a spinner for good.
    @Test func aHandshakedPageStillShowsAsItIsAtItsOwnBound() async throws {
        let (view, window) = try Self.pane()
        defer { window.close() }
        view.model.hasHandshake = true
        view.loadingView.paintCheckInterval = .milliseconds(60)
        #expect(await Self.revealed(view))
        #expect(view.loadingView.superview == nil, "a handshaked page that never painted waited for good")
        #expect(view.model.hasPainted)
    }

    /// A pane out of sight (a New Tab spare parked outside the window's content) keeps its
    /// loading state: its clock runs only while it is seen.
    @Test func aPaneOutOfSightKeepsItsLoadingState() async throws {
        let (view, window) = try Self.pane()
        defer { window.close() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = content
        view.frame = NSRect(x: 10_000, y: 10_000, width: 400, height: 300)
        content.addSubview(view)
        view.loadingView.paintCheckInterval = .milliseconds(50)
        try await Task.sleep(for: .milliseconds(400))
        #expect(view.loadingView.superview != nil, "a pane nobody could see gave up on its page")
        #expect(!view.model.hasPainted)
    }

    /// The paint checks' deadline fires so far (the wakeups the idle bench's ledger names `agentPane.paintCheck`).
    private static func paintChecks() -> UInt64 {
        WakeupLedger.shared.snapshot().filter { $0.owner == "agentPane.paintCheck" }.reduce(0) { $0 + $1.count }
    }

    /// App idle, cmux20-bench 2026-11-29: the app at 3.41/s against a 1.0/s budget, 0.49/s of it
    /// `agentPane.paintCheck` deadlines. Out of sight the give-up looked again every interval, for as
    /// long as the pane stayed unseen: two unpainted chats behind the window woke the app every 2 s.
    /// Out of sight it now arms no timer; coming into sight (moved into the window's content, shown
    /// again) starts the checks, and the page shows as it is at its bound as before.
    @Test func aPaneOutOfSightWaitsWithNoTimerAndChecksOnceSeen() async throws {
        let (view, window) = try Self.pane()
        defer { window.close() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = content
        let parking = NSView(frame: NSRect(x: 10_000, y: 10_000, width: 400, height: 300))
        content.addSubview(parking)
        view.frame = parking.bounds
        parking.addSubview(view)
        view.loadingView.paintCheckInterval = .milliseconds(50)
        try await Task.sleep(for: .milliseconds(200))
        let before = Self.paintChecks()
        try await Task.sleep(for: .milliseconds(400))
        let unseen = Self.paintChecks() - before
        print("paint-check out of sight: \(unseen) checks in 400 ms, pending \(view.loadingView.paintCheckIsPending)")
        #expect(unseen == 0, "a pane nobody sees checked \(unseen) times in 400 ms: a wakeup every interval")
        #expect(!view.loadingView.paintCheckIsPending)
        #expect(view.loadingView.awaitsGiveUp)

        content.addSubview(view) // a pane takes it: into the window's content
        view.frame = content.bounds
        #expect(await Self.revealed(view), "a pane that came into sight never showed its page")
        #expect(view.model.hasPainted)
    }

    /// The same for a pane hidden in its window (a tab another tab took, a workspace switched away).
    @Test func aHiddenPaneWaitsWithNoTimerAndChecksOnceShown() async throws {
        let (view, window) = try Self.pane()
        defer { window.close() }
        view.loadingView.paintCheckInterval = .milliseconds(50)
        view.isHidden = true
        try await Task.sleep(for: .milliseconds(200))
        let before = Self.paintChecks()
        try await Task.sleep(for: .milliseconds(400))
        let hidden = Self.paintChecks() - before
        print("paint-check hidden: \(hidden) checks in 400 ms, pending \(view.loadingView.paintCheckIsPending)")
        #expect(hidden == 0, "a hidden pane checked \(hidden) times in 400 ms: a wakeup every interval")
        view.isHidden = false
        #expect(await Self.revealed(view), "a pane shown again never showed its page")
    }

    @Test func aNewTabPageShowsInOneFrame() throws {
        let (view, window) = try Self.pane(newTab: AgentPaneNewTab(kind: .agent))
        defer { window.close() }
        view.model.markPainted()
        #expect(view.loadingView.superview == nil, "a New Tab page faded in")
        #expect(view.pageContent.alphaValue == 1)
    }

    #if DEBUG
    /// A chat opened on the warm New Tab spare (a subagent's pane, #36226) shows its cover from the
    /// adoption's first sampled frame to the page: never the spare's hidden cover first. The spare
    /// drew without its loading state (AgentTabStore.makeView); adopting it bound the open's trace
    /// with that cover still hidden, so the first frame read `image` and then `cover`, a flash in
    /// every adopted open of the chat-open bench (5 of 5), where the before had none.
    @Test func anAdoptedSpareShowsItsCoverFromItsFirstFrame() throws {
        let (view, window) = try Self.pane(newTab: AgentPaneNewTab(kind: .agent))
        defer { window.close() }
        view.showsLoadingState = false
        view.model.hasHandshake = true
        let trace = ChatOpenTrace.shared
        #expect(trace.begin())
        #expect(view.adoptSession("chat-a"))
        let surfaces = trace.finish(timedOut: false)?.frames.map(\.1) ?? []
        #expect(surfaces.first == .cover, "the adopted pane's first frame was \(surfaces), not its cover")
        #expect(!surfaces.contains(.image), "the adopted pane showed the spare's hidden cover before its own")
    }
    #endif

    /// A chat the page drew from a kept tail is on screen in the frame the open landed on
    /// (tailCache.ts), so it shows as a New Tab page does: in one frame, with no fade over rows
    /// already drawn. "Instant if cached" (Leo 2026-10-20).
    ///
    /// The decision is what these read (`leftFading`), not what was drawn of it: with motion off —
    /// Reduce Motion, which the CI VMs have on, or a window with no screen — the animation runs its
    /// completion at once, so a fade and no fade both end in one frame. Asserting on the frame
    /// passed with the fix reverted on a headless mini, which is how this file's own gap was found.
    @Test func aChatDrawnFromAKeptTailShowsInOneFrame() async throws {
        let (view, window) = try Self.pane()
        defer { window.close() }
        #expect(view.showsLoadingState)
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted",
                                                                 "params": ["drewKeptTail": true]]))
        #expect(view.loadingView.leftFading == false, "a chat already on screen was faded in over itself")
        // Where a fade can be seen, the frame says it too. Not the page's alpha: `leave` clears that
        // for a page it is not hidden over, fading or not, so an alpha of 1 here proves nothing.
        if Motion.canAnimate(in: view), Motion.home.duration(.fadeIn) > 0 {
            #expect(view.loadingView.superview == nil, "the chat's page faded in over rows already drawn")
        }
    }

    /// hq#9655 stage 1: the hold ends on "snapshot drawn", not on a timer. A `pane.painted` that
    /// says its frame was the chat's settled view ends the loading state in that turn, in one step,
    /// and disarms the give-up checks (``AgentPaneLoadingView/silentChecks``,
    /// ``AgentPaneLoadingView/aliveChecks``), which stay only for a page that never reports.
    @Test func aSettledPaintEndsTheHoldAtOnceAndCancelsTheGiveUp() async throws {
        let (view, window) = try Self.pane()
        defer { window.close() }
        view.model.hasHandshake = true
        #expect(view.showsLoadingState)
        #if DEBUG || CMUX_BENCH_HOOKS
        #expect(view.loadingView.awaitsGiveUp, "the loading state never armed its give-up")
        #endif
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["settled": true]]))
        #expect(view.loadingView.leftFading == false, "the settled view was faded in instead of shown at once")
        #expect(view.loadingView.superview == nil, "the settled view did not end the hold in the same turn")
        #expect(view.pageContent.alphaValue == 1)
        #expect(view.model.pageReportedPaint, "the page's own report, not a timer, ended the hold")
        #if DEBUG || CMUX_BENCH_HOOKS
        #expect(!view.loadingView.awaitsGiveUp, "the give-up stayed armed after the settled view showed")
        #endif
    }

    /// A paint report without `settled` (an older page, a page's fallback path) keeps the hold's
    /// existing behavior: a cold chat fades in, and the give-up is disarmed by its leaving as before.
    @Test func aPaintWithoutSettledBehavesAsBefore() async throws {
        let (view, window) = try Self.pane()
        defer { window.close() }
        view.model.hasHandshake = true
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["settled": false]]))
        #expect(!view.model.paintedSettled)
        #expect(view.loadingView.leftFading == true, "a cold chat without the settled fact lost its fade")
        #expect(await Self.revealed(view))
        #expect(view.loadingView.superview == nil)
        #if DEBUG || CMUX_BENCH_HOOKS
        #expect(!view.loadingView.awaitsGiveUp)
        #endif
    }

    /// The page sends a second `pane.painted {settled: true}` when an earlier plain report (a kept
    /// tail, the page's `CHAT_DRAW_HOLD_MS` fallback) already ended the hold. By then the cover is
    /// gone: the late report must not bring it back, fade the page again, or rewrite the first frame.
    @Test func aSettledPaintAfterAPlainOneChangesNothing() async throws {
        let (view, window) = try Self.pane()
        defer { window.close() }
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["drewKeptTail": true]]))
        #expect(view.loadingView.superview == nil)
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["drewKeptTail": false, "settled": true]]))
        #expect(view.loadingView.superview == nil, "a late settled report brought the cover back")
        #expect(view.loadingView.leftFading == false, "a late settled report changed how the page showed")
        #expect(view.pageContent.alphaValue == 1)
        #expect(!view.model.paintedSettled, "a later report rewrote what the first frame was")
    }

    /// The same report without the fact is a chat read cold, which keeps the fade it had.
    @Test func aChatReadColdStillFadesIn() async throws {
        let (view, window) = try Self.pane()
        defer { window.close() }
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted"]))
        #expect(view.loadingView.leftFading == true, "a chat read cold showed in one frame, with no fade")
        #expect(await Self.revealed(view))
        #expect(view.loadingView.superview == nil, "the fade never ended")
    }

    /// A chat in a workspace the window keeps unseen until its pages painted (`WorkspaceFirstFrame`: the workspace
    /// view is alpha 0, the old workspace stays on screen) paints there. A fade it started then ran unseen, and the
    /// workspace showed mid-fade: its loading cover half over the chat (a partial first frame). Held unseen by an
    /// ancestor, as by its own pane's hold, it shows in one step.
    @Test func aChatHeldUnseenByItsWorkspaceShowsInOneStep() async throws {
        let (view, window) = try Self.pane()
        defer { window.close() }
        let workspace = NSView(frame: view.frame)
        window.contentView = workspace
        workspace.addSubview(view)
        workspace.alphaValue = 0
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted"]))
        #expect(view.loadingView.leftFading == false, "a chat held unseen faded in, and showed mid-fade when its workspace did")
    }
}
