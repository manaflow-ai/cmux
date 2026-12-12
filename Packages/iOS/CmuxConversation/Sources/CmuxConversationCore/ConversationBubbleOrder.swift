import Foundation

/// One part of a message's bubble stack: its text (with its link card or its audio row), its pictures (photos and
/// videos, a video drawn by its poster) or its documents.
public enum ConversationBubblePart: Sendable, Hashable {
    case text
    case media
    case files
}

extension ConversationMessage {
    /// The parts the message's bubble stacks, top to bottom, and the order VoiceOver reads them in: the text first,
    /// as written, then the pictures and documents it carries, each in its order. An agent's reply names its
    /// recording in its words ("Recorded it on the Mac:"), so the words lead to the video they introduce (Lawrence,
    /// 2026-12-07: "recorded on mac: should be before the video right"). Only the parts the message has. The iPhone's
    /// MessageCellLayout stacks exactly these, and its lowest balloon carries the tail (an emoji never does); the
    /// Mac's MacConversationRows follows the same order for the words and pictures it draws.
    public var bubbleParts: [ConversationBubblePart] {
        // Any text at all, as the bubble draws it (a reply of only blank lines still gets its bubble).
        let hasText = !text.isEmpty || audioAttachment != nil || linkPreview != nil
        var parts: [ConversationBubblePart] = []
        if hasText { parts.append(.text) }
        if !mediaAttachments.isEmpty { parts.append(.media) }
        if !fileAttachments.isEmpty { parts.append(.files) }
        return parts
    }
}
