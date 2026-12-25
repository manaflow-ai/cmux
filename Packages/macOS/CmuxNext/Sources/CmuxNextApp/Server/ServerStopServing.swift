import CmuxNextServer
import CmuxNextServerHelper
import Foundation
import ServiceManagement

/// `server.stopServing` (plans/cmux-next/server.md 4.4 and 9.4): puts back
/// every power setting a fix changed (the helper's revert restores the value
/// it recorded), then unregisters the server LaunchAgent and the privileged
/// helper. Idempotent: a job that is not registered is skipped, and a fix
/// with nothing recorded is not an error. An enabled helper reverts every
/// allowlisted fix; otherwise the app's `ServerFixLedger` decides, and an
/// empty ledger never needs the helper or its approval. When a revert fails,
/// or recorded fixes remain and the helper awaits approval in Login Items,
/// the helper stays registered so the user can stop serving again and get
/// the settings back; the agent is still removed. A running Fix finishes its
/// current step first (`ServerFixGate`), so no apply lands after its revert.
struct ServerStopServing {
    enum Failure: Error, Equatable {
        case revert(String)
        /// macOS did not unregister a job, or did not answer: then nothing more is asked, and what was changed stays recorded.
        case job(ServerJob.Failure)
        /// Fixes are recorded but no helper is registered to restore them.
        case notRestored

        @MainActor var message: String {
            switch self {
            case .notRestored:
                RefusalStrings.text("refusal.server.notRestored",
                                    "Some power settings changed by Fix were not restored. Run Fix and Stop Serving again.")
            case let .revert(reason):
                RefusalStrings.format("refusal.server.revertFailed", "Could not restore your power settings: %@", reason)
            case let .job(.failed(reason)):
                RefusalStrings.format("refusal.server.stopFailed", "Could not stop serving: %@", reason)
            case let .job(failure):
                ServerHealthFixer.reject(for: .job(failure))
            }
        }
    }

    /// Nil when this build does not carry the job.
    var agent: ServerJob?
    var helper: ServerJob?
    var revert: @MainActor (ServerFix) async throws(ServerHelperClient.Failure) -> Void
    var gate: ServerFixGate = .shared
    /// The fixes this app had the helper apply.
    let ledger: ServerFixLedger

    static func app() -> ServerStopServing {
        ServerStopServing(
            agent: ServerLaunchAgent.isBundled ? .agent(plistName: ServerLaunchAgent.plistName) : nil,
            helper: ServerHelperClient.isBundled ? .daemon(plistName: ServerHelperConstants().plistName) : nil,
            revert: { (fix: ServerFix) async throws(ServerHelperClient.Failure) in
                try await ServerHelperClient.run(fix, revert: true)
            }, ledger: .standard)
    }

    /// Holds the gate until the helper is gone, so a Fix queued behind Stop
    /// Serving cannot apply after the reverts.
    func run() async throws(Failure) {
        await gate.acquire()
        defer { gate.release() }
        let revertFailure = await revertRecorded()
        if revertFailure == .job(.noAnswer) { throw .job(.noAnswer) }
        if let agent { try await unregister(agent) }
        if let revertFailure { throw revertFailure }
        if let helper { try await unregister(helper) }
    }

    /// An enabled helper reverts every allowlisted fix, whatever the ledger
    /// says (a lost ledger must not leave a setting changed). Otherwise the
    /// ledger decides: recorded fixes and a helper awaiting approval keep the
    /// helper; nothing recorded needs no helper; recorded fixes with no
    /// helper registered keep their entries and say so.
    /// Nil when nothing is left to restore, else the failure.
    private func revertRecorded() async -> Failure? {
        let recorded = await ledger.load()
        let status: SMAppService.Status?
        do { status = try await helper?.status() } catch { return .job(error) }
        switch status {
        case .enabled:
            break
        case .requiresApproval:
            return recorded.toRevert.isEmpty ? nil : .revert(ServerHealthFixer.reject(for: .job(.requiresApproval)))
        default:
            // No helper is registered: none can revert; the ledger keeps its entries.
            return recorded.toRevert.isEmpty ? nil : .notRestored
        }
        var failure: String?
        for fix in ServerFix.allCases {
            do throws(ServerHelperClient.Failure) {
                try await revert(fix)
            } catch {
                if error == .job(.noAnswer) { return .job(.noAnswer) }
                guard case let .refused(reason) = error, reason == ServerHelperService.nothingToRevert else {
                    failure = failure ?? ServerHealthFixer.reject(for: error)
                    continue
                }
            }
            // Only a revert that succeeded, or found nothing to revert, clears its entry.
            try? await ledger.clear(fix)
        }
        // An unreadable ledger is emptied after a clean full revert; a foreign
        // one keeps the ids this build cannot revert.
        if failure == nil, recorded == .unknown { try? await ledger.reset() }
        return failure.map(Failure.revert)
    }

    private func unregister(_ job: ServerJob) async throws(Failure) {
        do { try await job.unregister() } catch { throw .job(error) }
    }
}
