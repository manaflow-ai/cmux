/// Compile-time switches for conversation features that are built but not
/// offered yet. Flip a switch to bring its entry points back; the
/// implementation stays in place either way.
// lint:allow namespace-type -- vendored CmuxConversation snapshot
public enum ConversationFeatures {
    /// Custom emoji tapbacks (Messages' "Add custom emoji reaction"): the
    /// smiley circle and its picker, and the recent-emoji slots after the six
    /// classic tapbacks, on iOS and macOS. Off for now. Custom emoji
    /// reactions that arrive from the backend still render as badges, and an
    /// emoji I already gave still shows in the bar so I can remove it.
    public static let customEmojiReactions = false

    /// Tapbacks (emoji reactions) in the iPhone conversation (CmuxConversationUI, Chief's
    /// screen): the tapback bar on long-press and double-tap, the badge on a reacted
    /// bubble and its reactor card, the Tapback custom action, the Reactions element and
    /// the reactions in a bubble's spoken label. Off: they do nothing for the person
    /// (Aziz, 2026-12-15). Reactions given elsewhere stay in the model and on the wire;
    /// the phone only stops showing them, and a reacted message runs with its neighbors.
    /// macOS (CmuxConversationMacUI) does not read this.
    public static let iOSTapbacks = false
}
