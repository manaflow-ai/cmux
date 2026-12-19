import Foundation

/// Every string the support chat shows (CmuxMobileAgentChat's Localizable.xcstrings, `mobile.supportChat.*`).
enum SupportChatCopy {
    static var title: String { String(localized: "mobile.supportChat.title", defaultValue: "cmux Support", bundle: .module) }
    static var supportName: String { String(localized: "mobile.supportChat.supportName", defaultValue: "cmux Support", bundle: .module) }
    static var introTitle: String { String(localized: "mobile.supportChat.intro.title", defaultValue: "Chat with the cmux team", bundle: .module) }
    static var introBody: String {
        String(localized: "mobile.supportChat.intro.body", defaultValue: "Ask anything. Aziz from the cmux team replies here, usually within a day.", bundle: .module)
    }
    static var placeholder: String { String(localized: "mobile.supportChat.placeholder", defaultValue: "Message cmux Support", bundle: .module) }
    static var offline: String {
        String(localized: "mobile.supportChat.offline", defaultValue: "You're offline. Messages send when you're back online.", bundle: .module)
    }
    static var disabled: String { String(localized: "mobile.supportChat.error.disabled", defaultValue: "Support chat isn't available right now.", bundle: .module) }
    static var sending: String { String(localized: "mobile.supportChat.status.sending", defaultValue: "Sending…", bundle: .module) }
    static var queued: String { String(localized: "mobile.supportChat.status.queued", defaultValue: "Waiting for a connection", bundle: .module) }
    static var sent: String { String(localized: "mobile.supportChat.status.sent", defaultValue: "Sent", bundle: .module) }
    static var notDelivered: String { String(localized: "mobile.supportChat.status.failed", defaultValue: "Not delivered", bundle: .module) }
    static var retry: String { String(localized: "mobile.supportChat.retry", defaultValue: "Retry", bundle: .module) }
    static var delete: String { String(localized: "mobile.supportChat.delete", defaultValue: "Delete", bundle: .module) }
    static var send: String { String(localized: "mobile.supportChat.send", defaultValue: "Send", bundle: .module) }
    static var add: String { String(localized: "mobile.supportChat.add", defaultValue: "Add Attachment", bundle: .module) }
    static var photoLibrary: String { String(localized: "mobile.supportChat.photoLibrary", defaultValue: "Photo Library", bundle: .module) }
    static var files: String { String(localized: "mobile.supportChat.files", defaultValue: "Files", bundle: .module) }
    static var tooLarge: String { String(localized: "mobile.supportChat.tooLarge", defaultValue: "That file is too large. Attachments can be up to 1.5 MB.", bundle: .module) }
    static var tooMany: String { String(localized: "mobile.supportChat.tooMany", defaultValue: "You can attach up to 3 files to one message.", bundle: .module) }
    static var unreadablePhoto: String { String(localized: "mobile.supportChat.unreadablePhoto", defaultValue: "Couldn't read the photo.", bundle: .module) }
    static func unreadableFile(_ name: String) -> String {
        String(format: String(localized: "mobile.supportChat.unreadableFile", defaultValue: "Couldn't attach %@. Attach photos or PDFs.", bundle: .module), name)
    }
}
