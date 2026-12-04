import Foundation

extension DevSwitch {
    /// The agent chat's transcript engine (the chat engines bench, 2026-12-04): the current UIKit list, or
    /// one of five candidate engines (CmuxMobileAgentChat `Engines/<X>/`). An engine that is not built in
    /// yet shows the current one. Release builds always show the current one.
    public static let chatEngine = DevSwitch("chat.engine", title: "Agent Chat Engine", default: "current", [
        "current": "Current", "A": "A: Collection view", "B": "B: Async list", "C": "C: SwiftUI",
        "D": "D: TextKit 2", "E": "E: Mac chat (web)",
    ])
}
