import os

/// Forgets the home registry's records of Cloud machines that are gone for good, and with each record the machine's
/// sidebar section and placements (the home daemon's `forget-session` takes both in one call). Without it a deleted
/// Cloud machine's record and section stayed forever: one Mac's sidebar held 55 sections of deleted machines (issue
/// 74711). "Gone" is only what the machine's own record said (destroyed, or not found): ``machineGone(_:)`` runs when
/// the app removes a machine on that word, and ``sweep(held:check:)`` asks it once per launch for each recorded Cloud
/// machine the account's list did not show.
@MainActor
public final class GoneMachineSessions {
    /// The home session's records (`list-personal`).
    private let records: @MainActor () -> [SessionRecord]
    /// `forget-session` with force on the home session.
    private let forget: @MainActor (String) async throws -> Void
    private var forgetting: Set<String> = []
    private var swept = false
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "gone-machine-sessions")

    public init(records: @escaping @MainActor () -> [SessionRecord], forget: @escaping @MainActor (String) async throws -> Void) {
        self.records = records
        self.forget = forget
    }

    /// The Cloud machine a home record names (`transport {kind: "cloud", machine}`); nil for this Mac, an SSH computer
    /// or a server.
    public nonisolated static func cloudMachine(of record: SessionRecord) -> String? {
        guard record.transport?["kind"]?.stringValue == "cloud" else { return nil }
        return record.transport?["machine"]?.stringValue
    }

    /// The recorded Cloud machines `held` does not hold, each once, in a stable order.
    public nonisolated static func unheld(_ records: [SessionRecord], held: Set<String>) -> [String] {
        Set(records.compactMap(cloudMachine).filter { !held.contains($0) }).sorted()
    }

    /// `machineID`'s own record said it is destroyed or not found: every home record naming it is forgotten.
    public func machineGone(_ machineID: String) {
        for record in records() where Self.cloudMachine(of: record) == machineID { forgetOnce(record.id) }
    }

    /// Once per launch, after the account's first machine list: each recorded Cloud machine the list did not show is
    /// asked of its own record (`check`, one at a time). A gone one comes back through ``machineGone(_:)`` (the app
    /// removes it on that word); an unread one waits for the next launch.
    public func sweep(held: Set<String>, check: @escaping @MainActor (String) async -> Void) {
        guard !swept else { return }
        swept = true
        let machines = Self.unheld(records(), held: held)
        guard !machines.isEmpty else { return }
        logger.info("asking \(machines.count, privacy: .public) recorded Cloud machines the list did not show")
        // task-owner: one sequential pass per launch over the recorded machines; each check is one record read.
        Task { for machine in machines { await check(machine) } }
    }

    private func forgetOnce(_ session: String) {
        guard forgetting.insert(session).inserted else { return }
        // task-owner: one forget-session per gone record; the daemon's batch removes the sidebar rows.
        Task { [weak self] in
            guard let self else { return }
            defer { forgetting.remove(session) }
            do { try await forget(session) } catch {
                logger.error("forget-session \(session, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            }
        }
    }
}
