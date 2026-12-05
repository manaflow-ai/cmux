public import CmuxNextDaemon
import CmuxNextWakeups
public import Foundation

/// A Cloud machine session's own redial after its link was refused as not up yet (`CloudLinkError.notUp`, the
/// carrier's `parked_timeout`: the relay held the dial its whole 180 s deadline and the machine's host never paired).
/// Nothing else dials a machine again while its record stays running, so cloud-chats-11 showed "The machine's
/// connection isn't ready yet (parked_timeout). Click Connect to try again." with its carrier up for 40 minutes
/// (cmux#57192). The waits are Rust's (`redial_after_not_up`, cmux-cloud-machine `rules.rs`): growing, about twenty
/// minutes in all, then the machine shows its Connect as before. Any other refusal waits for a click.
@MainActor
public final class CloudNotUpRedial {
    /// Refusals as not up yet in a row; a daemon that answers or a person's connect starts again from 0.
    public private(set) var refusals = 0
    /// The wait after `attempt` refusals in a row on `machine`; nil: no redial. Tests shorten it.
    public var delay: @MainActor (_ machine: CloudMachine, _ attempt: Int) -> Duration? = { $0.redialAfterNotUp(attempt: $1) }
    /// The one pending redial: a deadline, so a connect or an end in between takes it back without a wakeup.
    private let timer = DemandTimer(owner: "cloud.machine.not-up-redial")
    private var redial: (@MainActor () -> Void)?

    public init() {}

    /// A connect starts: the pending redial is spent, and a person's connect counts from the first wait again.
    public func connecting(byPerson: Bool) {
        cancel()
        if byPerson { refusals = 0 }
    }

    /// The link's daemon answered through `endpoint`: the refusals in a row end.
    public func answering<T>(_ endpoint: () async throws -> T) async throws -> T {
        let answer = try await endpoint()
        refusals = 0
        return answer
    }

    /// The link ended with `error` on `machine`: a refusal as not up yet runs `redial` after the next wait. `redial`
    /// decides whether a dial still applies then (the session's own connect refuses a disconnected session, one already
    /// connecting or connected, and a machine that is not live; the session checks a pause in between itself).
    public func ended(_ error: any Error, machine: CloudMachine, redial: @escaping @MainActor () -> Void) {
        cancel()
        guard case .notUp? = error as? CloudLinkError, let wait = delay(machine, refusals) else { return }
        refusals += 1
        self.redial = redial
        timer.schedule(after: wait, reason: "redial a machine refused as not up yet") { @MainActor [weak self] in
            guard let self, let redial = self.redial else { return }
            self.redial = nil
            redial()
        }
    }

    private func cancel() {
        timer.cancel()
        redial = nil
    }
}

extension CloudMachine {
    /// ``effectiveStatus(daemonConnected:)`` for a daemon in `state`: only a connected daemon counts.
    public func effectiveStatus(daemon state: DaemonConnectionState) -> Status {
        if case .connected = state { return effectiveStatus(daemonConnected: true) }
        return effectiveStatus(daemonConnected: false)
    }
}
