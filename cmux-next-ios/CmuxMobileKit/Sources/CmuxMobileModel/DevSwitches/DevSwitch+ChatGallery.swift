import Foundation

extension DevSwitch {
    /// The agent chat gallery (CmuxMobileAgentChat `AgentChatGalleryRoot`): every chat card and state on
    /// fixed transcripts, opened at launch instead of the app (its Turn Off button leaves it).
    public static let chatGallery = DevSwitch("chat.gallery", title: "Agent Chat Gallery", default: "off", [
        "off": "Off", "on": "On (opens at launch)",
    ])
}
