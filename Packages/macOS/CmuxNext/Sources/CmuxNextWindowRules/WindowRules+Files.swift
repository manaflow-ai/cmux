/// The files ops' methods and types are generated from cmux-tui/spec/window-rules-ops.json
/// (WindowRulesFrontPlugin); this is the focus ring edit, whose value is a text or a flag.
extension WindowRules {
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
