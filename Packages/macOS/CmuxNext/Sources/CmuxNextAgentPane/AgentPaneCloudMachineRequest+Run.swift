import Foundation

/// How `cloudMachine.*`'s gesture-gated actions (Open, Resume, Pause, Kill Machine) run and answer.
extension AgentPaneCloudMachineRequest {
    static func notRun(_ method: String) -> [String: Any] {
        AgentPaneReply.failure(code: "unavailable", message: "The app did not run \(method) on that Cloud machine.")
    }

    @MainActor
    func run(_ action: (@MainActor (String) -> Bool)?, on id: String, gestures: AgentPaneUserGestures) -> [String: Any] {
        guard let action else { return AgentPaneModel.unsupported(method) }
        guard gestures.consume() else { return AgentPaneModel.transportFailure(.gestureRequired) }
        guard action(id) else { return Self.notRun(method) }
        return AgentPaneReply.success()
    }
}
