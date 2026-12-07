import Foundation

/// Localized strings for chat snooze, settle, wake, reopen, Custom Snooze sheet, and palette entries
/// (CmuxNextAgentLanes/Resources/Localizable.xcstrings).
enum ChatTriageStrings {
    static func settledChat(_ title: String) -> String {
        String(format: String(localized: "chatTriage.toast.settled", defaultValue: "Marked “%@” done", bundle: .localizedModule), title)
    }
    static func snoozedChat(_ title: String) -> String {
        String(format: String(localized: "chatTriage.toast.snoozed", defaultValue: "Snoozed “%@”", bundle: .localizedModule), title)
    }
    static var snoozeMenuTitle: String {
        String(localized: "chatTriage.menu.snooze", defaultValue: "Snooze", bundle: .localizedModule)
    }
    static var wakeNow: String {
        String(localized: "chatTriage.menu.wakeNow", defaultValue: "Wake Now", bundle: .localizedModule)
    }
    static var markDone: String {
        String(localized: "chatTriage.menu.markDone", defaultValue: "Mark Done", bundle: .localizedModule)
    }
    static var reopenChat: String {
        String(localized: "chatTriage.menu.reopen", defaultValue: "Reopen", bundle: .localizedModule)
    }
    static var neverAutoSettle: String {
        String(localized: "chatTriage.menu.neverAutoSettle", defaultValue: "Never Auto-Settle", bundle: .localizedModule)
    }
    static var customSnoozeTitle: String {
        String(localized: "chatTriage.customSnooze.title", defaultValue: "Snooze Until", bundle: .localizedModule)
    }
    static var customSnoozeDateTab: String {
        String(localized: "chatTriage.customSnooze.dateTab", defaultValue: "Date & Time", bundle: .localizedModule)
    }
    static var customSnoozeDurationTab: String {
        String(localized: "chatTriage.customSnooze.durationTab", defaultValue: "Duration", bundle: .localizedModule)
    }
    static var customSnoozeMinutes: String {
        String(localized: "chatTriage.customSnooze.minutes", defaultValue: "Minutes", bundle: .localizedModule)
    }
    static var customSnoozeHours: String {
        String(localized: "chatTriage.customSnooze.hours", defaultValue: "Hours", bundle: .localizedModule)
    }
    static var customSnoozeDays: String {
        String(localized: "chatTriage.customSnooze.days", defaultValue: "Days", bundle: .localizedModule)
    }
    static var customSnoozeConfirm: String {
        String(localized: "chatTriage.customSnooze.confirm", defaultValue: "Snooze", bundle: .localizedModule)
    }
    static var customSnoozeCancel: String {
        String(localized: "chatTriage.customSnooze.cancel", defaultValue: "Cancel", bundle: .localizedModule)
    }
    static var paletteWakeCurrent: String {
        String(localized: "chatTriage.palette.wakeCurrent", defaultValue: "Wake Current Chat", bundle: .localizedModule)
    }
    static func paletteSnoozeCurrent(_ preset: String) -> String {
        String(format: String(localized: "chatTriage.palette.snoozeCurrent", defaultValue: "Snooze Current Chat: %@", bundle: .localizedModule), preset)
    }
    static var paletteSnoozeCurrentCustom: String {
        String(localized: "chatTriage.palette.snoozeCurrentCustom", defaultValue: "Snooze Current Chat: Custom…", bundle: .localizedModule)
    }
    static var paletteReopenCurrent: String {
        String(localized: "chatTriage.palette.reopenCurrent", defaultValue: "Reopen Current Chat", bundle: .localizedModule)
    }
    static var paletteSettleCurrent: String {
        String(localized: "chatTriage.palette.settleCurrent", defaultValue: "Settle Current Chat (Mark Done)", bundle: .localizedModule)
    }
    static var paletteStateOn: String {
        String(localized: "chatTriage.palette.on", defaultValue: "On", bundle: .localizedModule)
    }
    static var paletteStateOff: String {
        String(localized: "chatTriage.palette.off", defaultValue: "Off", bundle: .localizedModule)
    }
}
