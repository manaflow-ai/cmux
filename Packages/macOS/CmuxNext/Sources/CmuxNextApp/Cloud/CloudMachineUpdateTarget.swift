import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextDaemon
import Foundation

/// A Cloud machine as a ``DaemonUpdateTarget`` of the shared `DaemonUpdatePolicy`: the same
/// `cmux link machine update` as Update Machine (``CloudMachineUpdate``), with `--to-bundled
/// --if-older`, so a machine on an older build than the app's gets the app's own pinned build, and
/// one on a newer build is left alone (the CLI orders the two by their source commit time). The CLI keeps the
/// running binary, swaps `~/.cmux/bin/cmux-tui`, restarts only the daemon (terminals and chats keep
/// running) and rolls back when the new daemon does not serve. The VM's acpmux is that same binary.
/// A machine too old for that (`machine_update_unsupported`) gets the same build through the Cloud
/// API's exec instead (``CloudLegacyMachineUpdate``), with the same guarantees.
///
/// When: whenever the policy asks, with no wait for idle, also while an agent works there; the new
/// daemon adopts the terminals and chats that kept running and resumes what it interrupted (the
/// rule of the daemon update, in the code since 2026-10-26: no wait for an idle machine). So it has no
/// idle check of its own and `whileBusy` changes nothing; it answers `busy` only when the CLI
/// cannot update now, or while a chat start brings the machine up (``Source/starting``: a start in flight
/// does not resume after a restart, it fails). A machine whose daemon the app refused (`incompatible`) goes first: it cannot
/// connect, so nothing on it is in use through the app.
nonisolated struct CloudMachineUpdateTarget: DaemonUpdateTarget {
    /// The machine's daemon as the app last saw it.
    struct Daemon: Sendable, Equatable {
        /// Its `identify` build commit; nil when the handshake refused it before the app read it.
        var build: String?
        var level: DaemonCompatibility.Level
    }

    /// The machine's side, injected so the decisions run without a VM.
    struct Source: Sendable {
        /// The machine's daemon now; nil while it neither answered nor was refused.
        var daemon: @Sendable () async -> Daemon?
        /// `cmux link machine update --to-bundled --if-older` on the machine's daemon socket.
        var update: @Sendable () async throws -> CloudMoveCLI.Answer
        /// Runs after every update that ran: lets the machine's connection reach its new daemon.
        /// `restarted` (``mayHaveRestarted(_:)``): the daemon may have restarted, so a connection the
        /// app still holds may be to the old one.
        var reconnect: @Sendable (_ restarted: Bool) async -> Void
        /// The update of a machine too old to update in place to `build` (``CloudLegacyMachineUpdate``),
        /// run when ``update`` answers `machine_update_unsupported` naming the commit it judged
        /// older (`judged`), and only while the machine still runs it; nil when the machine has no
        /// way for it (no Cloud API exec, or no pinned build of `build` in this app).
        var legacy: @Sendable (_ build: DaemonBuildCommit, _ judged: String) async -> CloudMoveCLI.Answer? = { _, _ in nil }
        /// Whether a chat start is bringing the machine up now (``CloudStartGate``): the update then answers
        /// busy instead of restarting the daemon under the start, and the policy asks again after its backoff.
        /// Always false for a start's own update (its daemon refused the start), which must run.
        var starting: @Sendable () async -> Bool = { false }
    }

    let machineID: String
    let displayName: String
    let source: Source
    /// Both toggles of the automatic Cloud update (``CloudTunables/updatesCloudMachines``), read
    /// before every step; tests replace it instead of the shared store.
    var enabled: @Sendable () -> Bool = { CloudTunables.updatesCloudMachines }

    var id: String { Self.id(machineID) }
    var sshHost: String? { nil }

    /// The policy, ledger and board key of machine `machineID`.
    static func id(_ machineID: String) -> String { "cloud:\(machineID)" }

    /// The Rust target of every Cloud machine (images/cmux-vm: x86_64).
    static let cloudTarget = "x86_64-unknown-linux-gnu"

    /// The machine's build while its daemon is connected, whatever it serves, also one read as refused
    /// (an update to the build it names changes nothing: 2026-11-07, one per reconnect, each under a start);
    /// nil while no handshake is live (a dropped link's last one is not it), and while the toggles are off: left alone.
    ///
    /// Never a move back: a Cloud daemon's build string carries no date, so the policy cannot tell
    /// an older build from a newer one (another app, a newer nightly, moved the machine forward).
    /// The CLI does (`--if-older`, by the source commit time the machine's daemon and this app's
    /// cmux-tui both report): a machine on a newer build answers `not_older` and is left alone
    /// (``DaemonUpdateOutcome/handledElsewhere``). Until 2026-10-27 a machine that served every
    /// capability this app uses was never updated automatically, so it stayed on its image's
    /// build after every app update (a VM on 8b3b1891 under an app on 52b77ef2f).
    func currentBuild() async -> String? {
        guard enabled(), let build = await source.daemon()?.build, !build.isEmpty else { return nil }
        return build
    }

    /// A machine whose daemon the app refused: its build is unknown (the handshake ended before
    /// the app read it) but surely not the app's, and nothing on it is in use through the app.
    var urgent: Bool {
        get async {
            guard enabled() else { return false }
            return await source.daemon()?.level == .incompatible
        }
    }

    func update(to build: DaemonBuildCommit, whileBusy: Bool) async -> DaemonUpdateOutcome {
        // Gone or not connected now: try again later. A toggle turned off since the policy read the
        // machine: no update starts; asked again, the machine reports no build and is dropped.
        guard enabled(), let daemon = await source.daemon() else { return .busy }
        // No restart under a start bringing the machine up (prod, 2026-11-05: "cmux-tui connection closed: EOF"); mid-turn
        // updates stay. A refused daemon is never held: a start cannot connect to it, so it waits for this update.
        if daemon.level != .incompatible, await source.starting() { return .busy }
        var ran = Ran(build: build.hash)
        do {
            var reply = try await source.update()
            // Too old to update in place: the Cloud API's exec installs the build instead, over the
            // build the CLI judged older only (none named: no build to hold it to, so not this way).
            if reply.errorCode == "machine_update_unsupported", let judged = reply.build, !judged.isEmpty,
               let legacy = await source.legacy(build, judged) { (reply, ran.pinned) = (legacy, legacy.build) }
            ran.answer = reply
        } catch DaemonError.timedOut {
            // The CLI ran past its deadline: how the update ended is unknown, so ask again later
            // (the machine then reports its build) rather than record a failure for this build.
            ran.timedOut = true
        } catch {
            ran.error = String(describing: error)
        }
        // A DEV build's tree pin is its tree's publishing commit, which the machine then reports: Rust holds
        // the reported build to `build` or that pin, and says whether the daemon may have restarted.
        let checked = Self.checked(ran, machine: displayName)
        await source.reconnect(checked.restarted)
        return checked.outcome
    }

    /// Whether the machine's daemon may have restarted (``CloudMoveCLI/Answer/mayHaveRestartedDaemon``); nil: no answer.
    static func mayHaveRestarted(_ answer: CloudMoveCLI.Answer?) -> Bool { answer?.mayHaveRestartedDaemon ?? true }

    /// The policy's outcome of one `link machine update` answer (cmux-tui `link/machine_update.rs`).
    static func outcome(_ answer: CloudMoveCLI.Answer, machine: String) -> DaemonUpdateOutcome {
        checked(Ran(answer: answer), machine: machine).outcome
    }

    /// One update's run as Rust reads it (`moves::machine_update::Ran`).
    struct Ran: Encodable { var answer: CloudMoveCLI.Answer?, timedOut = false, error: String?, build = "", pinned: String? }

    /// Rust's outcome of `ran` (op `cloud_move_machine_update_outcome`): a newer build than this app's is
    /// handled elsewhere, a busy, unreachable, unresolved or pending update asks again, a foreign daemon or an
    /// abandoned run holds, a missing pinned build needs one, and an update that reports another build than
    /// `build` (or its pin) failed. An FFI that does not answer: failed, and the daemon may have restarted.
    static func checked(_ ran: Ran, machine: String) -> (outcome: DaemonUpdateOutcome, restarted: Bool) {
        struct Outcome: Decodable { var kind: String, build: String?, reason: String?, target: String? }
        struct Reply: Decodable { var outcome: Outcome, restarted: Bool }
        guard let reply = CloudMoveCore().call("machine_update_outcome", ran, as: Reply.self) else {
            return (.failed(reason: CloudMoveCLI.badAnswer), true)
        }
        let reason = reply.outcome.reason ?? ""
        let outcome: DaemonUpdateOutcome = switch reply.outcome.kind {
        case "handledElsewhere": .handledElsewhere
        case "updated": .updated(build: reply.outcome.build)
        case "current": .current
        case "busy": .busy
        case "held": .held(reason: reason)
        case "needsBinary": .needsBinary(target: reply.outcome.target ?? cloudTarget)
        // Too old to update in place: no failure and no notice; Settings > Updates names it, with what still works.
        case "unsupported": .unsupported(reason: CloudMachineUpdateStrings.unsupported(machine))
        case "rolledBack": .rolledBack(reason: reason)
        default: .failed(reason: reason)
        }
        return (outcome, reply.restarted)
    }
}
