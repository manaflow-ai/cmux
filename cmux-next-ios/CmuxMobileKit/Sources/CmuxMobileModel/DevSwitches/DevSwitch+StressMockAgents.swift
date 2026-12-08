import Foundation

extension DevSwitch {
    /// Settings > Developer > Stress: seed, drive and clear N workspaces of replayed Codex chats (`StressMockFleet`).
    public static let stressMockAgents = DevSwitch("stress.mockAgents", title: "Mock Agent Stress", default: "off", [
        "off": "Off", "on": "On",
    ])
}
