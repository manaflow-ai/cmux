import Foundation
#if canImport(OSLog)
import OSLog
#endif

private let authLog = Logger(subsystem: "ai.manaflow.cmux", category: "auth")

extension AuthCoordinator {
    /// Signs this launch in with a session the token store adopted after the launch restore gave up on it.
    ///
    /// The launch restore reads the store within ``AuthTimeouts/sessionRestore`` (8 s). A store that waits on
    /// another app for its first session (cmux NIGHTLY's consent alert, which takes a person longer than that to
    /// read) answers after the restore settled signed out, and nothing else runs the restore again on macOS: the
    /// tokens sat in the store until the next launch. Whoever hands the store that session calls this: it waits
    /// for the launch restore, and when the launch is still signed out it checks the stored session again, as
    /// a launch that found it would. The session follows the person's own answer, so the timed-out probe's damper
    /// does not hold this check back (``supersedeTimedOutAuthPhases()``). The restore's bound is unchanged.
    /// Signed in already (the store answered in time, or the person signed in another way): nothing to do.
    public func restoreAdoptedSession() async {
        await awaitBootstrapped()
        guard !isAuthenticated, !launch.clearAuthRequested else { return }
        authLog.info("A session arrived after the launch restore settled signed out; checking it again")
        await supersedeTimedOutAuthPhases()
        await checkExistingSession()
    }
}
