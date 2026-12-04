/// When a banner shows what the agent said (its last message), named like macOS's own Show
/// Previews: `notifications.showPreviews` in cmux.json. Shared by the settings that store it, the
/// daemon notification that carries the message and the app that posts the banner.
public enum NotificationPreviews: String, Hashable, Sendable, CaseIterable, Codable {
    /// On the lock screen too.
    case always
    /// Not while the screen is locked (default).
    case whenUnlocked
    /// Never: the banner says where and what state, not what was said.
    case never

    #if os(macOS)
    /// Whether the login session's screen is locked now: ``ScreenLockWatch``'s kept value, read from the window
    /// server only until the watch's first read lands (a banner must not show a preview on a locked screen).
    public static var screenIsLocked: Bool {
        ScreenLockWatch.shared.locked ?? ScreenLockWatch.readSession() ?? false
    }
    #endif
}
