import Foundation

extension CEFEngine {
    /// Follows whether any chat streams (`streaming`, re-read whenever what it observes changes): the focused
    /// agent chat gets a renderer of its own only while one does, on its next load (`CEFOwnChatRenderer`).
    /// One follow; a second call replaces the first.
    public func followChatStreaming(_ streaming: @escaping @MainActor () -> Bool) {
        let renderer = CEFRuntime.shared.ownChatRenderer
        CEFRuntime.shared.chatStreamingLoop?.cancel()
        CEFRuntime.shared.chatStreamingLoop = ObservationLoop { renderer.setStreaming(streaming()) }
    }
}
