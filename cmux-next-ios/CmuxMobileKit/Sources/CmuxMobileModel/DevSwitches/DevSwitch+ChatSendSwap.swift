import Foundation

extension DevSwitch {
    /// What the composer's button does when a prompt is sent while no turn runs: it leaves with the
    /// text and comes back as Stop one to three frames later, or it becomes Stop in the frame of
    /// the tap and stays until the turn runs. Read once a launch.
    public static let chatSendSwap = DevSwitch("chat.sendSwap", title: "Send Becomes Stop", default: "now", [
        "now": "Leaves, then comes back as Stop", "direct": "Becomes Stop at once (next launch)",
    ])
}
