public import CmuxHomeCore
public import CmuxNextDesignTokens

nonisolated extension HomeTunables {
    /// Shows the top-left Chats sidebar toggle and Compose buttons in Home (`HomeChatColumnView`,
    /// `HomeSidebarSplitView`), and allows opening the inner conversation list. Off by default
    /// (Lawrence 2026-12-05: remove the top-left buttons for now; toggleable in Debug Settings).
    public static let topLeftButtons = Tunable<Bool>.toggle(
        "home.topLeftButtons", section, "Top-left Chats and Compose buttons",
        help: "Shows the Chats toggle and New Message compose buttons at the top-left of the Home chat, and allows opening the inner conversation list. Off (the default) hides both buttons and keeps the list folded.",
        default: false, code: "HomeTunables.topLeftButtons")

    /// Allows multiple Chiefs and creating new Chiefs (both by the person and by Chiefs via their
    /// `chiefs` tool). Off by default (Lawrence 2026-12-05: people have one Chief and Chiefs
    /// cannot make new Chiefs; toggleable in Debug Settings).
    public static let multipleChiefs = Tunable<Bool>.toggle(
        "home.multipleChiefs", section, "Multiple Chiefs and Chief creation",
        help: "Allows creating additional Chiefs and lets Chiefs create other Chiefs. Off (the default) limits Home to one Chief and blocks creating new Chiefs.",
        default: false, code: "HomeTunables.multipleChiefs")

    /// Enables group chats, DMs to other people, invites and channels in Messages. Off by default
    /// (Lawrence 2026-12-05: disable group chats and DMs to other people in Messages for now;
    /// toggleable in Debug Settings).
    public static let peopleMessaging = Tunable<Bool>.toggle(
        "home.peopleMessaging", section, "Group chats and DMs to other people",
        help: "Enables group chats, direct messages to other people, invites and channels in Messages. Off (the default) hides and disables them.",
        default: false, code: "HomeTunables.peopleMessaging")

    /// The three Home messaging/Chief debug toggles, registered beside ``all`` (`DebugSettingsService`).
    public static var messagingControls: [TunableDescriptor] {
        [topLeftButtons.descriptor, multipleChiefs.descriptor, peopleMessaging.descriptor]
    }
}

/// Pure policy helpers for ``HomeTunables/topLeftButtons``, ``HomeTunables/multipleChiefs``, and
/// ``HomeTunables/peopleMessaging``.
public nonisolated struct HomeMessagingPolicy {
    public nonisolated init() {}
    public static let multipleChiefsDisabledMessage = "Only one Chief is supported right now. Enable Multiple Chiefs in Debug Settings to create another."
    public static let peopleMessagingDisabledMessage = "Group chats and DMs to other people are disabled right now. Enable them in Debug Settings."

    public static func topLeftButtonsEnabled(in store: TunableStore = .shared) -> Bool {
        HomeTunables.topLeftButtons.value(in: store)
    }

    public static func multipleChiefsEnabled(in store: TunableStore = .shared) -> Bool {
        HomeTunables.multipleChiefs.value(in: store)
    }

    public static func peopleMessagingEnabled(in store: TunableStore = .shared) -> Bool {
        HomeTunables.peopleMessaging.value(in: store)
    }

    @MainActor public static func peopleUnavailable() -> String? {
        HomeTunables.peopleMessaging.value ? nil : peopleMessagingDisabledMessage
    }

    @MainActor public static func multipleChiefsUnavailable() -> String? {
        HomeTunables.multipleChiefs.value ? nil : multipleChiefsDisabledMessage
    }

    /// The participant id of the one Chief in `participants`; nil for none or several.
    public static func soleChief(of participants: [Participant]) -> String? {
        let chiefs = participants.filter(\.isChief)
        return chiefs.count == 1 ? chiefs[0].id.rawValue : nil
    }

    /// Filters `rows` to the conversations visible under the active multi-Chief and people-messaging
    /// toggles. When both are off, only the single main Chief stays visible.
    public static func visibleRows(
        _ rows: [InboxRow],
        mainChief: ConversationID?,
        multipleChiefs: Bool = HomeTunables.multipleChiefs.value,
        peopleMessaging: Bool = HomeTunables.peopleMessaging.value
    ) -> [InboxRow] {
        if multipleChiefs && peopleMessaging { return rows }
        var keptFallbackChief = false
        return rows.filter { row in
            if row.kind == .chief {
                if multipleChiefs { return true }
                if let mainChief { return row.id == mainChief }
                if !keptFallbackChief {
                    keptFallbackChief = true
                    return true
                }
                return false
            }
            return peopleMessaging
        }
    }

    /// Filters `contacts` (team members, DM connections, and Chiefs) under the active toggles.
    public static func visibleContacts(
        _ contacts: [HomeContact],
        multipleChiefs: Bool = HomeTunables.multipleChiefs.value,
        peopleMessaging: Bool = HomeTunables.peopleMessaging.value
    ) -> [HomeContact] {
        if multipleChiefs && peopleMessaging { return contacts }
        var keptFirstAgent = false
        return contacts.filter { contact in
            if contact.source == .agent {
                if multipleChiefs { return true }
                if !keptFirstAgent {
                    keptFirstAgent = true
                    return true
                }
                return false
            }
            return peopleMessaging
        }
    }
}
