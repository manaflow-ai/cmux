import AppKit
public import CoreGraphics
public import CmuxNextCompat
import CmuxNextDesign
import CmuxNextWakeups
public import Darwin
import Foundation

/// The new copy's half of the make-before-break update relaunch (RFD 0082 path 1): a launch with
/// `--cmux-handoff-from <old pid>` (``UpdateBesideHandoff`` opened it). The old copy still runs and still holds the
/// single-instance claim, the Chromium profile and the control socket, so this copy starts with none of them
/// (``SingleInstanceGuard/Decision/arrive(from:)``): it connects to the daemon, restores its windows with the app hidden
/// and not activating (``holdAtLaunch()``), and says `ready` once ``UpdateHandoffRules/ready(daemonLoaded:restore:windows:)``
/// holds. On `leaving` it shows its windows and comes to front, and says `shown` once every visible pane drew (``show``); once the old copy exited it takes the claim,
/// the control socket and Chromium (``untilOldExited()``). On `abort`, or silence past ``UpdateHandoffRules/newGiveUp``,
/// it exits at once, writing nothing: the old copy relaunches plainly.
@MainActor
public final class UpdateHandoffArrival {
    /// The hand-off this launch arrived through, nil for every other launch.
    public private(set) static var current: UpdateHandoffArrival?

    public let oldPID: pid_t
    /// Whether showing brings the app to front (false for `CMUX_NEXT_NO_ACTIVATE=1`).
    private let activates: Bool
    private let notes: UpdateHandoffNotes
    private let started = ContinuousClock.now
    private var state = UpdateHandoffRules.NewState.restoring
    private var oldExited = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// Exits past ``UpdateHandoffRules/newGiveUp`` with no word from the old copy (a late tick is a no-op: the rules read the elapsed time).
    private let giveUp = DemandTimer(owner: "update-handoff.give-up")
    /// The visible panes of the restored windows, read while they come up see-through (set by the App: the pane kinds
    /// live there). Nil: nothing to wait for.
    public var paneFacts: (() -> [DrawnPane])?
    /// The windows made see-through for the wait, and the alpha each goes back to.
    private var seeThrough: [ObjectIdentifier: (NSWindow, CGFloat)] = [:]
    private var revealed = false
    private var unhiddenAt: ContinuousClock.Instant?
    /// How see-through the restored windows are while their panes draw: nearly invisible over the old copy's windows, yet
    /// on screen to the window server so they draw (a window draws only while `occlusionState` has `.visible`).
    private static let seeThroughAlpha: CGFloat = 0.02
    /// Reads the panes on each display frame while they draw (``waitForPanes(since:)``).
    private var paneFrames: FrameClient?
    /// Ends the wait at ``UpdateHandoffRules/drawnCap`` even with no frame to read the panes on.
    private let drawnCapTimer = DemandTimer(owner: "update-handoff.drawn-cap")

    /// One visible pane, for the wait in ``show()``: drawn once it shows a still of its last frame or its live content.
    public struct DrawnPane: Equatable, Sendable {
        /// How the timeout log names it (`browser <pane>`, `home`).
        public var name: String
        /// It draws the old copy's still of its last frame over its content.
        public var still: Bool
        /// Its live content drew a frame.
        public var painted: Bool
        public init(name: String, still: Bool = false, painted: Bool = false) {
            self.name = name
            self.still = still
            self.painted = painted
        }
    }

    /// Takes the single-instance claim once the old copy exited (set by `main`: ``SingleInstanceGuard/claimAfterHandoff()``).
    public var claim: (() -> Void)?
    /// Records a hand-off event as a launch mark (set by `main`: `DebugTimings.markLaunch`, once per name), so
    /// update-handoff-bench.py counts the rounds that had one: ``shownTimeoutMark``, ``stillMismatchMark`` and the
    /// browser still's (`BrowserHandoffStill.noStillMark`, `.backstopMark`).
    public var onLaunchMark: (@MainActor (String) -> Void)?
    /// The windows showed at the wait's cap (or when the old copy left) before every pane drew.
    public static let shownTimeoutMark = "handoff.shown_timeout"
    /// A pane's launch still was not its pane's size or scale, so the swap would jump.
    public static let stillMismatchMark = "handoff.still_mismatch"

    private init(oldPID: pid_t, activates: Bool) {
        self.oldPID = oldPID
        self.activates = activates
        notes = UpdateHandoffNotes(oldPID: oldPID)
    }

    /// The old copy's pid in `arguments` (`--cmux-handoff-from <pid>`), nil when this launch is not a hand-off's.
    public nonisolated static func oldPID(arguments: [String] = CommandLine.arguments) -> pid_t? {
        guard let index = arguments.firstIndex(of: UpdateHandoffRules.argument), index + 1 < arguments.count,
              let pid = pid_t(arguments[index + 1]), pid > 1, pid != getpid() else { return nil }
        return pid
    }

    /// Starts the hand-off's new half in `main`, before NSApp runs: listens for the old copy's notes and its exit.
    @discardableResult
    public static func begin(oldPID: pid_t, activates: Bool) -> UpdateHandoffArrival {
        let arrival = UpdateHandoffArrival(oldPID: oldPID, activates: activates)
        current = arrival
        arrival.notes.listen([.leaving, .abort]) { [weak arrival] note in
            arrival?.handle(note == .leaving ? .leaving : .abort)
        }
        arrival.notes.watchExit(of: oldPID) { [weak arrival] in arrival?.handle(.oldExited) }
        arrival.giveUp.schedule(after: UpdateHandoffRules.newGiveUp, reason: "handoff_give_up") { @MainActor [weak arrival] in arrival?.handle(.tick) }
        log("arrived from pid \(oldPID)")
        return arrival
    }

    /// Hides the app as AppKit finishes launching, before the first window, so every window this copy orders in
    /// (the launch window, the restored ones, the deferred ones) stays off screen until ``show``.
    public func holdAtLaunch() {
        guard state == .restoring || state == .readySent else { return }
        NSApp.hide(nil)
    }

    /// The restore ended (`WindowManager`): says `ready` when the rule holds.
    public func restoreEnded(phase: String, windows: Int) {
        let restore = UpdateHandoffRules.RestorePhase(rawValue: phase) ?? .restored
        let verdict = UpdateHandoffRules.ready(daemonLoaded: true, restore: restore, windows: windows)
        Self.log("restore ended (\(phase), \(windows) windows): \(verdict.reason)")
        if verdict.ready { handle(.ready) }
    }

    /// Returns once the old copy exited (at once for a launch that is no hand-off's, or once it did): the claim's
    /// holders (Chromium's profile, the control socket) wait on it.
    public static func untilOldExited() async {
        guard let arrival = current, !arrival.oldExited else { return }
        await withCheckedContinuation { arrival.waiters.append($0) }
    }

    private func handle(_ event: UpdateHandoffRules.NewEvent) {
        let elapsed = ContinuousClock.now - started
        let (next, action) = UpdateHandoffRules.newNext(state, event, elapsed: elapsed)
        state = next
        switch action {
        case .wait:
            return
        case .postReady:
            Self.log("ready after \(UpdateHandoffRules.milliseconds(elapsed)) ms")
            notes.post(.ready)
        case .show:
            show()
        case .claim:
            ownTheApp()
        case .showAndClaim:
            show()
            ownTheApp()
        case let .exit(reason):
            Self.log("exiting (\(reason)); the old copy relaunches")
            Self.exitAfterLog()  // writes nothing else: the old copy stays the app, or its plain relaunch opens a fresh one
        }
    }

    /// Unhides the windows see-through over the old copy's and brings the app to front. Their panes draw (a window
    /// draws only while it is on screen: `WindowDrawPolicy`), and once every visible pane drew a frame, live or the
    /// old copy's saved still (``UpdateHandoffRules/drawn(_:elapsed:)``, at most ``UpdateHandoffRules/drawnCap``),
    /// they turn opaque and `shown` goes out: the old windows leave only after the new ones drew (RFD 0082, make
    /// before break means the frame, not only the window).
    private func show() {
        giveUp.cancel()
        let app = NSApp as NSApplication
        (app as? any ActivationRefusing)?.refusesActivation = false
        app.setActivationPolicy(.regular)
        // The old copy's windows stay on screen under these until every pane drew; once it exited nothing is under them.
        let behind = !oldExited && state == .shown
        if behind {
            for window in app.windows where window.alphaValue > Self.seeThroughAlpha {
                seeThrough[ObjectIdentifier(window)] = (window, window.alphaValue)
                window.alphaValue = Self.seeThroughAlpha
            }
        }
        app.unhide(nil)
        // The old copy is still frontmost: a cooperative activate() would leave it there.
        if activates { app.activate(ignoringOtherApps: true) }
        app.windows.filter(\.isVisible).forEach { $0.displayIfNeeded() }
        let unhidden = ContinuousClock.now
        unhiddenAt = unhidden
        Self.log("unhidden after \(UpdateHandoffRules.milliseconds(unhidden - started)) ms\(behind ? "; waiting for every pane's first frame" : "")")
        guard behind else { return reveal(.show, since: unhidden) }
        waitForPanes(since: unhidden)
    }

    /// Panes whose launch still was checked against the pane's size (once each).
    private var checkedStills: Set<String> = []
    /// Browser pages whose still was asked for (once each; `BrowserHandoffStill.draws`).
    public var askedStills: Set<String> = []

    /// Whether `pane` shows its launch still (`sizes`: the pane area's and the still's point sizes, nil when none). A
    /// still of another size than its pane would jump at the swap (cmux#57419): logged once a pane, `still size mismatch`.
    public func launchStill(_ pane: String, sizes: [CGSize]?, scale: CGFloat) -> Bool {
        guard let sizes else { return false }
        guard sizes.count == 2, checkedStills.insert(pane).inserted else { return true }
        let (area, still) = (sizes[0], sizes[1]), s = Int(scale)
        if abs(area.width - still.width) > 2 || abs(area.height - still.height) > 2 {
            Self.log("still size mismatch \(pane) still=\(Int(still.width))x\(Int(still.height))@\(s) pane=\(Int(area.width))x\(Int(area.height))@\(s)")
            onLaunchMark?(Self.stillMismatchMark)
        }
        return true
    }

    /// Reads ``paneFacts`` on each display frame until ``UpdateHandoffRules/drawn(_:elapsed:)`` shows, and once more at
    /// its cap: a pane's first frame (its page's, or a still of it) is a frame of its window, so no frame, no change.
    private func waitForPanes(since unhidden: ContinuousClock.Instant) {
        let client = FrameClient(owner: "update-handoff.panes", isAnimation: false, on: .app) { [weak self] _ in
            self?.readPanes(since: unhidden) ?? false
        }
        paneFrames = client
        client.activate()
        drawnCapTimer.schedule(after: UpdateHandoffRules.drawnCap, reason: "update hand-off pane wait cap") { @MainActor [weak self] in
            _ = self?.readPanes(since: unhidden)
        }
    }

    /// One read of the panes; false once the wait ended.
    private func readPanes(since unhidden: ContinuousClock.Instant) -> Bool {
        guard !revealed else { return false }
        let facts = (paneFacts?() ?? []).map { UpdateHandoffRules.PaneFact(name: $0.name, still: $0.still, painted: $0.painted) }
        let verdict = UpdateHandoffRules.drawn(facts, elapsed: ContinuousClock.now - unhidden)
        if verdict == .wait { return true }
        reveal(verdict, since: unhidden)
        return false
    }

    /// The windows turn opaque, draw, and `shown` tells the old copy to leave.
    private func reveal(_ verdict: UpdateHandoffRules.Drawn, since unhidden: ContinuousClock.Instant) {
        guard !revealed else { return }
        revealed = true
        for (window, alpha) in seeThrough.values { window.alphaValue = alpha }
        seeThrough = [:]
        let app = NSApp as NSApplication
        app.windows.filter(\.isVisible).forEach { $0.displayIfNeeded() }
        paneFrames?.deactivate()
        paneFrames = nil
        drawnCapTimer.cancel()
        let ms = UpdateHandoffRules.milliseconds(ContinuousClock.now - unhidden)
        if case let .showOnTimeout(pending) = verdict {
            Self.log("shown on timeout (\(pending.joined(separator: ", "))) after \(ms) ms")
            onLaunchMark?(Self.shownTimeoutMark)
        } else {
            Self.log("shown after \(UpdateHandoffRules.milliseconds(ContinuousClock.now - started)) ms (every pane drew \(ms) ms after unhide)")
        }
        // The old copy leaves on `shown`: it goes once this pass committed the opaque frame, never before it.
        AfterFrameCommit().run { [notes] in notes.post(.shown) }
    }

    /// The old copy exited: take the claim, then let what waited on it (Chromium, the control socket) start.
    private func ownTheApp() {
        giveUp.cancel()
        guard !oldExited else { return }
        oldExited = true
        notes.stop()
        // The old windows are gone: nothing is left to keep in front while a pane still draws.
        if let unhiddenAt, !revealed { reveal(.showOnTimeout(["old_exited"]), since: unhiddenAt) }
        claim?()
        Self.log("the old copy exited after \(UpdateHandoffRules.milliseconds(ContinuousClock.now - started)) ms; this copy owns the app")
        let waiting = waiters
        waiters = []
        waiting.forEach { $0.resume() }
    }

    /// The app's one writer for standard error (``OutputLines``), set by `main` once its environment exists; the lines
    /// logged before it (``begin(oldPID:activates:)``'s) wait here and go to it first, in order.
    public static var output: OutputLines? {
        didSet {
            guard let output else { return }
            early.forEach(output.write)
            early = []
        }
    }
    private static var early: [String] = []

    /// One hand-off line for the app's log, off the main thread (``output``).
    public static func log(_ line: String) {
        let line = "update hand-off: \(line)"
        if let output { output.write(line) } else { early.append(line) }
    }

    /// Ends this copy once its last line is written, at most ``exitLineWait`` later (a reader that stopped never holds it).
    private static func exitAfterLog() {
        guard let output else { _exit(0) }
        exitTimer.schedule(after: exitLineWait, reason: "handoff_exit") { _exit(0) }
        // task-owner: the exit's one wait for its last line, bounded by exitTimer; the process ends with it.
        Task.detached { await output.settled(); _exit(0) }
    }
    private static let exitTimer = DemandTimer(owner: "update-handoff.exit")
    /// How long the exit waits for its line.
    private static let exitLineWait: Duration = .milliseconds(250)
}
