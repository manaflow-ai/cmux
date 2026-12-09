import CmuxRemoteSession
import Foundation

/// A full-history load is a pane seed on the shared stream, so like the other seeds the
/// channel forwards it, and the delivery that says whether its rows painted, unchanged.
@MainActor
extension RemoteTmuxSessionChannel {
    func reseedPaneWithFullHistory(paneId: Int) async -> RemoteTmuxFullHistorySeedOutcome {
        await underlying.reseedPaneWithFullHistory(paneId: paneId)
    }

    func holdPaneSeedDelivery(_ deliveryID: UUID) { underlying.holdPaneSeedDelivery(deliveryID) }

    func settlePaneSeedDelivery(_ deliveryID: UUID, painted: Bool) {
        underlying.settlePaneSeedDelivery(deliveryID, painted: painted)
    }
}
