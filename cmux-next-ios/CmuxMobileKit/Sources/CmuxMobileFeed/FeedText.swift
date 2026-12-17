import Foundation

/// The Feed's words, from this module's catalog. The module had none, so its title, filters, empty
/// states, menus, cards and VoiceOver labels read English on every phone ("Needs you", "Connecting to
/// your Mac…", "Mark All Notifications as Read").
enum FeedText {
    static var catalogBundle: Bundle { .module }

    // Filters
    static var all: String { String(localized: "mobile.feed.filter.all", defaultValue: "All", bundle: .module) }
    static var needsYou: String { String(localized: "mobile.feed.filter.needsYou", defaultValue: "Needs you", bundle: .module) }
    static var finished: String { String(localized: "mobile.feed.filter.finished", defaultValue: "Finished", bundle: .module) }
    static var errors: String { String(localized: "mobile.feed.filter.errors", defaultValue: "Errors", bundle: .module) }

    // Screen
    static var title: String { String(localized: "mobile.feed.title", defaultValue: "Feed", bundle: .module) }
    static var couldntClear: String { String(localized: "mobile.feed.couldntClear", defaultValue: "Couldn't clear notifications", bundle: .module) }
    static var couldntMarkRead: String {
        String(localized: "mobile.feed.couldntMarkRead", defaultValue: "Couldn't mark notifications as read", bundle: .module)
    }
    static var tryAgain: String { String(localized: "mobile.feed.tryAgain", defaultValue: "Try Again", bundle: .module) }
    static var cancel: String { String(localized: "mobile.feed.cancel", defaultValue: "Cancel", bundle: .module) }
    static var dismiss: String { String(localized: "mobile.feed.dismiss", defaultValue: "Dismiss", bundle: .module) }
    static func newCount(_ count: Int) -> String { String(localized: "mobile.feed.newCount", defaultValue: "\(count) new", bundle: .module) }
    static var connecting: String { String(localized: "mobile.feed.connecting", defaultValue: "Connecting to your Mac…", bundle: .module) }
    static var noEvents: String { String(localized: "mobile.feed.noEvents", defaultValue: "No events", bundle: .module) }
    static var noMatchingEvents: String { String(localized: "mobile.feed.noMatchingEvents", defaultValue: "No matching events", bundle: .module) }
    static var emptyBody: String {
        String(localized: "mobile.feed.emptyBody", defaultValue: "Agent updates, questions and finished tasks show up here.", bundle: .module)
    }
    static var tryAnotherFilter: String { String(localized: "mobile.feed.tryAnotherFilter", defaultValue: "Try another filter.", bundle: .module) }
    static var showAll: String { String(localized: "mobile.feed.showAll", defaultValue: "Show all", bundle: .module) }
    static var show: String { String(localized: "mobile.feed.show", defaultValue: "Show", bundle: .module) }
    static var clearAll: String { String(localized: "mobile.feed.clearAll", defaultValue: "Clear All Notifications", bundle: .module) }
    static var markAllRead: String { String(localized: "mobile.feed.markAllRead", defaultValue: "Mark All Notifications as Read", bundle: .module) }
    static var workspaces: String { String(localized: "mobile.feed.workspaces", defaultValue: "Workspaces", bundle: .module) }
    static var filter: String { String(localized: "mobile.feed.filter", defaultValue: "Filter", bundle: .module) }
    static var markedDone: String { String(localized: "mobile.feed.markedDone", defaultValue: "Marked done", bundle: .module) }
    static var undo: String { String(localized: "mobile.feed.undo", defaultValue: "Undo", bundle: .module) }

    // Row menu and footer
    static var openTab: String { String(localized: "mobile.feed.openTab", defaultValue: "Open Tab", bundle: .module) }
    static var copy: String { String(localized: "mobile.feed.copy", defaultValue: "Copy", bundle: .module) }
    static var markUnread: String { String(localized: "mobile.feed.markUnread", defaultValue: "Mark as Unread", bundle: .module) }
    static var markRead: String { String(localized: "mobile.feed.markRead", defaultValue: "Mark as Read", bundle: .module) }
    static var done: String { String(localized: "mobile.feed.done", defaultValue: "Done", bundle: .module) }
    static var muteWorkspace: String { String(localized: "mobile.feed.muteWorkspace", defaultValue: "Mute This Workspace", bundle: .module) }
    static var openLink: String { String(localized: "mobile.feed.openLink", defaultValue: "Open Link", bundle: .module) }
    static var copyLink: String { String(localized: "mobile.feed.copyLink", defaultValue: "Copy Link", bundle: .module) }
    static var reply: String { String(localized: "mobile.feed.reply", defaultValue: "Reply", bundle: .module) }
    static var open: String { String(localized: "mobile.feed.open", defaultValue: "Open", bundle: .module) }
    static var share: String { String(localized: "mobile.feed.share", defaultValue: "Share", bundle: .module) }
    static var decline: String { String(localized: "mobile.feed.decline", defaultValue: "Decline", bundle: .module) }
    /// Swipe actions: mark a read row unread's opposite, and allow a permission ask.
    static var read: String { String(localized: "mobile.feed.swipe.read", defaultValue: "Read", bundle: .module) }
    static var allow: String { String(localized: "mobile.feed.swipe.allow", defaultValue: "Allow", bundle: .module) }
    /// A question card's pager: "2 of 3".
    static func pageOf(_ page: Int, _ count: Int) -> String {
        String(localized: "mobile.feed.question.pageOf", defaultValue: "\(page) of \(count)", bundle: .module)
    }
    static var unread: String { String(localized: "mobile.feed.unread", defaultValue: "Unread", bundle: .module) }
    static var eventActions: String { String(localized: "mobile.feed.eventActions", defaultValue: "Event actions", bundle: .module) }
    static var sendReply: String { String(localized: "mobile.feed.sendReply", defaultValue: "Send reply", bundle: .module) }
    static func replyTo(_ agent: String) -> String { String(localized: "mobile.feed.replyTo", defaultValue: "Reply to \(agent)", bundle: .module) }
    static func inReplyToYours(_ text: String) -> String {
        String(localized: "mobile.feed.inReplyToYours", defaultValue: "In reply to your message: \(text)", bundle: .module)
    }
    static func inReplyTo(_ text: String) -> String { String(localized: "mobile.feed.inReplyTo", defaultValue: "In reply to: \(text)", bundle: .module) }
    static var copyCode: String { String(localized: "mobile.feed.copyCode", defaultValue: "Copy code", bundle: .module) }
    static var other: String { String(localized: "mobile.feed.other", defaultValue: "Other…", bundle: .module) }
    static var back: String { String(localized: "mobile.feed.back", defaultValue: "Back", bundle: .module) }
    static var expanded: String { String(localized: "mobile.feed.expanded", defaultValue: "Expanded", bundle: .module) }
    static var collapsed: String { String(localized: "mobile.feed.collapsed", defaultValue: "Collapsed", bundle: .module) }
    static var openTerminalToReply: String {
        String(localized: "mobile.feed.openTerminalToReply", defaultValue: "Open the terminal to reply.", bundle: .module)
    }
    static var openChatToReply: String { String(localized: "mobile.feed.openChatToReply", defaultValue: "Open this chat to reply.", bundle: .module) }
    static var openInCmuxToAnswer: String {
        String(localized: "mobile.feed.openInCmuxToAnswer", defaultValue: "Open this chat in cmux on the Mac to answer it.", bundle: .module)
    }

    // Cards
    static var you: String { String(localized: "mobile.feed.you", defaultValue: "You", bundle: .module) }
    static var askedYou: String { String(localized: "mobile.feed.askedYou", defaultValue: "Asked you", bundle: .module) }
    static var needsPermission: String { String(localized: "mobile.feed.needsPermission", defaultValue: "Needs permission", bundle: .module) }
    static var question: String { String(localized: "mobile.feed.question", defaultValue: "Question", bundle: .module) }
    static var failed: String { String(localized: "mobile.feed.failed", defaultValue: "Failed", bundle: .module) }
    static var needsInput: String { String(localized: "mobile.feed.needsInput", defaultValue: "Needs input", bundle: .module) }
    static var showLess: String { String(localized: "mobile.feed.showLess", defaultValue: "Show less", bundle: .module) }
    static var showMore: String { String(localized: "mobile.feed.showMore", defaultValue: "Show more", bundle: .module) }
    static var questionCancelled: String { String(localized: "mobile.feed.questionCancelled", defaultValue: "Question cancelled", bundle: .module) }
    static var allowOnce: String { String(localized: "mobile.feed.allowOnce", defaultValue: "Allow once", bundle: .module) }
    static var alwaysAllow: String { String(localized: "mobile.feed.alwaysAllow", defaultValue: "Always allow", bundle: .module) }
    static var deny: String { String(localized: "mobile.feed.deny", defaultValue: "Deny", bundle: .module) }
    static var alwaysDeny: String { String(localized: "mobile.feed.alwaysDeny", defaultValue: "Always deny", bundle: .module) }
    static var command: String { String(localized: "mobile.feed.command", defaultValue: "Command", bundle: .module) }
    /// A stack's fold line: "1 earlier update", "3 earlier updates" (a plural entry).
    static func earlierUpdates(_ count: Int) -> String {
        String(localized: "mobile.feed.earlierUpdates", defaultValue: "\(count) earlier updates", bundle: .module)
    }
    /// VoiceOver: the fold line and the chat's agent ("3 earlier updates from Claude").
    static func earlierUpdatesFrom(_ updates: String, _ agent: String) -> String {
        String(localized: "mobile.feed.earlierUpdatesFrom", defaultValue: "\(updates) from \(agent)", bundle: .module)
    }
    /// VoiceOver's reading of a row's place: "in cmux".
    static func inPlace(_ place: String) -> String {
        String(localized: "mobile.feed.ax.inPlace", defaultValue: "in \(place)", bundle: .module)
    }
    /// VoiceOver's reading of a row's place and date at accessibility sizes: "in cmux, Today at 2:05 PM".
    static func inPlaceAt(_ place: String, _ date: String) -> String {
        String(localized: "mobile.feed.ax.inPlaceAt", defaultValue: "in \(place), \(date)", bundle: .module)
    }
    static func showAllLines(_ lines: Int) -> String {
        String(localized: "mobile.feed.showAllLines", defaultValue: "Show all \(lines) lines", bundle: .module)
    }
    static var chooseAny: String { String(localized: "mobile.feed.chooseAny", defaultValue: "Choose any", bundle: .module) }
    static var answer: String { String(localized: "mobile.feed.answer", defaultValue: "Answer", bundle: .module) }
    static var next: String { String(localized: "mobile.feed.next", defaultValue: "Next", bundle: .module) }
    static var youAnswered: String { String(localized: "mobile.feed.youAnswered", defaultValue: "You answered", bundle: .module) }
    static var sentToTerminal: String { String(localized: "mobile.feed.sentToTerminal", defaultValue: "Sent to the terminal", bundle: .module) }
    static var youReplied: String { String(localized: "mobile.feed.youReplied", defaultValue: "You replied", bundle: .module) }
}
