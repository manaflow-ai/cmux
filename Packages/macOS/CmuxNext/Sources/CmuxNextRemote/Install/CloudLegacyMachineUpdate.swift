public import CmuxNextAccount
import CmuxNextRemote
import Foundation

/// The update of a Cloud machine too old to update in place: its daemon serves neither `fs-v1` nor
/// `detached-terminals-v1`, so `cmux link machine update` answers `machine_update_unsupported`.
/// Such a machine still has the Cloud API's exec, the channel the image bake and the fleet upgrade
/// use. Through it the app runs the fleet's own guest upgrade (`cmux-tui-upgrade.sh`, a copy of
/// `web/scripts/cloud-vm/cmux-tui-upgrade.sh`; docs/cloud-guest-upgrades.md) to install the app's
/// own pinned Linux build: as root, detached from the exec in a transient systemd unit, under the
/// machine's one upgrade lock. One exec starts the run; each later one waits on it, at most a few
/// minutes (the provider ends an exec after 5), until it writes its result. It backs up the running binary, installs the pinned one, ends only
/// the daemon (every terminal host and chat keeps running), waits for the new daemon to serve and
/// to keep every host, and rolls back otherwise. The new build serves `fs-v1`, so the machine's
/// later updates go in place.
///
/// Nothing the CLI or an agent passes reaches it: the build is the app's own pin (``CloudLegacyPin``:
/// the bundle's manifest, or for a DEV build the published pin of its own commit or cmux-tui tree,
/// as `cmux link machine update` resolves it), the machine checks the download against that pin's
/// SHA-256 before it replaces anything, and the script is the app's own resource (`script`, in CmuxNextApp).
public nonisolated struct CloudLegacyMachineUpdate {
    public nonisolated init() {}
    /// The app's pinned Linux build for Cloud machines.
    public typealias Pin = CloudLegacyPin

    /// The fleet upgrade's directory: its runs share `lock`, so the app's run and an operator's
    /// never overlap on one machine.
    public static let directory = "/var/lib/cmux-tui-upgrade"
    /// One wait's bound on the machine, under the provider's 5-minute exec.
    public static let waitSeconds = 270
    /// Waits before the app stops asking (about 27 minutes, past the guest script's own bounds
    /// for a healthy daemon, like `cmux link machine update`'s 25). A run that goes on after it
    /// ends by itself, and the machine then reports its build.
    public static let waits = 6

    /// One exec on the machine: the command and its timeout in milliseconds.
    public typealias Exec = @Sendable (_ command: String, _ timeoutMs: Int) async throws -> CloudExecResult

    /// Runs the update of a machine through `exec` and answers as `cmux link machine update`
    /// would: one exec starts the run, then up to ``waits`` wait on it. A wait that did not answer
    /// (the provider's timeout, a dropped request) is followed by the next; with none left, or a
    /// start that did not answer, the answer is `machine_update_unresolved`, so the policy asks
    /// again and the machine then reports its build. Rust plans each exec and reads each answer
    /// (cmux-cloud-start-core `moves::machine_update::{begin, advance}`, op `cloud_move_legacy_run`);
    /// this only runs the execs.
    ///
    /// `expected`: the 40-hex commit `link machine update --if-older` judged older (the automatic
    /// update). The guest script checks it under the machine's upgrade lock and the in-place
    /// updater's lock (both held for its whole run), before it changes anything
    /// (`<run-dir>/expect-build`): a binary updated since (another app or the fleet, maybe to a
    /// newer build), or one that names no commit, is left as it is, `SKIP changed`, so the answer is
    /// `machine_update_busy`, the policy asks again and `--if-older` reads the new build.
    public static func run(pin: Pin, script: String, expected: String? = nil, nonce: String = newNonce(), directory: String = directory,
                    waitSeconds: Int = waitSeconds, waits: Int = waits, exec: Exec) async -> CloudMoveCLI.Answer {
        let plan = Plan(pin: pin, script: script, nonce: nonce, directory: directory, waitSeconds: waitSeconds, waits: waits, expected: expected)
        var step = CloudMoveCore().call("legacy_run", RunRequest(plan: plan), as: Step.self)
        while let next = step {
            guard let command = next.command, let timeoutMs = next.timeoutMs, let state = next.state else {
                return next.answer ?? unresolved("the app FFI did not answer")
            }
            let ran = try? await exec(command, timeoutMs)
            step = CloudMoveCore().call("legacy_run", RunRequest(state: state, ran: ran), as: Step.self)
        }
        return unresolved("the app FFI did not answer")
    }

    /// The start exec: the run's files go to a fresh directory (runs older than a week go), and the
    /// guest script starts as root in a transient systemd unit (without systemd, under `setsid` in
    /// its own session), detached from the exec. Says `started`, or `NOROOT` from an account that
    /// cannot become root (nothing changed). `expected` (a 40-hex commit; anything else is left
    /// out) goes to `<run-dir>/expect-build`, which the guest script checks under its lock.
    public static func startCommand(pin: Pin, script: String, nonce: String, directory: String = directory,
                             expected: String? = nil) -> String {
        commands(pin: pin, script: script, nonce: nonce, directory: directory, expected: expected)?.start ?? ""
    }

    /// A wait exec: until the run's process ends, at most `seconds`, then its result line on stdout
    /// and the log's tail on stderr.
    public static func waitCommand(nonce: String, directory: String = directory, seconds: Int = waitSeconds) -> String {
        commands(pin: Pin(commit: "", sha256: ""), nonce: nonce, directory: directory, waitSeconds: seconds)?.wait ?? ""
    }

    /// The pinned install the guest script runs as root (`install.cmd`): the daemon's own layout, the
    /// pinned binary downloaded and checked beside it, then renamed over it. A binary that already matches the pin stays.
    public static func installCommand(_ pin: Pin) -> String {
        commands(pin: pin, nonce: "")?.install ?? ""
    }

    /// The guest script's result line (the last line of a wait's stdout) as a `link machine
    /// update` answer. No line yet, `running`, or an exec the provider ended (exit 124: the run
    /// may still go on) is `machine_update_unresolved`: the next wait asks again.
    public static func answer(_ ran: CloudExecResult, pin: Pin) -> CloudMoveCLI.Answer { ran.legacyUpdateAnswer(pinned: pin.commit) }

    /// The transient unit of run `nonce`.
    public static func unit(_ nonce: String) -> String { "cmux-app-tui-update-\(nonce)" }

    /// 16 hex characters: names the run's directory and unit.
    public static func newNonce() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16))
    }

    private static func unresolved(_ why: String) -> CloudMoveCLI.Answer {
        CloudMoveCLI.Answer(ok: false, errorCode: "machine_update_unresolved", error: why)
    }

    // MARK: Rust's plan (`moves::machine_update`)

    private struct Plan: Encodable { var pin: Pin, script: String, nonce: String, directory: String, waitSeconds: Int, waits: Int, expected: String? }
    private struct RunRequest: Encodable {
        var plan: Plan?, state: State?, ran: CloudExecResult?
        init(plan: Plan) { (self.plan, state, ran) = (plan, nil, nil) }
        init(state: State, ran: CloudExecResult?) { (plan, self.state, self.ran) = (nil, state, ran) }
    }
    /// The run's state between execs, handed back to Rust as it gave it.
    private struct State: Codable { var commit, nonce, directory: String, waitSeconds, waits: Int, started: Bool, left: Int, refused: String? }
    /// `exec` (`command`, `timeoutMs`, `state`) or `done` (`answer`).
    private struct Step: Decodable { var command: String?, timeoutMs: Int?, state: State?, answer: CloudMoveCLI.Answer? }
    private struct Commands: Decodable { var start: String, wait: String, install: String }

    private static func commands(pin: Pin, script: String = "", nonce: String, directory: String = directory,
                                 waitSeconds: Int = waitSeconds, expected: String? = nil) -> Commands? {
        struct Request: Encodable { var pin: Pin, script: String, nonce: String, directory: String, waitSeconds: Int, expected: String? }
        let request = Request(pin: pin, script: script, nonce: nonce, directory: directory, waitSeconds: waitSeconds, expected: expected)
        return CloudMoveCore().call("legacy_commands", request, as: Commands.self)
    }
}

nonisolated extension CloudLegacyPin {
    /// The immutable per-commit release `cmux link machine update` downloads too.
    public var url: String { "\(RemoteInstallPlan.base.absoluteString)/\(commit)/cmux-tui-\(Self.target)" }
}
