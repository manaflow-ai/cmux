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
    /// 2026-12-07: "recorded on mac: should be before the video right"). Only the parts the message has; the last one
    /// carries the tail.
    public var bubbleParts: [ConversationBubblePart] {
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || audioAttachment != nil || linkPreview != nil
        var parts: [ConversationBubblePart] = []
        if hasText { parts.append(.text) }
        if !mediaAttachments.isEmpty { parts.append(.media) }
        if !fileAttachments.isEmpty { parts.append(.files) }
        return parts
    }
}
