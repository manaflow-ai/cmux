/// What a phone's chat move says when this Mac does not start it (the app's localized text, `CloudPhoneMoveStrings`).
public struct CloudPlacePhoneMoveReasons: Sendable {
    public var noTab: String, moving: String, onCloud: String, onThisMac: String
    public init(noTab: String, moving: String, onCloud: String, onThisMac: String) {
        self.noTab = noTab; self.moving = moving; self.onCloud = onCloud; self.onThisMac = onThisMac
    }
}

/// A paired phone's Move to Cloud / Bring Back Local (hostd's `chat-move`, `MobileHostChatMove`).
/// hostd let only a paired, approved phone ask, and only for a chat its per-chat exposure shows;
/// this runs the very registry action the chat's own menu runs (`cloudMove` / `cloudBringBack`
/// through ``CloudPlaceHost/placeRun(_:toCloud:machine:trigger:claims:)``, origin `.user`): the
/// signed-in person's tap on their phone is the person's. Agents never reach this path, so Bring
/// Back stays the person's.
extension CloudPlaceHost {
    /// Starts the move of acpmux chat `session` to Cloud (`toCloud`) or back to this Mac: nil once it
    /// started (its progress shows in the chat, as for a click here), else why it did not.
    public func phoneChatMove(session: String, toCloud: Bool, reasons: CloudPlacePhoneMoveReasons) -> String? {
        guard let chat = placeChats().first(where: { $0.session == session }) else { return reasons.noTab }
        if chat.moving { return reasons.moving }
        if chat.onCloud == toCloud { return toCloud ? reasons.onCloud : reasons.onThisMac }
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
