import Foundation
import os

/// The typing prewarm (`cloudMachine.prewarm`) and the wake hint's start, App-free: asks the Rust rule
/// (`cloud_handler_prewarm`, cmux-cloud-handlers `decide::prewarm`), logs every skip with its reason, and starts the
/// machine whatever status the App last saw. That status lags the platform's (a machine the idle window paused still
/// reads `running` until the next list), so a prewarm that started only a machine seen `paused` almost never ran
/// (production census, 2026-12-04). Leo, 2026-12-03: "use the fucking tech".
@MainActor
public final class AgentPaneCloudTypingPrewarm {
    public struct Port {
        /// One rules op; nil when the FFI lacks it (an older app library).
        public var ask: @MainActor (_ op: String, _ request: [String: Any]) -> [String: Any]?
        /// The machine's facts: `allowed`, `loaded`, `status`.
        public var facts: @MainActor (_ id: String) -> [String: Any]
        /// Resume Machine's own path, script-originated: a machine the App sees `paused` (its status moves to starting).
        public var resume: @MainActor (_ id: String) async throws -> Void
        /// `cloud.machine.start`, script-originated, with no local change: any other status. The platform answers a
        /// start of an awake machine doing nothing, and wakes one it paused behind the App.
        public var start: @MainActor (_ id: String) async throws -> Void

        public init(ask: @escaping @MainActor (String, [String: Any]) -> [String: Any]?, facts: @escaping @MainActor (String) -> [String: Any],
                    resume: @escaping @MainActor (String) async throws -> Void, start: @escaping @MainActor (String) async throws -> Void) {
            (self.ask, self.facts, self.resume, self.start) = (ask, facts, resume, start)
        }
    }

    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud.prewarm")
    private let port: Port
    private let failures = AgentPaneCloudPrewarmFailures()

    public init(port: Port) {
        self.port = port
    }

    /// A keystroke's prewarm of machine `id`; true once its start was accepted.
    public func typed(_ id: String) async -> Bool {
        var facts = port.facts(id)
        let status = facts["status"] as? String
        if let ms = failures.sinceFailureMs(id) { facts["sinceFailureMs"] = ms }
        if let ms = failures.sinceAttemptMs(id) { facts["sinceAttemptMs"] = ms }
        // An FFI without the op keeps the old rule: only a machine seen paused.
        guard let answer = port.ask("cloud_handler_prewarm", facts) else {
            return status == "paused" ? await start(id, status: status) : false
        }
        guard answer["resume"] as? Bool == true else {
            logger.info("typing prewarm skipped machine=\(id, privacy: .public) reason=\(answer["reason"] as? String ?? "?", privacy: .public) status=\(status ?? "none", privacy: .public)")
            return false
        }
        failures.attempted(id)
        let ok = await start(id, status: status)
        if ok { failures.clear(id) } else { failures.failed(id) }
        logger.info("typing prewarm started machine=\(id, privacy: .public) status=\(status ?? "none", privacy: .public) ok=\(ok)")
        return ok
    }

    /// Starts machine `id` by the path its last seen status needs; true once the start was accepted.
    public func start(_ id: String) async -> Bool {
        await start(id, status: port.facts(id)["status"] as? String)
    }

    private func start(_ id: String, status: String?) async -> Bool {
        do {
            if status == "paused" { try await port.resume(id) } else { try await port.start(id) }
            return true
        } catch {
            return false
        }
    }
}
