import AppKit
import CmuxNextDesign
public import Darwin
import Foundation

/// The new copy's half of the make-before-break update relaunch (RFD 0082 path 1): a launch with
/// `--cmux-handoff-from <old pid>` (``UpdateBesideHandoff`` opened it). The old copy still runs and still holds the
/// single-instance claim, the Chromium profile and the control socket, so this copy starts with none of them
/// (``SingleInstanceGuard/Decision/arrive(from:)``): it connects to the daemon, restores its windows with the app hidden
/// and not activating (``holdAtLaunch()``), and says `ready` once ``UpdateHandoffRules/ready(daemonLoaded:restore:windows:)``
/// holds. On `leaving` it shows its windows and comes to front (``show``); once the old copy exited it takes the claim,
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
    private var giveUp: DispatchWorkItem?
    /// Takes the single-instance claim once the old copy exited (set by `main`: ``SingleInstanceGuard/claimAfterHandoff()``).
    public var claim: (() -> Void)?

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
        let item = DispatchWorkItem { [weak arrival] in MainActor.assumeIsolated { arrival?.handle(.tick) } }
        arrival.giveUp = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(UpdateHandoffRules.milliseconds(UpdateHandoffRules.newGiveUp))), execute: item)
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
            _exit(0)  // writes nothing: the old copy stays the app, or its plain relaunch opens a fresh one
        }
    }

    /// Unhides the windows, restored behind the old copy's, and brings the app to front; `shown` goes out two frames later,
    /// once they drew.
    private func show() {
        giveUp?.cancel()
        let app = NSApp as NSApplication
        (app as? any ActivationRefusing)?.refusesActivation = false
        app.setActivationPolicy(.regular)
        app.unhide(nil)
        // The old copy is still frontmost: a cooperative activate() would leave it there.
        if activates { app.activate(ignoringOtherApps: true) }
        app.windows.filter(\.isVisible).forEach { $0.displayIfNeeded() }
        Self.log("shown after \(UpdateHandoffRules.milliseconds(ContinuousClock.now - started)) ms")
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(34)) { [notes] in notes.post(.shown) }
    }

    /// The old copy exited: take the claim, then let what waited on it (Chromium, the control socket) start.
    private func ownTheApp() {
        giveUp?.cancel()
        guard !oldExited else { return }
        oldExited = true
        notes.stop()
        claim?()
        Self.log("the old copy exited after \(UpdateHandoffRules.milliseconds(ContinuousClock.now - started)) ms; this copy owns the app")
        let waiting = waiters
        waiters = []
        waiting.forEach { $0.resume() }
    }

    private static func log(_ line: String) {
        FileHandle.standardError.write(Data("update hand-off: \(line)\n".utf8))
    }
}
