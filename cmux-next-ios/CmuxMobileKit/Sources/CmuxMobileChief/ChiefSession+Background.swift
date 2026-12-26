import CmuxConversationCore
import CmuxMobileNotifications
import Foundation

/// Chief while the app is away: what a background wake reads and waits for, and the messages the
/// phone has only from their notifications.
extension ChiefSession {
    /// The newest message this phone has of the Chief that shows (0: none).
    /// The store's own, not ``newestSeq``, which follows it a moment later.
    public var newestKnownSeq: Int { store.newestLoaded.last { $0.seq != nil && !$0.isScheduled }?.seq ?? 0 }

    /// Reads Chief's new messages over the backend attached now and waits until they are on this
    /// phone: in the open store, and on disk (a launch after iOS ended the app reads them there).
    /// A link replaced meanwhile starts the read again on its own (``use(_:identity:)``), and the
    /// wait covers that one too. `wait` waits for a condition,
    /// at most a duration, and ends early when the wake is over. Nil: not read within `budget`.
    public func readNewMessages(within budget: Duration,
                                wait: @MainActor (Duration, @escaping @MainActor () -> Bool) async -> Bool) async -> ConversationHistorySyncReport? {
        guard let historySync, let key = chiefTarget else { return nil }
        // Always a read of its own: the connection's page, and a sync from before the app was
        // suspended, may be older than what Chief said since.
        syncHistory(fresh: true)
        guard await wait(budget, { !historySync.isSyncing(key) }), let report = historySync.reports[key] else { return nil }
        // The open store reads its own page: the conversation is drawn from it when the app opens.
        let newest = report.range?.newestSeq ?? 0
        _ = await wait(min(budget, .seconds(3)), { [weak self] in (self?.newestSeq ?? newest) >= newest })
        await transcriptCache?.flushed()
        return report
    }

    /// Shows messages that reached this phone only as notifications under the kept transcript of
    /// their Mac's Chief, until the Mac's own copies arrive (``ConversationStore/showNotified(_:)``).
    public func showNotified(_ messages: [ShownChiefMessages.Message]) {
        notifiedMessages = Dictionary(grouping: messages, by: { $0.mac.lowercased() }).mapValues { rows in
            rows.sorted { $0.postedAt < $1.postedAt }.map { row in
                ConversationMessage(id: "push:\(row.eventID)", seq: nil, clientMessageID: nil, senderID: identity.chiefID,
                                    sentAt: row.postedAt, text: row.text)
            }
        }
        offerNotified()
    }

    /// Gives the store what is held for the Mac whose Chief shows now.
    func offerNotified() {
        guard let macID, chiefTarget == "mac:\(macID)", let rows = notifiedMessages[macID.lowercased()] else { return }
        store.showNotified(rows)
    }
}
