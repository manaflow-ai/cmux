public import Foundation

extension HomeStore {
    /// Shows `rows` in `conversation`'s transcript as rows of its list (``HomeIntroRow``), in place of the rows shown
    /// there before; no rows removes them. The first rows of a conversation go after its newest message then (at its
    /// start when it has none) and stay there while they change.
    /// - Parameters:
    ///   - rows: The introduction's rows, top to bottom.
    ///   - author: The Chief the greeting bubbles are from.
    ///   - conversation: The Chief conversation.
    ///   - now: The rows' time when they first show.
    public func setIntroRows(_ rows: [HomeIntroRow], author: ParticipantID, in conversation: ConversationID, now: Date = Date()) {
        guard !rows.isEmpty else {
            if introBlocks.removeValue(forKey: conversation) != nil { bumpTranscript(conversation) }
            return
        }
        if var block = introBlocks[conversation] {
            guard block.rows != rows || block.author != author else { return }
            block.rows = rows
            block.author = author
            introBlocks[conversation] = block
        } else {
            // Not a Feed row: the Feed drops its rows, and the block would go with the row it follows.
            let after = transcript(for: conversation).last(where: { $0.delivery == .committed && $0.feedRow == nil })?.key
            introBlocks[conversation] = HomeIntroBlock(rows: rows, author: author, after: after, date: now)
        }
        bumpTranscript(conversation)
    }

    /// Whether `conversation` shows introduction rows now.
    public func hasIntroRows(in conversation: ConversationID) -> Bool { introBlocks[conversation] != nil }
}

extension HomeStore {
    /// Whether a message of `conversation` stands under its introduction rows (the person started chatting under
    /// them): the rows then stay where they are, as the chat's own history.
    public func hasMessagesUnderIntroRows(in conversation: ConversationID) -> Bool {
        guard let block = introBlocks[conversation] else { return false }
        let ids = Set(block.rows.map(\.id))
        let items = transcript(for: conversation)
        guard let last = items.lastIndex(where: { ids.contains($0.key.rawValue) }) else { return false }
        return items[items.index(after: last)...].contains { $0.introRow == nil && $0.feedRow == nil }
    }

    /// Whether `conversation` holds a stored message with client id `id` (an introduction greeting kept earlier).
    public func holdsMessage(clientID id: String, in conversation: ConversationID) -> Bool {
        transcript(for: conversation).contains { $0.key.rawValue == id && $0.introRow == nil }
    }
}
