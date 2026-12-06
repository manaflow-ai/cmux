import Foundation

/// A question card: a choice with 2 to 4 buttons. A click sends the option's ``Option/reply`` as the
/// person's message, so the asker reads the answer as it reads any reply, and the card shows the choice.
///
/// Rare by design: ``reason`` must be one of ``ChatCardReason``'s, and a chat shows at most one open
/// question; a newer question card closes the older ones (``ChatCardQuestionState``).
public struct ChatCardQuestion: Sendable, Hashable {
    /// One button.
    public struct Option: Sendable, Hashable {
        /// The button's words ("Buy it").
        public var label: String
        /// What the click sends ("buy Mobbin"): the label when the card gives none.
        public var reply: String
        /// The button warns: it deletes or cannot be undone.
        public var destructive: Bool

        /// A button labeled `label` that sends `reply`.
        public init(label: String, reply: String? = nil, destructive: Bool = false) {
            self.label = label
            self.reply = reply ?? label
            self.destructive = destructive
        }
    }

    /// The asker's id for this question (letters, digits, `.`, `_`, `-`).
    public var id: String
    /// The question, one line.
    public var question: String
    /// Why it may be asked.
    public var reason: ChatCardReason
    /// The buttons, 2 to 4, each with its own reply.
    public var options: [Option]

    /// A question card.
    public init(id: String, question: String, reason: ChatCardReason, options: [Option]) {
        self.id = id
        self.question = question
        self.reason = reason
        self.options = options
    }

    /// The option a person's reply chose (its reply, ignoring case and edge spaces), if any.
    public func option(answering reply: String) -> Option? {
        let said = reply.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return options.first { $0.reply.lowercased() == said }
    }

    /// The question in bold and the replies that answer it.
    public var markdown: String {
        let replies = options.map { "`\($0.reply)`" }
        let list = replies.count > 1 ? replies.dropLast().joined(separator: ", ") + " or " + (replies.last ?? "") : replies.joined()
        return "**\(question)**\nReply \(list)."
    }

    static func read(_ fields: ChatCardFields) -> Result<ChatCardQuestion, ChatCardRefusal> {
        do throws(ChatCardRefusal) {
            let id = try fields.required("id", max: 64)
            guard ChatCardFields.plain(id, extra: "._-") else { return .failure(.field("id")) }
            let question = try fields.required("question", max: 300)
            guard let reason = (fields.object["reason"] as? String).flatMap(ChatCardReason.init(rawValue:)) else {
                return .failure(.field("reason"))
            }
            guard let rawOptions = fields.object["options"] as? [Any], (2...4).contains(rawOptions.count) else {
                return .failure(.field("options"))
            }
            var options: [Option] = []
            for raw in rawOptions {
                guard let option = raw as? [String: Any], let label = option["label"].flatMap({ ChatCardFields.line($0, max: 40) })
                else { return .failure(.field("options")) }
                var reply: String?
                if let rawReply = option["reply"] {
                    guard let text = ChatCardFields.line(rawReply, max: 200), !text.contains("`") else { return .failure(.field("options")) }
                    reply = text
                } else if label.contains("`") {
                    return .failure(.field("options"))
                }
                let style = option["style"] as? String
                guard style == nil || style == "destructive" else { return .failure(.field("options")) }
                options.append(Option(label: label, reply: reply, destructive: style == "destructive"))
            }
            guard Set(options.map { $0.reply.lowercased() }).count == options.count else { return .failure(.field("options")) }
            return .success(ChatCardQuestion(id: id, question: question, reason: reason, options: options))
        } catch {
            return .failure(error)
        }
    }
}
