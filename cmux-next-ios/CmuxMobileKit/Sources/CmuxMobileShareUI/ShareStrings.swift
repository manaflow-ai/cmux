import Foundation

/// The Share sheet's words (its catalog: Resources/Localizable.xcstrings).
public enum ShareStrings {
    static var title: String { String(localized: "mobile.share.title", defaultValue: "Share to cmux", bundle: .module) }
    static var cancel: String { String(localized: "mobile.share.cancel", defaultValue: "Cancel", bundle: .module) }
    static var send: String { String(localized: "mobile.share.send", defaultValue: "Send", bundle: .module) }
    static var done: String { String(localized: "mobile.share.done", defaultValue: "Done", bundle: .module) }
    static var messagePlaceholder: String {
        String(localized: "mobile.share.message.placeholder", defaultValue: "Add a message", bundle: .module)
    }
    /// "Message Chief": the composer's placeholder names where it goes.
    static func messageTo(_ name: String) -> String {
        String(localized: "mobile.share.message.to", defaultValue: "Message \(name)", bundle: .module)
    }
    static var search: String { String(localized: "mobile.share.search", defaultValue: "Search chats and terminals", bundle: .module) }
    static var sendTo: String { String(localized: "mobile.share.sendTo", defaultValue: "Send to", bundle: .module) }
    static var recents: String { String(localized: "mobile.share.section.recents", defaultValue: "Recents", bundle: .module) }
    static var chief: String { String(localized: "mobile.share.section.chief", defaultValue: "Chief", bundle: .module) }
    static var agents: String { String(localized: "mobile.share.section.agents", defaultValue: "Agents", bundle: .module) }
    static var terminals: String { String(localized: "mobile.share.section.terminals", defaultValue: "Terminals", bundle: .module) }
    static var workspaces: String { String(localized: "mobile.share.section.workspaces", defaultValue: "Workspaces", bundle: .module) }
    static var now: String { String(localized: "mobile.share.stamp.now", defaultValue: "now", bundle: .module) }
    static var offline: String { String(localized: "mobile.share.offline", defaultValue: "Offline", bundle: .module) }
    static var chiefDetail: String {
        String(localized: "mobile.share.chief.detail", defaultValue: "Your assistant across every Mac", bundle: .module)
    }
    static var noMatches: String { String(localized: "mobile.share.noMatches", defaultValue: "No chats or terminals match", bundle: .module) }
    static var preparing: String { String(localized: "mobile.share.preparing", defaultValue: "Preparing…", bundle: .module) }
    static var sending: String { String(localized: "mobile.share.sending", defaultValue: "Opening cmux…", bundle: .module) }
    public static var couldNotSave: String {
        String(localized: "mobile.share.error.save", defaultValue: "Couldn’t hand this to cmux. Try again.", bundle: .module)
    }
    static var openCmux: String { String(localized: "mobile.share.openCmux", defaultValue: "Open cmux", bundle: .module) }
    static var attach: String { String(localized: "mobile.share.attach", defaultValue: "Attach", bundle: .module) }
    static var attachPhotos: String {
        String(localized: "mobile.share.attach.photos", defaultValue: "Photos & Videos", bundle: .module)
    }
    static var attachFiles: String { String(localized: "mobile.share.attach.files", defaultValue: "Files", bundle: .module) }
    static var pasteImage: String { String(localized: "mobile.share.attach.paste", defaultValue: "Paste Image", bundle: .module) }
    static var removeItem: String { String(localized: "mobile.share.item.remove", defaultValue: "Remove", bundle: .module) }

    // States without a destination list.
    static var signedOutTitle: String { String(localized: "mobile.share.signedOut.title", defaultValue: "Sign in to share", bundle: .module) }
    static var signedOutMessage: String {
        String(localized: "mobile.share.signedOut.message", defaultValue: "Open cmux and sign in, then share again.", bundle: .module)
    }
    static var noMacTitle: String { String(localized: "mobile.share.noMac.title", defaultValue: "Pair a Mac to share", bundle: .module) }
    static var noMacMessage: String {
        String(localized: "mobile.share.noMac.message",
               defaultValue: "Photos and files go to your agents and terminals on a Mac. Open cmux to pair one.", bundle: .module)
    }
    static var notOpenedTitle: String { String(localized: "mobile.share.notOpened.title", defaultValue: "Open cmux once", bundle: .module) }
    static var notOpenedMessage: String {
        String(localized: "mobile.share.notOpened.message",
               defaultValue: "cmux lists your chats and terminals here after it has run once.", bundle: .module)
    }
    static var unsupportedTitle: String {
        String(localized: "mobile.share.unsupported.title", defaultValue: "Sharing isn’t available in this build", bundle: .module)
    }
    static var unsupportedMessage: String {
        String(localized: "mobile.share.unsupported.message",
               defaultValue: "This copy of cmux was installed without the space it shares with its Share extension.", bundle: .module)
    }
    static var handedOffTitle: String { String(localized: "mobile.share.handedOff.title", defaultValue: "Ready to send", bundle: .module) }
    static var handedOffMessage: String {
        String(localized: "mobile.share.handedOff.message", defaultValue: "Open cmux to send it. It waits there until you do.", bundle: .module)
    }

    // Notices.
    static func itemsFailed(_ count: Int) -> String {
        String(localized: "mobile.share.notice.itemsFailed", defaultValue: "\(count) items couldn’t be read and won’t be sent.", bundle: .module)
    }
    static func macOffline(_ name: String) -> String {
        String(format: String(localized: "mobile.share.notice.offline",
                              defaultValue: "%@ is offline. cmux sends this when it’s back.", bundle: .module), name)
    }
    static var stale: String {
        String(localized: "mobile.share.notice.stale", defaultValue: "This list is from a while ago. Open cmux to refresh it.", bundle: .module)
    }

    // Counts.
    static func photos(_ count: Int) -> String {
        String(localized: "mobile.share.count.photos", defaultValue: "\(count) photos", bundle: .module)
    }
    static func videos(_ count: Int) -> String {
        String(localized: "mobile.share.count.videos", defaultValue: "\(count) videos", bundle: .module)
    }
    static func files(_ count: Int) -> String {
        String(localized: "mobile.share.count.files", defaultValue: "\(count) files", bundle: .module)
    }
    static func couldNotRead(_ name: String) -> String {
        String(format: String(localized: "mobile.share.item.unreadable", defaultValue: "Couldn’t read %@", bundle: .module), name)
    }

    // The app's delivery banner.
    static var retry: String { String(localized: "mobile.share.delivery.retry", defaultValue: "Retry", bundle: .module) }
    static var open: String { String(localized: "mobile.share.delivery.open", defaultValue: "Open", bundle: .module) }
    static var dismiss: String { String(localized: "mobile.share.delivery.dismiss", defaultValue: "Dismiss", bundle: .module) }
    static var queued: String { String(localized: "mobile.share.delivery.queued", defaultValue: "Waiting its turn", bundle: .module) }
    static var preparingVideo: String {
        String(localized: "mobile.share.delivery.preparingVideo", defaultValue: "Preparing video…", bundle: .module)
    }
    static var delivering: String { String(localized: "mobile.share.delivery.sending", defaultValue: "Sending…", bundle: .module) }
    static var aMessage: String { String(localized: "mobile.share.delivery.aMessage", defaultValue: "a message", bundle: .module) }
    static func sendingTo(_ name: String) -> String {
        String(format: String(localized: "mobile.share.delivery.sendingTo", defaultValue: "Sending to %@", bundle: .module), name)
    }
    static func sentTo(_ name: String) -> String {
        String(format: String(localized: "mobile.share.delivery.sentTo", defaultValue: "Sent to %@", bundle: .module), name)
    }
    static func notSentTo(_ name: String) -> String {
        String(format: String(localized: "mobile.share.delivery.notSentTo", defaultValue: "Not sent to %@", bundle: .module), name)
    }
    static func waitingFor(_ mac: String) -> String {
        String(format: String(localized: "mobile.share.delivery.waitingFor",
                              defaultValue: "%@ is offline. Sends when it’s back.", bundle: .module), mac)
    }
    static func uploaded(_ sent: String, _ total: String) -> String {
        String(format: String(localized: "mobile.share.delivery.uploaded", defaultValue: "%1$@ of %2$@", bundle: .module), sent, total)
    }
    static func more(_ count: Int) -> String {
        String(localized: "mobile.share.delivery.more", defaultValue: "\(count) more", bundle: .module)
    }

    // Why a share was not sent (the banner's line under "Not sent to …").
    public static var failureGone: String {
        String(localized: "mobile.share.failure.gone", defaultValue: "That chat or terminal is no longer on your Mac.", bundle: .module)
    }
    public static var failureOtherAccount: String {
        String(localized: "mobile.share.failure.otherAccount", defaultValue: "This was shared while another account was signed in.",
               bundle: .module)
    }
    public static var failureVideoTooLarge: String {
        String(localized: "mobile.share.failure.videoTooLarge",
               defaultValue: "This video is over 100 MB even at 720p. Send it to an agent or a terminal instead.", bundle: .module)
    }
    public static var failureUnreadable: String {
        String(localized: "mobile.share.failure.unreadable", defaultValue: "A shared file couldn’t be read on this iPhone.", bundle: .module)
    }
    public static var failureChief: String {
        String(localized: "mobile.share.failure.chief", defaultValue: "Chief couldn’t take this now. Try again in a moment.", bundle: .module)
    }
    public static func failureMac(_ message: String) -> String {
        String(format: String(localized: "mobile.share.failure.mac", defaultValue: "The Mac said: %@", bundle: .module), message)
    }
}
