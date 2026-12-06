/// Where a question card stands in its chat: open (its buttons take a click), answered, or closed by a newer
/// question. At most one question is open in a chat: the newest one, until the person writes after it.
public enum ChatCardQuestionState: Sendable, Hashable {
    /// The newest question, with no reply from the person after it.
    case open
    /// The person replied; `choice` is the option the reply chose (nil: they answered in their own words).
    case answered(choice: String?)
    /// A newer question came before any reply.
    case replaced

    /// Each question card's state in a chat, from the messages in order.
    ///
    /// - Parameter messages: The chat's messages oldest first: for each, whether the person wrote it, its text,
    ///   and the questions it carries (from ``ChatCardText/cards``).
    /// - Returns: One state per question, keyed by the message's index and the question's id.
    public static func states(_ messages: [(fromPerson: Bool, text: String, questions: [ChatCardQuestion])]) -> [Key: ChatCardQuestionState] {
        var out: [Key: ChatCardQuestionState] = [:]
        var waiting: [(Key, ChatCardQuestion)] = []
        for (index, message) in messages.enumerated() {
            if message.fromPerson {
                // The first reply answers the newest waiting question; older ones were already replaced.
                if let (key, question) = waiting.last {
                    out[key] = .answered(choice: question.option(answering: message.text)?.label)
                }
                waiting.removeAll()
                continue
            }
            for question in message.questions {
                for (key, _) in waiting { out[key] = .replaced }
                let key = Key(message: index, id: question.id)
                waiting = [(key, question)]
                out[key] = .open
            }
        }
        return out
    }

    /// A question card in a chat: its message's place and its id.
    public struct Key: Sendable, Hashable {
        /// The message's index in the list given to ``states(_:)``.
        public var message: Int
        /// The question's id.
        public var id: String

        /// The key of question `id` in message `message`.
        public init(message: Int, id: String) {
            self.message = message
            self.id = id
        }
    }
}
