import Foundation

extension DevSwitch {
    /// Whose scroll indicator a conversation shows (Chief's, and one with people). The transcript
    /// holds a window of the conversation: the far side leaves memory and comes back as pages,
    /// and the system's indicator shows the place in that window, so it moved whenever the window
    /// did. `app`: the app draws its own, at the place in the conversation reached since it
    /// opened, which changes only with the scroll and when an older page or a new message adds
    /// to it
    /// (`ConversationScrollKnob`, `ConversationScrollKnobModel`). With VoiceOver on, the system's
    /// stays whatever this says.
    public static let conversationKnob = DevSwitch("conversation.knob", title: "Conversation Scroll Indicator", default: "app", [
        "app": "Drawn by the app: the place in the conversation reached so far", "system": "The system's: the place in the messages held",
    ])
}
