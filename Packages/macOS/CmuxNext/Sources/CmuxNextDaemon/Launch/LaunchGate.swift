import CmuxNextCompat
import Darwin
public import Foundation

/// The app's launch gate for one socket's daemon: every rule is Rust's (cmux-daemon-launch-core
/// `launch_gate.rs`, RFD 0112's row for a start that fails); this is its thin host. Both launch
/// paths run through one: the cmux-tui `server ensure` (``DaemonLauncher``'s ``EnsureOutcome``) and
/// the acpmux launcher (`AcpmuxLocalDaemons`), one gate per socket.
///
/// - One launch at a time: a second caller waits for the running one to end, then asks again.
/// - After a failure, the next launch waits its backoff (1 s doubling to 60 s), however many events
///   wake the retry loop meanwhile; a launch that worked, or a new executable file, resets it.
/// - An untrusted executable is never launched again until its file changes (``Blocked``).
///
/// Why: 2026-12-06, a swapped `bin/cmux` made the app retry its launches in bursts for twelve
/// minutes and show "cmux's background service stopped" while a daemon answered (Leo: "this
/// shouldn't show + this shouldn't happen").
public final class LaunchGate: Sendable {
    /// What a failed launch was (`launch_gate::FailureClass`).
    public enum Failure: String, Sendable, Equatable {
        case transient, untrusted, diskFull = "disk_full", failed
    }

    /// What the person sees (`launch_gate::Notice`).
    public enum Notice: String, Sendable, Equatable {
        case none, untrusted, diskFull = "disk_full", down
    }

    /// The launch was held: the executable was refused as untrusted and has not changed since.
    public struct Blocked: Error, Sendable, Equatable {
        public let executable: String
    }

    /// The launch was held for the rest of its backoff (`wait`), for a caller that does not wait.
    public struct Held: Error, Sendable, Equatable {
        public let wait: Duration
    }

    private struct State {
        /// The Rust gate, as its JSON.
        var gate = Data("{}".utf8)
        /// Callers waiting for the running launch to end.
        var joiners: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())
    /// Now in ms on one monotonic clock (tests move it).
    let nowMs: @Sendable () -> UInt64
    /// Sleeps for a backoff (tests skip it).
    let sleep: @Sendable (Duration) async throws -> Void

    public convenience init() { self.init(nowMs: nil, sleep: nil) }

    init(nowMs: (@Sendable () -> UInt64)?, sleep: (@Sendable (Duration) async throws -> Void)?) {
        let origin = ContinuousClock.now
        self.nowMs = nowMs ?? { Self.milliseconds(ContinuousClock.now - origin) }
        // wakeup-allow: the backoff after a failed launch (one wait per failure, 1 s doubling to 60 s), cancellable.
        self.sleep = sleep ?? { try await Task.sleep(for: $0) }
    }

    /// `duration` in whole ms, 0 when negative; never traps (no checked integer conversion).
    static func milliseconds(_ duration: Duration) -> UInt64 {
        let (s, atto) = duration.components
        return s < 0 || atto < 0 ? 0 : UInt64(clamping: s) &* 1_000 &+ UInt64(clamping: atto / 1_000_000_000_000_000)
    }

    /// The file identity of `executable` (it follows a symlink, as exec does); nil when it cannot be read.
    public static func identity(of executable: URL) -> [String: Any]? {
        var info = stat()
        // fstatat follows symlinks with flags 0 and avoids Swift's stat type/function ambiguity.
        guard executable.withUnsafeFileSystemRepresentation({ path in
            guard let path else { return false }
            return Darwin.fstatat(AT_FDCWD, path, &info, 0) == 0
        }) else { return nil }
        return [
            "dev": UInt64(truncatingIfNeeded: UInt32(bitPattern: info.st_dev)),
            "ino": UInt64(truncatingIfNeeded: info.st_ino),
            "size": UInt64(clamping: info.st_size),
            "mtimeNs": Int64(truncatingIfNeeded: info.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(truncatingIfNeeded: info.st_mtimespec.tv_nsec),
        ]
    }

    /// Runs `launch` of `executable` through the gate. `waits`: wait out a backoff (the session
    /// daemon's ensure, run by a retry loop) or throw ``Held`` at once (an agent pane's lookup,
    /// which asks again by itself). Throws ``Blocked`` while an untrusted file is unchanged.
    /// `classify` names a failure (nil: it says nothing about the daemon, as a cancellation).
    public func run<Value: Sendable>(
        executable: URL,
        waits: Bool,
        classify: @Sendable (any Error) -> Failure?,
        _ launch: () async throws -> Value
    ) async throws -> Value {
        // wakeup-allow: each pass ends in a launch, a throw, or one wait for an event (the running launch's end)
        // or for the backoff the last failure set (1 s doubling to 60 s); never a poll.
        while true {
            try Task.checkCancellation()
            let identity = Self.identity(of: executable)
            switch admit(identity) {
            case .go:
                do {
                    let value = try await launch()
                    end(failure: nil, identity: identity)
                    return value
                } catch {
                    if Task.isCancelled || error is CancellationError {
                        abandon()
                    } else if let failure = classify(error) {
                        end(failure: failure, identity: identity)
                    } else {
                        abandon()
                    }
                    throw error
                }
            case .join:
                await withCheckedContinuation { continuation in
                    let ended = state.withLock { state -> Bool in
                        guard Self.decode(state.gate)["inFlight"] as? Bool == true else { return true }
                        state.joiners.append(continuation)
                        return false
                    }
                    if ended { continuation.resume() }
                }
            case .backoff(let remaining):
                guard waits else { throw Held(wait: remaining) }
                // wakeup-allow: one wait for the rest of the backoff the last failure set (1 s doubling to 60 s).
                try await sleep(remaining)
            case .blocked:
                throw Blocked(executable: executable.path)
            }
        }
    }

    enum Admit: Equatable { case go, join, backoff(Duration), blocked }

    private func admit(_ identity: [String: Any]?) -> Admit {
        let now = nowMs()
        return state.withLock { state -> Admit in
            var request: [String: Any] = ["gate": Self.decode(state.gate), "nowMs": now]
            if let identity { request["identity"] = identity }
            guard let reply = DaemonLaunchRules.call("launch_gate_admit", request) as? [String: Any],
                  let admit = reply["admit"] as? [String: Any], let gate = reply["gate"] else {
                return .go // no rules (an older library): launch as before
            }
            state.gate = Self.encode(gate)
            switch admit["decision"] as? String {
            case "join": return .join
            case "blocked": return .blocked
            case "wait": return .backoff(.milliseconds((admit["waitMs"] as? NSNumber)?.int64Value ?? 0))
            default: return .go
            }
        }
    }

    private func end(failure: Failure?, identity: [String: Any]?) {
        var request: [String: Any] = ["nowMs": nowMs()]
        if let failure { request["failure"] = failure.rawValue }
        if let identity { request["identity"] = identity }
        update(request)
    }

    private func abandon() { update(["abandoned": true]) }

    /// A daemon serves the socket again without this gate's launch (it came up by itself, or
    /// another client started it): the failures end and the next launch is not held.
    public func served() { update(["served": true]) }

    private func update(_ fields: [String: Any]) {
        let joiners = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            var request = fields
            request["gate"] = Self.decode(state.gate)
            if let gate = DaemonLaunchRules.call("launch_gate_end", request) {
                state.gate = Self.encode(gate)
            }
            guard Self.decode(state.gate)["inFlight"] as? Bool != true else { return [] }
            defer { state.joiners = [] }
            return state.joiners
        }
        joiners.forEach { $0.resume() }
    }

    /// Failed launches in a row (0 after one that worked or a new file).
    public var failedInARow: Int { (Self.decode(state.withLock { $0.gate })["failedInARow"] as? NSNumber)?.intValue ?? 0 }

    /// Launches this gate let through.
    public var launches: Int { (Self.decode(state.withLock { $0.gate })["launches"] as? NSNumber)?.intValue ?? 0 }

    /// What the person sees now. `socketAnswers`: a daemon accepted a connection on the socket just now.
    public func notice(socketAnswers: Bool) -> Notice {
        let gate = Self.decode(state.withLock { $0.gate })
        let reply = DaemonLaunchRules.call("launch_gate_notice", ["gate": gate, "nowMs": nowMs(), "socketAnswers": socketAnswers])
        return (reply as? String).flatMap(Notice.init(rawValue:)) ?? .none
    }

    /// What the person sees for a streak of `failedInARow` failures of `failure`'s class that began
    /// `failingFor` ago (``DaemonRecovery``, which counts the session daemon's ensures itself).
    public static func notice(_ failure: Failure, failedInARow: Int, failingFor: Duration, socketAnswers: Bool) -> Notice {
        let failingMs = milliseconds(failingFor)
        let gate: [String: Any] = ["failedInARow": failedInARow, "last": failure.rawValue, "failingSinceMs": 0]
        let reply = DaemonLaunchRules.call("launch_gate_notice", ["gate": gate, "nowMs": failingMs, "socketAnswers": socketAnswers])
        return (reply as? String).flatMap(Notice.init(rawValue:)) ?? .none
    }

    /// The wait before the launch after `failedInARow` failures in a row, in ms (`launch_gate::backoff_ms`).
    public static func backoffMs(failedInARow: Int) -> Int {
        (DaemonLaunchRules.call("launch_gate_backoff_ms", ["failedInARow": max(0, failedInARow)]) as? NSNumber)?.intValue ?? 0
    }

    /// The class of a session daemon `server ensure` failure.
    public static func classify(ensure error: any Error) -> Failure {
        var input: [String: Any] = ["description": String(describing: error)]
        switch error as? DaemonError {
        case .sessionRestoreTimedOut?: input["kind"] = "restore_timeout"
        case .timedOut?: input["kind"] = "timed_out"
        case .launchFailed(let detail)?: input["kind"] = "launch_failed"; input["detail"] = detail
        case .command(_, let message, let code, _, _)?:
            input["kind"] = "command"; input["message"] = message
            input["detail"] = code.map { "\"\($0)\"" } ?? ""
        default: input["kind"] = "other"
        }
        return classify(["error": input])
    }

    /// The class of a session daemon failure of which only the words are kept (``DaemonStartFailure``).
    public static func classify(detail: String, diskFull: Bool) -> Failure {
        if diskFull { return .diskFull }
        return classify(["error": ["kind": "launch_failed", "detail": detail, "description": detail]])
    }

    /// The class of an acpmux launcher failure, by its case name (`untrustedExecutable`, `exited`...).
    public static func classify(acpmux caseName: String) -> Failure {
        classify(["acpmux": caseName])
    }

    private static func classify(_ request: [String: Any]) -> Failure {
        (DaemonLaunchRules.call("launch_gate_classify", request) as? String).flatMap(Failure.init(rawValue:)) ?? .failed
    }

    private static func decode(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    private static func encode(_ value: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: value)) ?? Data("{}".utf8)
    }
}
