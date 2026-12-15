#if os(iOS)
import CmuxMobileModel
import Foundation
import OSLog

/// Starting cmux on an offline Mac from this phone (PROTOCOL.md "Starting cmux from a phone"): the Mac
/// lists say which Macs' standby helpers are connected; Start cmux signs a wake with this phone's identity
/// key and the service forwards it to that helper, which checks it and opens cmux in the background.
extension LiveCoordinator {
    /// Lets the offline empty state ask for a start (`AppStore.startMac`).
    func serveMacStarts() {
        store.startMac = { [weak self] macID in self?.startMac(macID) }
    }

    /// The Mac list or presence said where each Mac stands: whether its helper is connected, and whether
    /// it came online (its start is done). Online is read as everywhere else (``MacPresenceReading``): a Mac
    /// listed online that said it sleeps has not come online.
    func noteStandby(_ macs: [LiveAPI.Mac]) {
        for mac in macs {
            store.macStarts.listed(mac.deviceId, standby: mac.standby == true, online: mac.reading.isOnline)
        }
    }

    /// Asks `macID` to start cmux. It stays "Starting" until the Mac comes online (presence), the Mac
    /// refuses, or ``MacStarts/patience`` passes. A request that does not get through is sent again on its own
    /// (``MacStarts/retryDelay(after:jitter:)``), each time freshly signed with a new nonce: it reached no Mac, so
    /// nothing started.
    func startMac(_ macID: String) {
        guard let pairing else {
            let start = store.macStarts.begin(macID)
            store.macStarts.answered(macID, start: start, failure: .refused("not_paired"))
            return
        }
        let start = store.macStarts.begin(macID)
        let (api, store) = (api, store)
        let log = Logger(subsystem: "dev.cmux.mobile", category: "mac-start")
        // task-owner: one request per Start cmux tap (plus its bounded retries), then one patience wait; a later tap
        // supersedes it (its id)
        Task {
            var failure: MacStarts.Failure?
            var attempt = 0
            while true {
                let wake = MacWake.now(macID: macID, phoneID: pairing.phoneID)
                do {
                    let signature = try pairing.keys.signIdentity(wake.message)
                    let reply = try await api.wakeMac(wake, signature: signature)
                    log.info("start answered \(reply.result, privacy: .public) \(reply.reason ?? "", privacy: .public)")
                    failure = reply.failure
                } catch {
                    log.error("start failed: \(String(describing: error), privacy: .public)")
                    failure = MacWake.failure(error)
                }
                attempt += 1
                guard failure == .unreachable, store.macStarts.isCurrent(macID, start: start),
                      let delay = MacStarts.retryDelay(after: attempt, jitter: .random(in: 0.5...1.5)) else { break }
                try? await Task.sleep(for: delay)
                guard store.macStarts.isCurrent(macID, start: start) else { return }
            }
            store.macStarts.answered(macID, start: start, failure: failure)
            guard failure == nil else { return }
            try? await Task.sleep(for: MacStarts.patience)
            store.macStarts.timedOut(macID, start: start)
        }
    }
}
#endif
