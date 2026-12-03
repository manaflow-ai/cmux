import CmuxDomain
import CmuxMobileLive
import CmuxMobileModel
import Foundation
import Observation

/// `MacDirectory` over the old store's Macs (`AppStore.activeTeam`, kept live by the coordinator
/// from the service's presence) and the coordinator's link to each (`macAccess`, `linkTrouble`,
/// `AppStore.macConnection`).
///
/// The Macs are the active team's, the account's own (a teammate's Mac is listed by the service
/// but never dialed, so it is not here).
@MainActor
@Observable
final class LiveMacDirectory: MacDirectory {
    private(set) var macs: [Mac] = []
    private(set) var phase: LoadPhase = .loading

    @ObservationIgnored private let store: AppStore
    @ObservationIgnored private let coordinator: LiveCoordinator?
    @ObservationIgnored private var tracking: Tracking?

    init(store: AppStore, coordinator: LiveCoordinator?) {
        self.store = store
        self.coordinator = coordinator
        tracking = Tracking { [weak self] in self?.mirror() }
    }

    func stop() {
        tracking?.cancel()
        tracking = nil
    }

    private func mirror() {
        let listed = (store.activeTeam?.listedMacs ?? []).filter { coordinator?.canLink(macID: $0.id) ?? true }
        let mapped = listed.map { Mac(id: $0.id, name: $0.name, link: link(to: $0), lastSeen: $0.lastSeenAt) }
        if macs != mapped { macs = mapped }

        let next: LoadPhase
        if coordinator != nil, store.teamDataState == .failed {
            next = .failed(UserFacingError(title: "Couldn't load your Macs", message: "Check your connection and try again."))
        } else if coordinator != nil, mapped.isEmpty, store.awaitsAccountData {
            next = .loading
        } else {
            next = .loaded
        }
        if phase != next { phase = next }
    }

    /// The phone's link to one Mac: the Mac's answer about this phone first (asking, refused),
    /// then what the old layer's own reachability rule says of its presence and link.
    private func link(to mac: MacDevice) -> MacLink {
        guard let coordinator else { return mac.isOnline ? .connected : .offline }
        let connection = store.macConnection[mac.id]
        let reach = MacReachability.resolve(mac: mac, connection: connection, failure: store.macFailure[mac.id],
                                            live: store.tracksMacData, phoneOffline: store.isOffline)
        if case .offline = reach { return .offline }
        switch coordinator.macAccess[mac.id] {
        case .asking?: return .waitingForApproval
        case .refused?: return .trouble("This Mac didn't allow this iPhone")
        case let .failed(reason, _)?: return .trouble(reason)
        case .allowed?, nil: break
        }
        switch reach {
        case .connected:
            // The link is up; the Mac serves this phone once it has allowed it.
            return coordinator.macAccess[mac.id] == .allowed ? .connected : .connecting
        case .connecting:
            return coordinator.linkTrouble(macID: mac.id) == .unreachable ? .trouble("Can't reach this Mac") : .connecting
        case .notConnected:
            // Online with no link yet: dialing when the phone holds a link to it, else one Mac
            // too many for the links this phone keeps at once.
            return coordinator.isLinked(macID: mac.id) ? .connecting : .trouble("Not connected")
        case .offline:
            return .offline
        case .slow, .noAnswer, .serviceDown, .authRequired, .notAllowed, .tailscale, .phoneOffline:
            // The old layer's one short line for the state ("Online · Didn't answer").
            return .trouble(reach.statusText(now: Date()))
        }
    }

    /// Looks again: a failed load starts over, and each Mac in trouble is dialed or asked again.
    /// The service's presence keeps the list itself current, so there is nothing else to read.
    func refresh() async {
        guard let coordinator else { return }
        if store.teamDataState == .failed {
            coordinator.retry()
        } else {
            for mac in macs {
                if case .trouble = mac.link { coordinator.retry(macID: mac.id) }
            }
        }
        // The answer shows in `macs` and `phase` as it comes; a caller waits for the load only.
        _ = await waitUntil(timeout: .seconds(10)) { [store] in store.teamDataState != .loading }
    }

    func remove(_ id: Mac.ID) async throws(UserFacingError) {
        guard let coordinator else { throw UserFacingError.notAvailableYet("Removing a Mac") }
        let name = macs.first { $0.id == id }?.name ?? "the Mac"
        do {
            // The account's device list forgets the Mac: it leaves every list, its link closes,
            // and this phone forgets the Mac's identity, so a Mac added again pairs anew.
            try await coordinator.removeDevice(id: id)
        } catch {
            throw UserFacingError(title: "Couldn't remove \(name)", message: OldErrorWords.message(error))
        }
    }
}
