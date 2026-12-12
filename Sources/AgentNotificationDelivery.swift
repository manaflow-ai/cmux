import CmuxSettings
import CmuxNotifications
import Foundation

/// Applies agent notification policy and publishes accepted events through the shared mutation bus.
struct AgentNotificationDelivery: Sendable {
    private let permissionEnabled: Bool
    private let turnMode: AgentTurnCompleteMode
    private let idleEnabled: Bool

    init(defaults: UserDefaults = .standard) {
        let catalog = NotificationsCatalogSection()
        self.permissionEnabled = catalog.agentPermissionPrompt.value(in: defaults)
        self.turnMode = AgentTurnCompleteMode(
            rawValue: catalog.agentTurnComplete.value(in: defaults)
        ) ?? .whenIdle
        self.idleEnabled = catalog.agentIdleReminder.value(in: defaults)
    }

    /// Gates and enqueues the same notification event for hooks and PTY prompt detectors.
    /// `agentKind`/`isSubagent` are informational agent-event context forwarded
    /// to the user's notification-policy hooks; they never affect the gate.
    @discardableResult
    func enqueue(
        workspaceID: UUID,
        surfaceID: UUID,
        title: String,
        subtitle: String,
        body: String,
        category: AgentNotifyCategory?,
        pending: Bool,
        soundContext: NotificationSoundOverrideContext? = nil,
        agentKind: String? = nil,
        isSubagent: Bool? = nil,
        correlationKey: String? = nil,
        sessionId: String? = nil,
        coalesces: Bool = false
    ) -> Bool {
        guard allows(category: category, pending: pending) else { return false }
        // Finished-turn notices remain visible and participate in policy/hooks, but
        // do not make an audible alert. Apply this at the shared delivery boundary
        // so every producer (journal, prompt detection, and in-app sessions) agrees.
        let effectiveSoundContext = category == .turnComplete ? nil : soundContext
        TerminalMutationBus.shared.enqueueNotification(
            tabId: workspaceID,
            surfaceId: surfaceID,
            title: title,
            subtitle: subtitle,
            body: body,
            replyShape: TerminalNotificationReplyShape.forAgentCategory(wire: category?.rawValue),
            agent: Self.agentContext(
                category: category,
                pending: pending,
                agentKind: agentKind,
                isSubagent: isSubagent,
                sessionId: sessionId
            ),
            soundContext: effectiveSoundContext,
            correlationKey: correlationKey,
            coalesces: coalesces
        )
        return true
    }

    /// Whether a turn completion with background work still pending is
    /// delivered when it happens (Agent Finished "Always").
    var deliversPendingCompletions: Bool { turnMode == .always }

    func allows(category: AgentNotifyCategory?, pending: Bool) -> Bool {
        guard let category else { return true }
        return agentNotificationShouldDeliver(category: category, pending: pending,
            permissionEnabled: permissionEnabled, turnMode: turnMode, idleEnabled: idleEnabled)
    }

    /// Builds the hook-facing agent context, or `nil` for untagged legacy
    /// notifications so their hook input stays byte-identical to before.
    static func agentContext(
        category: AgentNotifyCategory?,
        pending: Bool,
        agentKind: String?,
        isSubagent: Bool?,
        sessionId: String? = nil
    ) -> TerminalNotificationPolicyAgentContext? {
        guard category != nil || agentKind != nil || isSubagent != nil else {
            return nil
        }
        return TerminalNotificationPolicyAgentContext(
            kind: agentKind,
            category: category?.rawValue,
            pending: category == nil ? nil : pending,
            isSubagent: isSubagent,
            sessionId: sessionId
        )
    }
}
