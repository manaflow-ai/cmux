import CmuxNextDaemon
import Foundation

/// Removing a machine (Forget Machine, a server leaving the team directory) takes its session record and personal
/// organization out of this home daemon. A record left behind brings the machine back at the next launch, so the
/// caller learns whether it went: false for no home daemon (once startup ends), one without profiles, a failed request.
extension DaemonService {
    @discardableResult
    public func forgetRecord(_ sessionID: String) async -> Bool {
        // A cold launch can remove a machine before the home daemon answers: wait for it rather than skip.
        guard let home = await connectionOnceStarted() else {
            logger.error("forget-session \(sessionID, privacy: .public): no home daemon")
            return false
        }
        guard supports(DaemonCapability.profiles.rawValue) else {
            logger.error("forget-session \(sessionID, privacy: .public): the home daemon has no profiles")
            return false
        }
        do {
            _ = try await home.forgetSession(sessionID, force: true)
            return true
        } catch {
            logger.error("forget-session \(sessionID, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }
}
