import AppKit
import CmuxNextCompat
import Foundation

/// The old copy's half of the make-before-break update relaunch (RFD 0082 path 1). Instead of quitting and only then
/// opening the installed build, this copy opens it beside itself (`--cmux-handoff-from <pid>`, in the background) and
/// keeps its windows on screen while the new copy restores its own, held invisible. When the new copy says it is
/// ready, this copy says it is leaving; once the new copy's windows are on screen (or ``UpdateHandoffRules/shownDeadline``
/// passed), its windows leave the screen and it quits with its sessions kept, as the plain relaunch does. A new copy
/// that is not ready within ``UpdateHandoffRules/readyDeadline``, or that exits, makes this copy post `abort` and take
/// the plain relaunch (``fallBack``). The decisions are ``UpdateHandoffRules``' (Rust); this type only acts on them.
@MainActor
final class UpdateBesideHandoff {
    /// The hand-off under way, if any (one per process).
    private(set) static var current: UpdateBesideHandoff?

    private let notes = UpdateHandoffNotes(oldPID: getpid())
    private let started = ContinuousClock.now
    private var state = UpdateHandoffRules.OldState.waitingReady
    private let log: (String) -> Void
    /// The plain quit and relaunch, with the windows taken off the screen first.
    private let fallBack: () -> Void
    /// Takes the windows off the screen and quits with sessions kept (the new copy opens nothing: it is running).
    private let hideAndQuit: () -> Void
    private var deadline: DispatchWorkItem?

    private init(log: @escaping (String) -> Void, fallBack: @escaping () -> Void, hideAndQuit: @escaping () -> Void) {
        self.log = log
        self.fallBack = fallBack
        self.hideAndQuit = hideAndQuit
    }

    /// Opens `bundle` beside this copy and drives the hand-off; false when nothing could start (the caller relaunches plainly).
    static func start(bundle: URL, environment: [String: String] = ProcessInfo.processInfo.environment, log: @escaping (String) -> Void,
                      fallBack: @escaping () -> Void, hideAndQuit: @escaping () -> Void) -> Bool {
        guard current == nil else { return false }
        let handoff = UpdateBesideHandoff(log: log, fallBack: fallBack, hideAndQuit: hideAndQuit)
        current = handoff
        handoff.notes.listen([.ready, .shown]) { [weak handoff] note in
            handoff?.handle(note == .ready ? .ready : .shown)
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.arguments = [UpdateHandoffRules.argument, String(getpid())]
        // The running app's home (a CI drill's throwaway home), as the plain relaunch's `open --env` keeps it (RelaunchHome).
        var keep: [String: String] = [:]
        if !RelaunchHome.openArguments(environment: environment).isEmpty {
            for name in RelaunchHome.variables { keep[name] = environment[name] }
        }
        configuration.environment = keep
        log("relaunch beside: opening \(bundle.lastPathComponent) beside pid \(getpid())")
        #if DEBUG || CMUX_BENCH_HOOKS
        UpdateHarness.mark("handoff_open")
        #endif
        NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { app, error in
            let pid = app?.processIdentifier
            let message = error.map { String(describing: $0) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let handoff = current, handoff.state == .waitingReady || handoff.state == .waitingShown else { return }
                    guard let pid, pid > 0 else {
                        handoff.log("relaunch beside: the installed build did not open (\(message ?? "no process"))")
                        handoff.handle(.newExited)
                        return
                    }
                    handoff.log("relaunch beside: the installed build runs as pid \(pid)")
                    handoff.notes.watchExit(of: pid) { [weak handoff] in handoff?.handle(.newExited) }
                }
            }
        }
        handoff.schedule(after: UpdateHandoffRules.readyDeadline)
        return true
    }

    /// The quit after the hand-off was refused (an unsaved document, a running task the person kept): the new copy
    /// exits and this one stays, its windows back on screen.
    func quitRefused() {
        log("relaunch beside: the quit was refused; the installed build exits")
        notes.post(.abort)
        finish()
    }

    private func schedule(after delay: Duration) {
        deadline?.cancel()
        let item = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.handle(.tick) } }
        deadline = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(UpdateHandoffRules.milliseconds(delay))), execute: item)
    }

    private func handle(_ event: UpdateHandoffRules.OldEvent) {
        let elapsed = ContinuousClock.now - started
        let (next, action) = UpdateHandoffRules.oldNext(state, event, elapsed: elapsedInState)
        let previous = state
        state = next
        switch action {
        case .wait:
            return
        case .postLeaving:
            log("relaunch beside: the installed build is ready after \(UpdateHandoffRules.milliseconds(elapsed)) ms")
            #if DEBUG || CMUX_BENCH_HOOKS
            UpdateHarness.mark("handoff_ready")
            #endif
            stateEntered = ContinuousClock.now
            notes.post(.leaving)
            schedule(after: UpdateHandoffRules.shownDeadline)
        case .hideAndQuit:
            log("relaunch beside: \(event == .shown ? "the installed build is on screen" : "no word from the installed build's windows"); quitting with Keep Sessions")
            #if DEBUG || CMUX_BENCH_HOOKS
            UpdateHarness.mark("handoff_quit")
            #endif
            deadline?.cancel()
            hideAndQuit()
        case let .fallBack(reason):
            log("relaunch beside: falling back to the plain relaunch (\(reason), from \(previous.rawValue))")
            #if DEBUG || CMUX_BENCH_HOOKS
            UpdateHarness.mark("handoff_fell_back")
            #endif
            notes.post(.abort)
            finish()
            fallBack()
        }
    }

    /// When the current state began: the deadlines count from it (the ready wait from the open, the shown wait from `leaving`).
    private var stateEntered = ContinuousClock.now
    private var elapsedInState: Duration { ContinuousClock.now - stateEntered }

    private func finish() {
        deadline?.cancel()
        notes.stop()
        if Self.current === self { Self.current = nil }
    }
}
