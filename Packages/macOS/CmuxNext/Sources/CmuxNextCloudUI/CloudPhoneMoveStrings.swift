public import CmuxNextCloudPlace
public import Foundation

/// What a phone's chat move says when this Mac does not start it (`CloudPlacePhoneMoveReasons`).
/// Keys live in Resources/Cloud.xcstrings with every app locale.
public struct CloudPhoneMoveStrings {
    public init() {}
    public static var noTab: String {
        String(localized: "cloud.phoneMove.noTab", defaultValue: "Open this chat on the Mac or the phone first: it has no tab on this Mac.",
               table: "Cloud", bundle: .localizedModule)
    }
    public static var moving: String {
        String(localized: "cloud.phoneMove.moving", defaultValue: "This chat is already moving.", table: "Cloud", bundle: .localizedModule)
    }
    public static var onCloud: String {
        String(localized: "cloud.phoneMove.onCloud", defaultValue: "This chat is already on Cloud.", table: "Cloud", bundle: .localizedModule)
    }
    public static var onThisMac: String {
        String(localized: "cloud.phoneMove.onThisMac", defaultValue: "This chat is already on this Mac.", table: "Cloud", bundle: .localizedModule)
    }
    static var reasons: CloudPlacePhoneMoveReasons { CloudPlacePhoneMoveReasons(noTab: noTab, moving: moving, onCloud: onCloud, onThisMac: onThisMac) }
}

extension CloudPlaceHost {
    /// A paired phone's Move to Cloud / Bring Back Local, in this app's words (``phoneChatMove(session:toCloud:reasons:)``).
    public func phoneChatMove(session: String, toCloud: Bool) -> String? {
        phoneChatMove(session: session, toCloud: toCloud, reasons: CloudPhoneMoveStrings.reasons)
    }
}
