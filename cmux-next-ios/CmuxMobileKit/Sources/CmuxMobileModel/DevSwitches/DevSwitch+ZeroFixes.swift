import Foundation

extension DevSwitch {
    /// Trial build only (`ios-next/zero-all`, never a PR): one pick that turns every chat-zero fix on or
    /// off together (``ZeroTrial``), so the same build is tried both ways with one flip.
    public static let zeroFixes = DevSwitch("zero.fixes", title: "Chat Zero: All Fixes", default: "today", [
        "today": "Off: today's behavior", "all": "On: every hitch and shift fix",
    ])
}
