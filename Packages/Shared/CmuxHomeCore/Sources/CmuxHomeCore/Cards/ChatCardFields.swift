import Foundation

/// A card body's JSON object, read field by field with the schema's rules for text: a line of words is
/// trimmed, never empty, never longer than its limit and never more than one line.
struct ChatCardFields {
    let object: [String: Any]

    init(_ object: [String: Any]) { self.object = object }

    /// The field `name` as one line of at most `max` characters; nil when it is absent.
    /// - Throws: ``ChatCardRefusal`` when it is there but no such line.
    func line(_ name: String, max: Int) throws(ChatCardRefusal) -> String? {
        guard let raw = object[name] else { return nil }
        guard let text = Self.line(raw, max: max) else { throw .field(name) }
        return text
    }

    /// The field `name` as one line; refused when absent.
    func required(_ name: String, max: Int) throws(ChatCardRefusal) -> String {
        guard let text = try line(name, max: max) else { throw .field(name) }
        return text
    }

    /// `raw` as one trimmed line of 1...`max` characters, else nil.
    static func line(_ raw: Any, max: Int) -> String? {
        guard let text = (raw as? String)?.trimmingCharacters(in: .whitespaces), !text.isEmpty, text.count <= max,
              !text.contains(where: \.isNewline) else { return nil }
        return text
    }

    /// Whether every character of `text` is an ASCII letter, digit or one of `extra`.
    static func plain(_ text: String, extra: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || extra.unicodeScalars.contains($0)) }
    }
}
