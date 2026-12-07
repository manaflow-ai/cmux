import CmuxNextActions
public import CmuxNextDaemon
public import CmuxNextDaemonService

/// Mark Tab Unread (`tab-mark-unread-v1`): a durable flag on the tab record in
/// the daemon (`tab.update {marked_unread}`), apart from notification markers,
/// so any tab can be marked whether or not it has a notification. Every client
/// shows it as the tab's unread dot (and the workspace row's dot); a client
/// clears it when the person views the tab (``entered(_:previous:)``).
@MainActor
public struct TabUnreadMark {
    public init() {}
    /// What a toggle does to a tab.
    public enum Step: Equatable {
        /// The tab shows unread (a notification, the mark, or both): read it.
        case read
        /// The tab shows read: mark it unread.
        case markUnread
    }

    /// The toggle's step for a tab that shows `showsUnread`.
    public static func step(showsUnread: Bool) -> Step { showsUnread ? .read : .markUnread }

    /// Sets or clears the mark through `daemon`, the one whose tree holds the
    /// tab. A clear on a daemon without the capability does nothing (it has no
    /// mark to clear); a mark there throws the missing-capability message.
    public static func set(_ marked: Bool, tab: TabModel, daemon: DaemonService) throws {
        guard daemon.supports(DaemonCapability.tabMarkUnread.rawValue), daemon.store.servesStateResources,
              let resource = tab.resourceID else {
            guard marked else { return }
            throw ActionFailure(message: daemon.missingCapabilityMessage(DaemonCapability.tabMarkUnread.rawValue))
        }
        // A read: shown now and kept while the daemon is down or restoring; only its refusal rolls it back.
        guard marked else { return daemon.clearMarkedUnread(of: tab, resource: resource) }
        // Shown now; the record's echo confirms it, a refused write rolls it back.
        tab.expectMarkedUnread(marked)
        daemon.send("tab.update", onFailure: { _ in tab.dropExpectedMarkedUnread(marked) }) {
            try await $0.state.updateTabRecord(resource, markedUnread: marked)
        }
    }

    /// Mark as Read on a tab an agent marked (tab-attention-v1) drops that mark too: the person
    /// saw what the agent asked. A daemon without conditional-clear support refuses rather than
    /// risking an unconditional delayed clear.
    public static func clearAttention(tab: TabModel, daemon: DaemonService) throws {
        guard daemon.supports(DaemonCapability.tabAttentionRequestID.rawValue), daemon.store.servesStateResources else {
            throw ActionFailure(message: daemon.missingCapabilityMessage(DaemonCapability.tabAttentionRequestID.rawValue))
        }
        guard let resource = tab.resourceID, let request = tab.expectAttentionClear() else { return }
        daemon.clearAttention(request, of: tab, resource: resource)
    }

    /// The ids of `viewed` tabs that `previous` did not hold: the tabs that came
    /// into view. A tab marked while the person looks at it keeps the mark
    /// until it leaves view and comes back, as a chat marked unread does.
    public static func entered(_ viewed: [String], previous: Set<String>) -> [String] {
        viewed.filter { !previous.contains($0) }
    }
}
