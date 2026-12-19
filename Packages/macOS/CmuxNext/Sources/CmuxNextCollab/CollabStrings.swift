import Foundation

/// Localized copy for the isolated Teams & Collaboration module (`Resources/Localizable.xcstrings`).
nonisolated enum CollabStrings {
    static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, bundle: .localizedModule)
    }

    static var pageTitle: String { text("collab.page.title", "Teams") }
    static var personalWorkspacesTooltip: String { text("collab.rail.personal", "Personal local & remote workspaces") }
    static var refreshTooltip: String { text("collab.header.refresh", "Refresh workspaces and channels") }
    static var sectionSharedWorkspaces: String { text("collab.section.sharedWorkspaces", "Shared Remote Workspaces") }
    static var sectionChannels: String { text("collab.section.channels", "Channels") }
    static var sectionPresence: String { text("collab.section.presence", "Teammates") }
    static var sectionPrivateLocal: String { text("collab.section.privateLocal", "Private Local Workspaces") }
    static var localPrivacyFooter: String { text("collab.footer.localPrivate", "Local workspaces stay private on this Mac.") }
    static var noTerminalAccessBadge: String { text("collab.header.noTerminalAccess", "Chat & metadata only · No terminal access") }
    static var openInCmux: String { text("collab.action.openInCmux", "Open Remote") }
    static var shareWorkspace: String { text("collab.action.share", "Share…") }
    static var newChannel: String { text("collab.action.newChannel", "New Channel") }
    static var send: String { text("collab.action.send", "Send") }
    static var cancel: String { text("collab.action.cancel", "Cancel") }
    static var create: String { text("collab.action.create", "Create") }
    static var revoke: String { text("collab.action.revoke", "Revoke") }
    static var dismiss: String { text("collab.action.dismiss", "Dismiss") }
    static var backToPersonal: String { text("collab.action.backToPersonal", "Back to Local Workspaces") }
    static var shareSelection: String { text("collab.action.shareSelection", "Share Focus") }
    static var loadEarlier: String { text("collab.timeline.loadEarlier", "Load earlier messages") }
    static var composerPlaceholder: String { text("collab.composer.placeholder", "Message channel…") }
    static var composerViewerOnly: String { text("collab.composer.viewerOnly", "View-only access — editors and owners can post.") }
    static var composerRevoked: String { text("collab.composer.revoked", "Access to this workspace was revoked.") }
    static var statusConnected: String { text("collab.status.connected", "Connected") }
    static var statusConnecting: String { text("collab.status.connecting", "Connecting…") }
    static var statusReconnecting: String { text("collab.status.reconnecting", "Reconnecting…") }
    static var statusRevoked: String { text("collab.status.revoked", "Access Revoked") }
    static var statusOffline: String { text("collab.status.offline", "Offline") }
    static var presenceOnline: String { text("collab.presence.online", "Online") }
    static var presenceAway: String { text("collab.presence.away", "Away") }
    static var presenceOffline: String { text("collab.presence.offline", "Offline") }
    static var emptyTitleNoWorkspaces: String { text("collab.empty.noWorkspaces.title", "No shared remote workspaces yet") }
    static var emptyBodyNoWorkspaces: String {
        text("collab.empty.noWorkspaces.body", "Explicitly share a remote workspace with teammates to collaborate in channels. Your local workspaces stay private on this Mac.")
    }
    static var emptyTitleRevoked: String { text("collab.empty.revoked.title", "Workspace access revoked") }
    static var emptyBodyRevoked: String {
        text("collab.empty.revoked.body", "Your membership for this shared remote workspace ended. Live updates are disconnected and history is no longer accessible.")
    }
    static var emptyTitleNoMessages: String { text("collab.empty.noMessages.title", "Start the conversation") }
    static var emptyBodyNoMessages: String {
        text("collab.empty.noMessages.body", "Messages and collaboration updates stay scoped to this explicitly shared remote workspace.")
    }
    static var shareSheetTitle: String { text("collab.shareSheet.title", "Share Remote Workspace") }
    static var shareSheetSubtitle: String {
        text("collab.shareSheet.subtitle", "Grants access to channels and collaboration events only. Never grants terminal, command, file-system, or secret access.")
    }
    static var shareSheetUserPlaceholder: String { text("collab.shareSheet.userPlaceholder", "Teammate user ID (e.g. user_b)") }
    static var shareSheetGrant: String { text("collab.shareSheet.grant", "Grant Access") }
    static var shareSheetActiveMembers: String { text("collab.shareSheet.activeMembers", "Explicit Shares") }
    static var shareSheetNoMembers: String { text("collab.shareSheet.noMembers", "No teammates shared yet.") }
    static var roleOwner: String { text("collab.role.owner", "Owner") }
    static var roleEditor: String { text("collab.role.editor", "Editor") }
    static var roleViewer: String { text("collab.role.viewer", "Viewer") }
    static var newChannelTitle: String { text("collab.newChannel.title", "New Channel") }
    static var newChannelPlaceholder: String { text("collab.newChannel.placeholder", "channel-name") }
    static var deliverySending: String { text("collab.delivery.sending", "Sending…") }
    static var deliveryFailed: String { text("collab.delivery.failed", "Not delivered") }
    static var privateBadge: String { text("collab.badge.private", "Private") }
    static var sharedWord: String { text("collab.summary.shared", "Shared") }
    static var onlineWord: String { text("collab.summary.online", "Online") }
    static var epochWord: String { text("collab.summary.epoch", "Epoch") }

    static func roleLabel(_ role: CollabWorkspaceRole) -> String {
        switch role {
        case .owner: roleOwner
        case .editor: roleEditor
        case .viewer: roleViewer
        }
    }

    static func presenceLabel(_ state: CollabPresenceState) -> String {
        switch state {
        case .online: presenceOnline
        case .away: presenceAway
        case .offline: presenceOffline
        }
    }

    static func composerPlaceholder(for channel: CollabChannel) -> String {
        String(
            localized: "collab.composer.messageChannel",
            defaultValue: "Message \(channel.displayName)…",
            bundle: .localizedModule
        )
    }

    static func workspaceSubtitle(role: CollabWorkspaceRole, epoch: Int) -> String {
        "\(roleLabel(role)) · \(epochWord) \(epoch) · \(noTerminalAccessBadge)"
    }

    static func teamSummary(sharedCount: Int, onlineCount: Int) -> String {
        "\(sharedWord): \(sharedCount) · \(onlineWord): \(onlineCount)"
    }
}
