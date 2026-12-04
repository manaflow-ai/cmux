/// The file and viewer open rules and the appearance verbs (cmux-window-rules `files`, `appearance`).
extension WindowRules {
    /// What an open decided: `decision` names it; the other fields are that decision's.
    public nonisolated struct Open: Decodable, Equatable, Sendable {
        /// markdown: `open`, `picker`, `refused`; diff: `chatPatch`, `folder`, `picker`, `refused`;
        /// VS Code: `panel`, `serve`, `thisMacOnly`, `notInstalled`, `noFolder`;
        /// Open With: `app`, `choose`, `noSuchApp`, `noSelection`.
        public var decision: String
        /// Markdown: `remote`, `besideChat` or `pane`.
        public var place: String?
        public var path: String?
        public var folder: String?
        public var focus: Bool?
        public var app: String?
        /// `pathNotAbsolute` or `pickerNeedsFocus`.
        public var refusal: String?
    }

    /// What an appearance verb does: `refusal` (`badProperty`, `notAtLevel`), else the level, the theme
    /// action its theme goes through, and the properties it writes (only those set at the level).
    public nonisolated struct AppearanceVerb: Decodable, Equatable, Sendable {
        public var refusal: String?
        public var level: String?
        public var themeAction: String?
        public var properties: [String]?
    }

    /// One cmux.json edit of a focus ring style: its path and a text or flag value.
    public nonisolated struct RingEdit: Decodable, Equatable, Sendable {
        public var path: [String]
        public var text: String?
        public var flag: Bool?

        private enum CodingKeys: String, CodingKey { case path, value }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            path = try container.decode([String].self, forKey: .path)
            flag = try? container.decode(Bool.self, forKey: .value)
            text = flag == nil ? try container.decode(String.self, forKey: .value) : nil
        }
    }
}
