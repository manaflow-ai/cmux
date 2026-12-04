import CmuxNextWakeups
import Foundation

/// I29: a signed-out Mac says so before its host stops (PROTOCOL.md "Signed-out Mac").
extension MobileHostSupervisor {
    /// hostd's exit status after the app said its account was signed out (`host.rs` `EXIT_SIGNED_OUT`).
    static let exitSignedOut: Int32 = 80
    static let signedOutReason = "signed-out"

    /// The account ended on its own (revoked or expired, not the person's sign-out): hostd says `signed_out`
    /// on its signaling socket, so phones show this Mac signed out instead of "Last seen" (PROTOCOL.md
    /// "Signed-out Mac"), and exits. Waits at most `within` for hostd's answer; the caller stops it after.
    /// - Returns: Whether the frame reached the service (false: no hostd, no socket, or no answer in time).
    @discardableResult
    public func signOff(within: Duration = .seconds(3)) async -> Bool {
        guard let process else { return false }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            signOffWaiters.append(continuation)
            guard process.send(MobileHostLaunch.signedOutLine) else {
                resolveSignOff(sent: false)
                return
            }
            guard signOffTimer == nil else { return }
            let timer = DemandTimer(owner: "MobileHostSupervisor.signOff")
            signOffTimer = timer
            timer.schedule(after: within) { [weak self] in
                await self?.resolveSignOff(sent: false)
            }
        }
    }

    func resolveSignOff(sent: Bool) {
        signOffTimer?.cancel()
        signOffTimer = nil
        let waiters = signOffWaiters
        signOffWaiters.removeAll()
        if !waiters.isEmpty {
            logger.notice("cmux-mobile-host signed off (signed_out sent=\(sent, privacy: .public))")
        }
        waiters.forEach { $0.resume(returning: sent) }
    }

    /// hostd exited 80 after its sign-off: it stays stopped until an account signs in (the iPhone host
    /// starts a new run then); a restart would come online with the old account and clear the phone's mark.
    func signedOffAndStopped() {
        logger.notice("the account was signed out; cmux-mobile-host stays stopped")
        resolveSignOff(sent: false)
        publish { $0.reset(to: .off) }
    }
}
