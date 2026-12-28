import Foundation

/// The part of TOML Codex's provider settings use: `[table.headers]`,
/// `key = value` with dotted and quoted keys, string and boolean values,
/// and inline tables (`key = { a = "x", b = { c = true } }`, read into the
/// same paths a `[key]` table gives, as Codex's own reader does). Anything
/// else (arrays, numbers, multi-line strings) is kept only as present.
/// Never throws: a line it cannot read is skipped.
struct MiniTOML {
    enum Value: Equatable {
        case string(String)
        case bool(Bool)
        case other
    }

    private(set) var values: [[String]: Value]
    private(set) var tables: Set<[String]>

    init(_ text: String) {
        let parsed = MiniTOMLScanner().parse(text)
        values = parsed.values
        tables = parsed.tables
    }

    func string(_ path: [String]) -> String? {
        if case .string(let text) = values[path] { return text }
        return nil
    }

    func bool(_ path: [String]) -> Bool? {
        if case .bool(let flag) = values[path] { return flag }
        return nil
    }

    func has(_ path: [String]) -> Bool { values[path] != nil }

    func hasTable(_ path: [String]) -> Bool { tables.contains(path) }

    /// `a.b."c.d"` -> `["a", "b", "c.d"]`.
    static func keyPath(_ text: String) -> [String] {
        MiniTOMLScanner().parseKeyPath(text)
    }
}
