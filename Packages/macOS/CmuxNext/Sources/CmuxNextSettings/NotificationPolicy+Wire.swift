/// `notifications` as the Rust rules read it (`window_notifications_decide`): the members they use,
/// by the names cmux-window-rules `notification_policy` gives them. No rule lives here.
extension NotificationPreferences {
    struct Wire: Encodable {
        struct Source: Encodable { var dismissal: NotificationDismissal?, sound: String?, desktop: Bool? }
        var dismissal: NotificationDismissal, timeoutSeconds: Double, desktop: DesktopNotificationMode, sound: String
        var sounds: NotificationSoundPreferences, quietHours: QuietHours?
        var suppressWhileTypingSeconds: Double, dockBounce: DockBounceMode, sources: [NotificationSource: Source]

        init(_ prefs: NotificationPreferences) {
            dismissal = prefs.dismissal
            timeoutSeconds = prefs.timeoutSeconds
            desktop = prefs.desktop
            sound = prefs.sound
            sounds = prefs.sounds
            quietHours = prefs.quietHours
            suppressWhileTypingSeconds = prefs.suppressWhileTypingSeconds
            dockBounce = prefs.dockBounce
            sources = prefs.sources.mapValues { Source(dismissal: $0.dismissal, sound: $0.sound, desktop: $0.desktop) }
        }
    }
}
