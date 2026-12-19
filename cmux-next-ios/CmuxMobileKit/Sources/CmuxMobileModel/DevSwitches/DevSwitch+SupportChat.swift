import Foundation

extension DevSwitch {
    /// The in-app support chat (CmuxMobileAgentChat `SupportChatScreen`): Settings > Contact Support,
    /// and a `support_reply` push opens it. Off by default; release builds ignore the switch.
    public static let supportChat = DevSwitch("support.chat", title: "Support Chat", default: "off", [
        "off": "Off", "on": "On (Settings > Contact Support)",
    ])

    /// Whether the support chat shows now (``supportChat`` is "on").
    public static var supportChatEnabled: Bool { supportChat.current() == "on" }
}
