public import CmuxNextDaemon
import Foundation

/// The person's reads of this daemon's tabs (``TabReads``): shown at once and sent until the daemon answers, so a
/// daemon that is down, reconnecting or still restoring never brings a read dot back. A teardown of this service
/// ends them; a daemon of another generation, or the tab leaving the tree, rolls them back (``TabReads``).
extension DaemonService {
    /// Reads `tab`'s unread notification (``TabReads/readNotification(of:alive:answered:_:)``); `answered` gets the
    /// daemon's reply. A tab with no marker to read is acknowledged once, as before.
    public func readNotification(of tab: TabModel,
                                 answered: @escaping @MainActor (AckTabNotificationsRequest.Response) -> Void = { _ in }) {
        let start = shutdowns
        let sent = reads.readNotification(of: tab, generation: store.generation, alive: { [weak self] in self?.shutdowns == start }, current: store.holdsRead(of: tab),
                                          answered: answered) { [weak self] surface in
            guard let self else { throw CancellationError() }
            // The surface is the store's tree's number: sent on that tree's transport only.
            guard let stamp = try store.liveTreeStamp() else {
                return try await perform("ack-tab-notifications") { try await $0.acknowledgeNotifications(of: surface) }
            }
            return try await perform("ack-tab-notifications") { try await $0.acknowledgeNotifications(of: surface, on: stamp) }
        }
        guard sent == nil, tab.readingNotification == nil else { return }
        let surface = tab.surface
        send("ack-tab-notifications") { connection in
            let reply = try await connection.acknowledgeNotifications(of: surface)
            await answered(reply)
        }
    }

    /// Sets or clears `tab`'s Mark as Unread on its record (`resource`), serialized per tab until answered.
    public func setMarkedUnread(_ marked: Bool, of tab: TabModel, resource: ResourceID) {
        let start = shutdowns
        reads.setMarkedUnread(marked, of: tab, alive: { [weak self] in self?.shutdowns == start }, current: store.holdsRead(of: tab)) { [weak self] value in
            guard let self else { throw CancellationError() }
            try await perform("tab.update") { try await $0.state.updateTabRecord(resource, markedUnread: value) }
        }
    }

    /// Clears `tab`'s Mark as Unread on its record (`resource`), sent until answered.
    public func clearMarkedUnread(of tab: TabModel, resource: ResourceID) {
        setMarkedUnread(false, of: tab, resource: resource)
    }

    /// Clears the agent's mark `request` on `tab`'s record (`resource`), sent until answered.
    public func clearAttention(_ request: TabAttention, of tab: TabModel, resource: ResourceID) {
        let start = shutdowns
        reads.clearAttention(request, of: tab, alive: { [weak self] in self?.shutdowns == start }, current: store.holdsRead(of: tab)) { [weak self] in
            guard let self else { throw CancellationError() }
            try await perform("tab.update") { try await $0.state.updateTabRecord(resource, attentionRequestID: request.requestID) }
        }
    }
}
