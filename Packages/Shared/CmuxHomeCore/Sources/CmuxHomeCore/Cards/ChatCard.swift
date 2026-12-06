import Foundation

/// A card an agent puts in a chat: a ```` ```cmux-card ```` fence whose body is one JSON object
/// (docs/cmux-next/chat-cards.md, `schemas/chat-card/vectors.json`).
///
/// One schema for every place a card is written or drawn: the Chief's replies, an agent chat's replies,
/// the `cmux chat card` CLI that writes the fence, the Mac Home transcript and the iPhone. A client that
/// cannot draw a kind shows ``markdown`` in the fence's place: a link line, a table or the question with its
/// replies, so no reader ever sees the JSON.
///
/// ```swift
/// let card = try ChatCard(json: #"{"card":"screen","machine":"cmux-lawrence-2"}"#).get()
/// card.markdown // "Screen Sharing: [cmux-lawrence-2](vnc://cmux-lawrence-2)"
/// ```
public enum ChatCard: Sendable, Hashable {
    /// Opens macOS Screen Sharing to a machine.
    case screen(ChatCardScreen)
    /// A web page's live thumbnail with Open.
    case preview(ChatCardPreview)
    /// Labeled pictures side by side, one row per look (light, dark, a size).
    case compare(ChatCardCompare)
    /// A choice with buttons whose answer goes back as the person's reply.
    case question(ChatCardQuestion)

    /// The fence's info string: ```` ```cmux-card ````.
    public static let fence = "cmux-card"
    /// A longer body is refused (a card is a few fields, never a document).
    public static let maxBodyBytes = 16 * 1024

    /// The card a fence's body describes, or why it is refused.
    ///
    /// - Parameter json: The fence's body as written.
    /// - Returns: The card, or the refusal naming the field that failed.
    public static func parse(_ json: String) -> Result<ChatCard, ChatCardRefusal> {
        guard json.utf8.count <= maxBodyBytes else { return .failure(.tooLong) }
        guard let data = json.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failure(.field("json"))
        }
        let fields = ChatCardFields(object)
        switch object["card"] as? String {
        case "screen": return ChatCardScreen.read(fields).map(ChatCard.screen)
        case "preview": return ChatCardPreview.read(fields).map(ChatCard.preview)
        case "compare": return ChatCardCompare.read(fields).map(ChatCard.compare)
        case "question": return ChatCardQuestion.read(fields).map(ChatCard.question)
        default: return .failure(.field("card"))
        }
    }

    /// The card's kind as the JSON names it (`screen`, `preview`, `compare`, `question`).
    public var kind: String {
        switch self {
        case .screen: "screen"
        case .preview: "preview"
        case .compare: "compare"
        case .question: "question"
        }
    }

    /// What a client without this kind shows instead of the fence: Markdown with the card's link, table or
    /// replies.
    public var markdown: String {
        switch self {
        case .screen(let card): card.markdown
        case .preview(let card): card.markdown
        case .compare(let card): card.markdown
        case .question(let card): card.markdown
        }
    }
}
