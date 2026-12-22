import Foundation

/// Routes `.openPreview(url)` requests for local and remote/peer chats.
/// Strictly validates `URL.isAgentPanePreview` (loopback http/https on localhost/127.0.0.1,
/// excluding denied local control ports) before consuming a gesture or dispatching.
@MainActor
enum AgentPaneMachinePreview {
    static func open(_ url: URL, in model: AgentPaneModel) -> [String: Any] {
        guard url.isAgentPanePreview else {
            return AgentPaneReply.failure(code: "open_failed", message: AgentPaneModel.openPreviewFailedMessage)
        }
        if model.chatIsElsewhere {
            guard model.remoteChat, let onOpenMachinePreview = model.onOpenMachinePreview else {
                return AgentPaneReply.failure(code: "open_failed", message: AgentPaneModel.openPreviewFailedMessage)
            }
            guard model.transport.gestures.consume() else { return AgentPaneModel.transportFailure(.gestureRequired) }
            return onOpenMachinePreview(url)
                ? AgentPaneReply.success()
                : AgentPaneReply.failure(code: "open_failed", message: AgentPaneModel.openPreviewFailedMessage)
        }
        guard model.transport.gestures.consume() else { return AgentPaneModel.transportFailure(.gestureRequired) }
        guard let onOpenPreview = model.onOpenPreview, onOpenPreview(url) else {
            return AgentPaneReply.failure(code: "open_failed", message: AgentPaneModel.openPreviewFailedMessage)
        }
        return AgentPaneReply.success()
    }
}
