import Foundation

/// The words a notification shows: its banner title, its buttons and the lock screen's placeholder.
/// Each comes from this module's catalog (`bundle: .module`): the module had none, so every lookup
/// fell back to English and a German phone read "Claude has a question", "Allow once" and "Deny".
enum PushText {
    static var catalogBundle: Bundle { .module }

    static var yourMac: String { String(localized: "mobile.push.yourMac", defaultValue: "your Mac", bundle: .module) }
    static var yourAgent: String { String(localized: "mobile.push.yourAgent", defaultValue: "Your agent", bundle: .module) }
    static func newNotification(from mac: String) -> String {
        String(localized: "mobile.push.newNotificationFrom", defaultValue: "New notification from \(mac)", bundle: .module)
    }
    static var hiddenPreviewsBody: String {
        String(localized: "mobile.push.hiddenPreviewsBody", defaultValue: "Notification from your Mac", bundle: .module)
    }

    // Banner titles.
    static func hasQuestion(_ agent: String) -> String {
        String(localized: "mobile.push.title.hasQuestion", defaultValue: "\(agent) has a question", bundle: .module)
    }
    static func needsPermission(_ agent: String) -> String {
        String(localized: "mobile.push.title.needsPermission", defaultValue: "\(agent) needs permission", bundle: .module)
    }
    static func finished(_ agent: String) -> String {
        String(localized: "mobile.push.title.finished", defaultValue: "\(agent) finished", bundle: .module)
    }
    static func stoppedWithError(_ agent: String) -> String {
        String(localized: "mobile.push.title.stoppedWithError", defaultValue: "\(agent) stopped with an error", bundle: .module)
    }
    static func asks(_ agent: String) -> String {
        String(localized: "mobile.push.title.asks", defaultValue: "\(agent) asks", bundle: .module)
    }
    static func wantsToAct(_ agent: String, on mac: String) -> String {
        String(localized: "mobile.push.title.wantsToAct", defaultValue: "\(agent) wants to act on \(mac)", bundle: .module)
    }
    static var chiefReplied: String { String(localized: "mobile.push.title.chiefReplied", defaultValue: "Chief replied", bundle: .module) }
    static var chief: String { String(localized: "mobile.push.title.chief", defaultValue: "Chief", bundle: .module) }
    static var terminal: String { String(localized: "mobile.push.title.terminal", defaultValue: "Terminal", bundle: .module) }
    static func terminal(in place: String) -> String {
        String(localized: "mobile.push.title.terminalIn", defaultValue: "Terminal · \(place)", bundle: .module)
    }

    // The approval prompt (`ApprovalBanner`).
    static func asksToRun(in place: String) -> String {
        String(localized: "mobile.push.approval.asksToRunIn", defaultValue: "Asks to run this in \(place).", bundle: .module)
    }
    static var asksToRun: String { String(localized: "mobile.push.approval.asksToRun", defaultValue: "Asks to run this.", bundle: .module) }
    static var request: String { String(localized: "mobile.push.approval.request", defaultValue: "Request", bundle: .module) }

    // Buttons.
    static func option(_ number: Int) -> String {
        String(localized: "mobile.push.action.option", defaultValue: "Option \(number)", bundle: .module)
    }
    static var answer: String { String(localized: "mobile.push.action.answer", defaultValue: "Answer…", bundle: .module) }
    static var allowOnce: String { String(localized: "mobile.push.action.allowOnce", defaultValue: "Allow once", bundle: .module) }
    static var allowAlways: String { String(localized: "mobile.push.action.allowAlways", defaultValue: "Always allow", bundle: .module) }
    static var deny: String { String(localized: "mobile.push.action.deny", defaultValue: "Deny", bundle: .module) }
    static var reply: String { String(localized: "mobile.push.action.reply", defaultValue: "Reply", bundle: .module) }
    static func reply(to agent: String) -> String {
        String(localized: "mobile.push.action.replyTo", defaultValue: "Reply to \(agent)", bundle: .module)
    }
    static var retry: String { String(localized: "mobile.push.action.retry", defaultValue: "Retry", bundle: .module) }
    static var send: String { String(localized: "mobile.push.action.send", defaultValue: "Send", bundle: .module) }
}
