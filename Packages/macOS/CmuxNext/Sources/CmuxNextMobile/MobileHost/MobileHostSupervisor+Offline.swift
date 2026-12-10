import CmuxNextWakeups
import Foundation

/// The ``MobileHostSupervisor/goingOffline(_:)`` calls waiting for hostd's `went_offline`, and their time limits.
struct MobileHostOfflineWaits {
    var waiters: [UInt64: (reason: MobileHostOfflineReason, continuation: CheckedContinuation<Bool, Never>)] = [:]
    var timeouts: [UInt64: DemandTimer] = [:]
    var next: UInt64 = 0
}

/// Why a Mac is offline (cmux-next-ios/PROTOCOL.md): before the app lets hostd go for a reason it knows, hostd
/// says it on its signaling socket, so phones say "cmux isn't open", "asleep", "iPhone connections are off" or
/// "signed out" instead of only "offline".
extension MobileHostSupervisor {
    /// The longest ``goingOffline(_:)`` waits: over hostd's own wait for the service (`host.rs` `OFFLINE_WAIT`,
    /// 250 ms), so a kept word is heard, and short enough for a quit.
    public static let offlineWait: Duration = .milliseconds(300)

    /// Tells the running hostd why this Mac goes offline, which it says on its signaling socket, and waits at most
    /// ``offlineWait`` for its answer. True once the service kept it; false at once with no hostd, and false with no
    /// socket open, an older service or no answer in time. hostd keeps running: the caller stops it next (or, for
    /// sleep, the Mac sleeps with its socket half open).
    @discardableResult
    public func goingOffline(_ reason: MobileHostOfflineReason) async -> Bool {
        guard let process else { return false }
        let id = offlineWaits.next
        offlineWaits.next &+= 1
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            offlineWaits.waiters[id] = (reason, continuation)
            guard process.send(MobileHostLaunch.goingOfflineLine(reason)) else {
                resolveOffline(id, noted: false)
                return
            }
            let timeout = DemandTimer(owner: "MobileHostSupervisor.goingOffline", clock: clock)
            offlineWaits.timeouts[id] = timeout
            timeout.schedule(after: Self.offlineWait) { [weak self] in
                await self?.resolveOffline(id, noted: false)
            }
        }
    }

    /// hostd's `went_offline`: every wait for that reason ends with it.
    func wentOffline(_ reason: MobileHostOfflineReason, noted: Bool) {
        for (id, waiter) in offlineWaits.waiters where waiter.reason == reason { resolveOffline(id, noted: noted) }
    }

    /// hostd exited or was stopped: every wait ends now, not kept.
    func endOfflineWaits() {
        for id in Array(offlineWaits.waiters.keys) { resolveOffline(id, noted: false) }
    }

    private func resolveOffline(_ id: UInt64, noted: Bool) {
        offlineWaits.timeouts.removeValue(forKey: id)?.cancel()
        offlineWaits.waiters.removeValue(forKey: id)?.continuation.resume(returning: noted)
    }
}
