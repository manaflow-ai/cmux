import CmuxNextAgentPane
import CmuxNextCompat
public import CmuxNextWindowRules
import CmuxUpdater
public import Foundation

/// Update When Idle (`updates.installWhenIdle`, on by default in NIGHTLY, off in release; Leo, 2026-11-19: "when
/// it's idle, it's able to ... update automatically"). The updater's automatic-install hold asks
/// ``hold(idleMinutes:lastInput:)`` once a second while a staged update waits; the rule is Rust's
/// (cmux-window-rules `update_idle`). This reads the facts only: the input time first, and this Mac's unsent
/// drafts only once the person has been away long enough, so a person at the Mac costs no acpmux read. A
/// running agent turn does not hold it (Leo, 2026-11-22: "auto be de facto able to click the restart
/// button"): the turn runs in its agent host, which the relaunch leaves running, and acpmux restarts an agent
/// on the new binary only between turns and with no work below it (`route_switch.rs`).
@MainActor
public final class UpdateIdleGate {
    private let activity: UpdateAgentActivity
    private weak var daemon: DaemonService?
    private let newChatDrafts: @MainActor () -> Int?
    private let rules = WindowRules()
    /// How long this launch has had an update waiting, so the rule can accept a natural break after two hours.
    private var stagedWait = UpdateStagedWaitClock()

    /// - Parameter newChatDrafts: new chats' typed text the app keeps before they have a session; nil unknown.
    public init(activity: UpdateAgentActivity, daemon: DaemonService, newChatDrafts: @escaping @MainActor () -> Int?) {
        self.activity = activity
        self.daemon = daemon
        self.newChatDrafts = newChatDrafts
    }

    /// ``hold(idleMinutes:lastInput:declined:sinceDecline:)`` in the shape `UpdaterService.useIdleGate` takes.
    public func answer(idleMinutes: Double, lastInput: Date?, declined: Int, sinceDecline: Double?) -> (hold: String?, away: String?) {
        let answer = hold(idleMinutes: idleMinutes, lastInput: lastInput, declined: declined, sinceDecline: sinceDecline)
        return (answer.hold?.rawValue, answer.away)
    }

    /// Settings > Updates' Next Check: seconds from now until the updater's next scheduled check (Rust's rule).
    public func nextCheck(secondsSinceLastCheck: Double?, intervalSeconds: Double) -> Double? {
        rules.updateNextCheck(secondsSinceLastCheck: secondsSinceLastCheck, intervalSeconds: intervalSeconds)
    }

    /// Why the staged update waits now (nil when it installs) and the away reading an install acts on. Away is
    /// leo-workspace `tools/host_presence.py`'s: input idle past the idle time OR the screen locked (Leo,
    /// 2026-11-22: the Mac should update while he is away from the keyboard). `lastInput` stands in for the
    /// Mac's input time (the update-idle harness: a fleet Mac has no person), and then the screen lock is not
    /// read, so a locked fleet Mac does not count as away over the harness's "input now".
    /// `declined`/`sinceDecline`: automatic installs declined in a row and seconds since the last (the backoff).
    public func hold(idleMinutes: Double, lastInput: Date? = nil, declined: Int = 0,
                     sinceDecline: Double? = nil) -> (hold: WindowRules.UpdateIdleHold?, away: String?) {
        let asked = Date()
        let stagedSeconds = stagedWait.asked(at: asked)
        let inputIdle = lastInput.map { Date().timeIntervalSince($0) } ?? DaemonService.secondsSinceInput()
        var facts = WindowRules.UpdateIdleFacts(enabled: true, idleMinutes: idleMinutes, inputIdleSeconds: inputIdle,
                                                screenLocked: lastInput == nil ? Self.screenLocked() : nil,
                                                declinedInstalls: declined, secondsSinceDecline: sinceDecline,
                                                stagedSeconds: stagedSeconds)
        // Away first: while the person is at the Mac nothing else is read.
        switch rules.updateIdleHold(facts) {
        case .notIdle?: return (.notIdle, nil)
        case .backoff?: return (.backoff, nil)
        default: break
        }
        guard let daemon else { return (.unknown, nil) }
        let blockers = activity.applying(to: daemon.currentRelaunchBlockers(quietInput: nil))
        if let drafts = Self.agentFacts(census: activity.census, blockers: blockers, newChatDrafts: newChatDrafts()) {
            facts.unsentDrafts = drafts
        }
        return rules.updateIdleDecision(facts)
    }

    /// Whether this login session's screen is locked (`CGSSessionScreenIsLocked`, what host_presence.py reads
    /// through `ioreg`), as ``ScreenLockWatch`` keeps it from the system's lock announcements; nil until its first
    /// read lands, which is never evidence of away. Asked once a second while an update waits, so it never asks
    /// the window server here: that round trip stalled the main thread 340-670 ms (Sentry, 2026-12-03).
    nonisolated static func screenLocked(_ watch: ScreenLockWatch = .shared) -> Bool? {
        watch.locked
    }

    /// This Mac's unsent drafts (acpmux's composers and the New Chat page's), nil when unknown (the rule then
    /// holds). Drafts are facts only from an acpmux that serves them (`idleFactsKnown`): an older one omits
    /// them, which is unknown, not none. Turns and background work are not counted: the relaunch's daemon
    /// handover restarts an agent only between turns with no work below it (`route_switch.rs`), so they
    /// carry across.
    nonisolated static func agentFacts(census: AcpmuxSessionCensus?, blockers: UpdateRelaunchBlockers,
                                       newChatDrafts: Int?) -> Int? {
        guard let census, census.idleFactsKnown, !blockers.daemonStateUnavailable, let newChatDrafts else { return nil }
        return census.drafts + newChatDrafts
    }
}

/// How long this launch has had an update waiting to install (`stagedSeconds`, cmux-window-rules `update_idle`).
///
/// The clock starts the first time the gate is asked (only while a staged install is held) and does not restart
/// on a gap in the asking. A gap is not a new wait: while an update waits, ``StagedUpdateRefresh`` cancels the
/// staged installer for each newer nightly and downloads that one (minutes with no held install, so no asking).
/// The old 30-second gap rule restarted the two-hour clock with every new build, and NIGHTLY ships one every one
/// to four hours, so a person at the keyboard all day never reached the natural break, and the install never ran
/// (Sentry, 2026-12-04: of about 40 NEXT Nightly Macs reporting, one ran a build from the last two days). The
/// running build has been behind since the first ask; the install's relaunch ends this launch and the clock.
struct UpdateStagedWaitClock {
    private(set) var since: Date?

    /// Seconds the update has waited as of `now`, starting the clock on the first ask.
    mutating func asked(at now: Date) -> TimeInterval {
        let start = since ?? now
        since = start
        return max(0, now.timeIntervalSince(start))
    }
}
