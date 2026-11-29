import Foundation

extension CEFEngine {
    /// Whether any chat streams now (`CEFOwnChatRenderer`): the focused agent chat gets a renderer of its own
    /// only while one does, on its next load.
    public func setChatStreaming(_ streaming: Bool) {
        CEFRuntime.shared.ownChatRenderer.setStreaming(streaming)
    }
}
