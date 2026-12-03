import CmuxNextCloudPlace
import Foundation

/// A paired phone's Move to Cloud / Bring Back Local (hostd's `chat-move`, ``MobileHostChatMove``).
/// hostd let only a paired, approved phone ask, and only for a chat its per-chat exposure shows;
/// this runs the very registry action the chat's own menu runs (`cloudMove` / `cloudBringBack`,
/// origin `.user`): the signed-in person's tap on their phone is the person's. Agents never reach
/// this path, so Bring Back stays the person's.
extension AppServices {
    /// Starts the move of acpmux chat `session` to Cloud (`toCloud`) or back to this Mac: nil once it
    /// started (its progress shows in the chat, as for a click here), else why it did not.
    func phoneChatMove(session: String, toCloud: Bool) -> String? {
        guard let chat = placeChats().first(where: { $0.session == session }) else { return CloudPhoneMoveStrings.noTab }
        if chat.moving { return CloudPhoneMoveStrings.moving }
        if chat.onCloud == toCloud { return toCloud ? CloudPhoneMoveStrings.onCloud : CloudPhoneMoveStrings.onThisMac }
        switch placeRun(chat, toCloud: toCloud, machine: nil, trigger: .person, claims: CloudPlaceClaims()) {
        case let .refused(reason):
            return reason
        case let .started(wait):
            // task-owner: the move's own work, which the registry tracks; this only lets it run to its end.
            Task { await wait() }
            return nil
        }
    }
}

/// What a phone's chat move says when this Mac does not start it. Keys live in Resources/Cloud.xcstrings.
enum CloudPhoneMoveStrings {
    static var noTab: String {
        String(localized: "cloud.phoneMove.noTab", defaultValue: "Open this chat on the Mac or the phone first: it has no tab on this Mac.",
               table: "Cloud", bundle: .module.inAppLanguage)
    }
    static var moving: String {
        String(localized: "cloud.phoneMove.moving", defaultValue: "This chat is already moving.", table: "Cloud", bundle: .module.inAppLanguage)
    }
    static var onCloud: String {
        String(localized: "cloud.phoneMove.onCloud", defaultValue: "This chat is already on Cloud.", table: "Cloud", bundle: .module.inAppLanguage)
    }
    static var onThisMac: String {
        String(localized: "cloud.phoneMove.onThisMac", defaultValue: "This chat is already on this Mac.", table: "Cloud", bundle: .module.inAppLanguage)
    }
}
