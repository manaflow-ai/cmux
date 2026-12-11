import Foundation

extension DevSwitch {
    /// A small overlay over every screen with each connected Mac's path, round trip and keystroke
    /// echo (`MacLinkReport`), the same as Settings → Transport → Connection.
    public static let debugLinkOverlay = DevSwitch("debug.linkOverlay", title: "Link Overlay", default: "off", [
        "off": "Off", "on": "On (path, RTT, echo)",
    ])
}
