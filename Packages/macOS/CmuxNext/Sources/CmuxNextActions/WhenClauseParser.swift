import Foundation

/// Parses a `when` clause (plans/cmux-next/keybindings.md section 4, spec
/// K4): `!`, `&&`, `||`, `==`, `!=`, `=~`, `in`, `not in`, parentheses,
/// `true`, `false`, context keys and values (quoted, bare or numeric;
/// `=~` takes `/regex/` with an optional `i` flag). `&&` binds tighter than
/// `||`. A parse error disables only the entry that holds the clause. The
/// grammar lives in Rust (cmux-action-catalog `when_clause`, op `when_parse`).
public nonisolated struct WhenClauseParseError: Error, Equatable, Sendable {
    /// What is wrong (English; the editor shows a localized summary).
    public var message: String
    /// UTF-8 offset of the problem in the clause text.
    public var offset: Int
}

extension WhenClause {
    /// Parses `text`. Throws ``WhenClauseParseError``.
    public nonisolated static func parse(_ text: String) throws(WhenClauseParseError) -> WhenClause {
        let reply = ActionCatalogRust.call(["op": "when_parse", "text": text])
        if let clause = reply?["clause"].flatMap(WhenClause.init(tree:)) { return clause }
        let error = reply?["error"] as? [String: Any]
        throw WhenClauseParseError(message: error?["message"] as? String ?? "the clause did not parse",
                                   offset: error?["offset"] as? Int ?? 0)
    }
}

nonisolated extension WhenClause {
    /// The clause a Rust tree node holds, nil when it is not one.
    init?(tree: Any) {
        guard let node = tree as? [String: Any], node.count == 1, let (tag, body) = node.first else { return nil }
        let pair = body as? [Any]
        let key = pair?.first as? String
        switch tag {
        case "const": guard let value = body as? Bool else { return nil }; self = .constant(value)
        case "has": guard let key = body as? String else { return nil }; self = .has(key)
        case "not": guard let inner = WhenClause(tree: body) else { return nil }; self = .not(inner)
        case "and", "or":
            guard let items = body as? [Any] else { return nil }
            let clauses = items.compactMap(WhenClause.init(tree:))
            guard clauses.count == items.count else { return nil }
            self = tag == "and" ? .and(clauses) : .or(clauses)
        case "eq", "ne":
            guard let key, pair?.count == 2, let value = pair.flatMap({ KeyContextValue(tree: $0[1]) }) else { return nil }
            self = tag == "eq" ? .equals(key, value) : .notEquals(key, value)
        case "match", "in":
            guard let key, pair?.count == 2, let other = pair?[1] as? String else { return nil }
            self = tag == "match" ? .matches(key, pattern: WhenPattern(other)) : .isIn(key, listKey: other)
        default: return nil
        }
    }

    /// The clause as a Rust tree node.
    var tree: [String: Any] {
        switch self {
        case .constant(let value): ["const": value]
        case .has(let key): ["has": key]
        case .not(let clause): ["not": clause.tree]
        case .and(let clauses): ["and": clauses.map(\.tree)]
        case .or(let clauses): ["or": clauses.map(\.tree)]
        case .equals(let key, let value): ["eq": [key, value.tree] as [Any]]
        case .notEquals(let key, let value): ["ne": [key, value.tree] as [Any]]
        case .matches(let key, let pattern): ["match": [key, pattern.text]]
        case .isIn(let key, let listKey): ["in": [key, listKey]]
        }
    }
}

nonisolated extension KeyContextValue {
    init?(tree: Any) {
        guard let node = tree as? [String: Any], node.count == 1, let (tag, body) = node.first else { return nil }
        switch tag {
        case "bool": guard let flag = body as? Bool else { return nil }; self = .bool(flag)
        case "number":
            if let text = body as? String {
                switch text {
                case "inf": self = .number(.infinity)
                case "-inf": self = .number(-.infinity)
                case "nan": self = .number(.nan)
                default: return nil
                }
            } else if let number = body as? Double { self = .number(number) } else { return nil }
        case "string": guard let text = body as? String else { return nil }; self = .string(text)
        case "strings": guard let list = body as? [String] else { return nil }; self = .strings(list)
        default: return nil
        }
    }

    var tree: [String: Any] {
        switch self {
        case .bool(let flag): ["bool": flag]
        case .number(let number) where number.isNaN: ["number": "nan"]
        case .number(let number) where number.isInfinite: ["number": number < 0 ? "-inf" : "inf"]
        case .number(let number): ["number": number]
        case .string(let text): ["string": text]
        case .strings(let list): ["strings": list]
        }
<<<<<<< Updated upstream
=======
        return try parsePrimary()
    }

    private mutating func parsePrimary() throws(WhenClauseParseError) -> WhenClause {
        if take("(") {
            let inner = try parseOr()
            guard take(")") else { throw error("expected )") }
            return inner
        }
        if takeWord("true") { return .constant(true) }
        if takeWord("false") { return .constant(false) }
        let key = try parseKey()
        if take("==") { return .equals(key, try parseValue()) }
        if take("!=") { return .notEquals(key, try parseValue()) }
        if take("=~") { return .matches(key, pattern: WhenPattern(try parseRegex())) }
        let beforeNot = index
        if takeWord("not") {
            guard takeWord("in") else {
                index = beforeNot
                return .has(key)
            }
            return .not(.isIn(key, listKey: try parseKey()))
        }
        if takeWord("in") { return .isIn(key, listKey: try parseKey()) }
        return .has(key)
    }

    private mutating func parseKey() throws(WhenClauseParseError) -> String {
        skipSpace()
        let start = index
        while index < bytes.count, Self.isWordByte(bytes[index]) { index += 1 }
        guard index > start else { throw error("expected a context key") }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    private mutating func parseValue() throws(WhenClauseParseError) -> KeyContextValue {
        skipSpace()
        guard index < bytes.count else { throw error("expected a value") }
        let quote = bytes[index]
        if quote == UInt8(ascii: "'") || quote == UInt8(ascii: "\"") {
            index += 1
            let start = index
            while index < bytes.count, bytes[index] != quote { index += 1 }
            guard index < bytes.count else { throw error("unterminated string") }
            let text = String(decoding: bytes[start..<index], as: UTF8.self)
            index += 1
            return .string(text)
        }
        let start = index
        while index < bytes.count, Self.isValueByte(bytes[index]) { index += 1 }
        guard index > start else { throw error("expected a value") }
        let text = String(decoding: bytes[start..<index], as: UTF8.self)
        if text == "true" { return .bool(true) }
        if text == "false" { return .bool(false) }
        if let number = Double(text) { return .number(number) }
        return .string(text)
    }

    private mutating func parseRegex() throws(WhenClauseParseError) -> String {
        skipSpace()
        guard index < bytes.count, bytes[index] == UInt8(ascii: "/") else { throw error("expected /regex/") }
        index += 1
        var pattern: [UInt8] = []
        while index < bytes.count, bytes[index] != UInt8(ascii: "/") {
            if bytes[index] == UInt8(ascii: "\\"), index + 1 < bytes.count {
                pattern.append(bytes[index])
                index += 1
            }
            pattern.append(bytes[index])
            index += 1
        }
        guard index < bytes.count else { throw error("unterminated /regex/") }
        index += 1
        var flags = ""
        while index < bytes.count, Self.isWordByte(bytes[index]) {
            flags.append(Character(UnicodeScalar(bytes[index])))
            index += 1
        }
        let text = String(decoding: pattern, as: UTF8.self)
        return flags.contains("i") ? "(?i)" + text : text
    }

    /// Context key bytes: letters, digits, `.`, `_`, `-`, `:`.
    static func isWordByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
            || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ":")
    }

    /// Bare value bytes: key bytes plus `/`, `@`, `+`, `#`.
    static func isValueByte(_ byte: UInt8) -> Bool {
        isWordByte(byte) || byte == UInt8(ascii: "/") || byte == UInt8(ascii: "@") || byte == UInt8(ascii: "+") || byte == UInt8(ascii: "#")
>>>>>>> Stashed changes
    }
}
