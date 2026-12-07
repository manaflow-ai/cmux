import Foundation

/// The unfinished features' switches (``UnfinishedFeature``, one per case): each hidden as v1 ships and
/// shown with its switch on. Release builds ignore them.
extension DevSwitch {
    public static let featuresScreenSharing = DevSwitch("features.screenSharing", title: "Screen Sharing", default: "off", [
        "off": "Hidden (as v1 ships)", "on": "Shown",
    ])
    public static let featuresClaudeTeams = DevSwitch("features.claudeTeams", title: "Launch Claude Teams", default: "off", [
        "off": "Hidden (as v1 ships)", "on": "Shown",
    ])
    public static let featuresCodexTeams = DevSwitch("features.codexTeams", title: "Launch Codex Teams", default: "off", [
        "off": "Hidden (as v1 ships)", "on": "Shown",
    ])
    public static let featuresChiefCalls = DevSwitch("features.chiefCalls", title: "Chief Calls", default: "off", [
        "off": "Hidden (as v1 ships)", "on": "Shown",
    ])
    public static let featuresWebrtcTransport = DevSwitch("features.webrtcTransport", title: "WebRTC Transport", default: "off", [
        "off": "Hidden (as v1 ships)", "on": "Shown",
    ])
    public static let featuresMatchMacTheme = DevSwitch("features.matchMacTheme", title: "Match Mac Theme", default: "off", [
        "off": "Hidden (as v1 ships)", "on": "Shown",
    ])
    public static let featuresLongPressMenus = DevSwitch("features.longPressMenus", title: "Long-Press Menus", default: "off", [
        "off": "Hidden (as v1 ships)", "on": "Shown",
    ])
}
