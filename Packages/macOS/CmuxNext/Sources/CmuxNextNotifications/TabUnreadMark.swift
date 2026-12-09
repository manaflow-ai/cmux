package import CmuxNextDaemon
package import CmuxNextDaemonService

/// Mark Tab Unread (`tab-mark-unread-v1`): a durable flag on the tab record in
/// the daemon (`tab.update {marked_unread}`), apart from notification markers,
/// so any tab can be marked whether or not it has a notification. Every client
/// shows it as the tab's unread dot (and the workspace row's dot); a client
/// clears it when the person views the tab (``entered(_:previous:)``).
@MainActor
package struct TabUnreadMark {
    package init() {}
    /// What a toggle does to a tab.
    package enum Step: Equatable {
        /// The tab shows unread (a notification, the mark, or both): read it.
        case read
        /// The tab shows read: mark it unread.
        case markUnread
    }

    /// The toggle's step for a tab that shows `showsUnread`.
    package static func step(showsUnread: Bool) -> Step { showsUnread ? .read : .markUnread }

    /// Toggles `tab` on its owning `daemon`: reads every unread source when it shows unread
    /// (or rings for a finished turn), else marks it unread. Validates remote capabilities upfront
    /// so a mixed-version daemon never clears one source while refusing another.
    package static func toggle(
        _ tab: TabModel,
        daemon: DaemonService,
        hasFinishedRing: Bool,
        clearAgentFinished: () -> Void,
        acknowledge: () -> Void,
        noteMarkedWhileViewed: () -> Void
    ) throws {
        switch step(showsUnread: tab.showsUnread || hasFinishedRing) {
        case .read:
            if tab.hasUnread, !daemon.isLocal, !daemon.supports(DaemonCapability.notificationAck.rawValue) {
                throw ActionFailure(message: daemon.missingCapabilityMessage(DaemonCapability.notificationAck.rawValue))
            }
            if tab.attention != nil {
                guard daemon.supports(DaemonCapability.tabAttentionRequestID.rawValue), daemon.store.servesStateResources else {
                    throw ActionFailure(message: daemon.missingCapabilityMessage(DaemonCapability.tabAttentionRequestID.rawValue))
                }
            }
            if hasFinishedRing { clearAgentFinished() }
            if tab.hasUnread { acknowledge() }
            if tab.markedUnread { try set(false, tab: tab, daemon: daemon) }
            if tab.attention != nil { try clearAttention(tab: tab, daemon: daemon) }
        case .markUnread:
            if daemon.isLocal { clearAgentFinished() }
            try set(true, tab: tab, daemon: daemon)
            noteMarkedWhileViewed()
        }
    }

    /// Sets or clears the mark through `daemon`, the one whose tree holds the
    /// tab. A clear on a daemon without the capability does nothing (it has no
    /// mark to clear); a mark there throws the missing-capability message.
    package static func set(_ marked: Bool, tab: TabModel, daemon: DaemonService) throws {
        guard daemon.supports(DaemonCapability.tabMarkUnread.rawValue), daemon.store.servesStateResources,
              let resource = tab.resourceID else {
            guard marked else { return }
            throw ActionFailure(message: daemon.missingCapabilityMessage(DaemonCapability.tabMarkUnread.rawValue))
        }
        // Shown now and serialized per tab while the daemon is busy or restoring; only a refusal rolls it back.
        daemon.setMarkedUnread(marked, of: tab, resource: resource)
    }

    /// Mark as Read on a tab an agent marked (tab-attention-v1) drops that mark too: the person
    /// saw what the agent asked. A daemon without conditional-clear support refuses rather than
    /// risking an unconditional delayed clear.
    package static func clearAttention(tab: TabModel, daemon: DaemonService) throws {
        guard daemon.supports(DaemonCapability.tabAttentionRequestID.rawValue), daemon.store.servesStateResources else {
            throw ActionFailure(message: daemon.missingCapabilityMessage(DaemonCapability.tabAttentionRequestID.rawValue))
        }
        guard let resource = tab.resourceID, let request = tab.expectAttentionClear() else { return }
        daemon.clearAttention(request, of: tab, resource: resource)
    }

    /// The ids of `viewed` tabs that `previous` did not hold: the tabs that came
    /// into view. A tab marked while the person looks at it keeps the mark
    /// until it leaves view and comes back, as a chat marked unread does.
    package static func entered(_ viewed: [String], previous: Set<String>) -> [String] {
        viewed.filter { !previous.contains($0) }
    }
}

/// Tracks machine-qualified viewed tab keys for manual Mark Tab Unread dismissal.
/// Preserves keys across transient focus loss (app deactivate, Command Palette, sheet, sidebar)
/// so returning to the same tab never wipes its manual mark.
package struct ViewedTabMarks: Sendable {
    package private(set) var keys: Set<NotificationOwnerKey> = []

    package init() {}

    /// Bare tab ids currently tracked as viewed (for tests and diagnostics).
    package var ids: Set<String> { Set(keys.map(\.id)) }

    /// Advances attended state and returns the keys that newly entered view.
    /// When both `viewed` and `held` are empty (transient focus loss), returns empty without clearing `keys`.
    package mutating func advance(viewed: [NotificationOwnerKey], held: Set<NotificationOwnerKey> = []) -> Set<NotificationOwnerKey> {
        guard !viewed.isEmpty || !held.isEmpty else { return [] }
        let previous = keys.union(held)
        let current = Set(viewed).union(held)
        keys = current
        return current.subtracting(previous)
    }

    /// Marks `key` as already attended so returning focus to it does not immediately clear a fresh mark.
    package mutating func noteViewed(_ key: NotificationOwnerKey) {
        keys.insert(key)
    }
}
