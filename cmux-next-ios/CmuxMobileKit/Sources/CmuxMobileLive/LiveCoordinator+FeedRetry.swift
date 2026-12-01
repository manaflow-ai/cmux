#if os(iOS)
import CmuxMobileDesign
import CmuxMobileFeed
import Foundation

extension LiveCoordinator {
    /// Only currently reachable Macs participate; one sleeping Mac cannot hold
    /// back another. Structured children end with the Retry task on cancellation.
    public func reconnectFeeds() async {
        await reconnectFeeds { [weak self] macID in await self?.reconnectFeed(macID: macID) }
    }

    func reconnectFeeds(recover: @escaping @MainActor @Sendable (String) async -> Void) async {
        let eligible = (store.activeTeam?.macs ?? []).filter {
            canLink(macID: $0.id) && ($0.isOnline || sessions[$0.id]?.link.phase.isConnected == true)
        }
        await withTaskGroup(of: Void.self) { group in
            for mac in eligible {
                let id = mac.id
                group.addTask {
                    await recover(id)
                }
            }
        }
    }

    /// Reconnects one Mac for the Feed's Retry: a Mac whose link is up and served needs nothing;
    /// any other is dialed again, and this waits (bounded) until its link is served.
    public func reconnectFeed(macID: String) async {
        guard canLink(macID: macID), !Task.isCancelled else { return }
        if let session = sessions[macID], session.link.phase.isConnected, session.servedLink != nil { return }
        retry(macID: macID)
        guard let session = sessions[macID] else { return }
        _ = await waitUntil(within: .seconds(20)) { session.servedLink != nil }
    }
}
#endif
