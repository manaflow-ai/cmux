import CmuxMetalTranscriptCore

/// Code colours as the React pane's Shiki theme gives them (webviews `src/syntax-theme.ts`): a role per TextMate scope
/// family, each a palette slot. This tokenizer approximates the grammars' scopes for one line: comments (italic),
/// strings, constants (numbers, true/false/null), keywords and operators (`keyword.operator.*` is a keyword scope),
/// functions (a declared or called name: `entity.name.function`), and types only where a grammar names one
/// (declarations; Rust primitives). Names used as types elsewhere stay plain, as `variable` does.
///
/// Not exact: Shiki runs each language's full grammar, whose state carries across lines (a Rust snippet in a
/// TypeScript fence reads `let` as a property and `for (` as a method there). Exact colours need the same grammars.
enum MacAgentPaneSyntax {
    enum Role { case comment, string, constant, keyword, function, type, list, deleted }

    static func tokens(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, language: CodeLanguage)
        -> [(Range<Int>, Role)] {
        guard language != .plain, language != .other else { return [] }
        if language == .diff { return patchRole(bytes, range).map { [(range, $0)] } ?? [] }
        let keywords = Self.keywords(language), constants = Self.constants(language)
        let operators = Self.operators, rustPrimitives = Self.rustPrimitives, pythonBuiltins = Self.pythonBuiltins
        let pythonTypes = Self.pythonTypes
        var out: [(Range<Int>, Role)] = []
        var i = range.lowerBound
        let end = range.upperBound
        let hashComments = language == .python || language == .shell
        var declares: Role?
        var brackets: [Bool] = []
        var depth = 0, lastWord = ""
        while i < end {
            let c = bytes[i]
            if c == ascii("(") { depth += 1 } else if c == ascii(")") { depth = max(0, depth - 1) }
            if c != 32, !isIdent(c) { lastWord = "" }
            // `#` languages have no `//` comment (Python's `//` is floor division).
            if hashComments ? c == ascii("#") : (c == ascii("/") && i + 1 < end && bytes[i + 1] == ascii("/")) {
                out.append((i..<end, .comment))
                return out
            }
            if c == ascii("\"") || c == ascii("'") || c == ascii("`"), language != .rust || c != ascii("'") || isCharLiteral(bytes, i, end) {
                var j = i + 1
                while j < end, bytes[j] != c {
                    if bytes[j] == ascii("\\") { j += 1 }
                    j += 1
                }
                let stop = min(j + 1, end)
                out.append((i..<stop, .string))
                i = stop
                continue
            }
            if isDigit(c) {
                var j = i
                while j < end, isIdent(bytes[j]) || bytes[j] == ascii(".") { j += 1 }
                out.append((i..<j, .constant))
                i = j
                continue
            }
            if isIdentStart(c) {
                var j = i
                while j < end, isIdent(bytes[j]) { j += 1 }
                let word = String(decoding: UnsafeBufferPointer(rebasing: bytes[i..<j]), as: UTF8.self)
                defer { lastWord = word }
                var next = j
                while next < end, bytes[next] == 32 { next += 1 }
                if let role = declares {
                    out.append((i..<j, role))
                    declares = nil
                } else if constants.contains(word) {
                    out.append((i..<j, .constant))
                } else if keywords.contains(word) {
                    out.append((i..<j, .keyword))
                    declares = Self.declares(word)
                } else if language == .python {
                    // Python's grammar scopes a call `meta.function-call.generic` (no colour); a builtin's name not after
                    // a `.` is `support.function.builtin` or `support.type`, called or not (the verifier: `measure`,
                    // `push`, `len` and `new` plain, `format` blue).
                    if pythonBuiltins.contains(word), i == range.lowerBound || bytes[i - 1] != ascii(".") {
                        out.append((i..<j, pythonTypes.contains(word) ? .type : .function))
                    }
                } else if next < end, bytes[next] == ascii("(") || (language == .rust && bytes[next] == ascii("!")) {
                    out.append((i..<j, .function))
                } else if language == .swift, depth > 0, j < end, bytes[j] == ascii(":"), j + 1 >= end || bytes[j + 1] != ascii(":"),
                          lastWord != "_" {
                    // A Swift argument label, in a call or a declaration's parameters (`width:`; `_ blocks:` names only
                    // the inner name, plain), is the grammar's function-call or parameter label scope: blue in React.
                    out.append((i..<j, .function))
                } else if language == .rust, rustPrimitives.contains(word) {
                    out.append((i..<j, .type))
                } else if language == .rust, Self.isRustTypeName(word), next >= end || bytes[next] != ascii("!"),
                          !(next + 1 < end && bytes[next] == ascii(":") && bytes[next + 1] == ascii(":")) {
                    // The Rust grammar's `types`: a capitalized name is `entity.name.type.rust` wherever it stands
                    // (`Vec<Shelf>`, `&[Block]`, `Line {`), not a macro (`!`) nor a path's namespace (`Vec::new`).
                    out.append((i..<j, .type))
                }
                i = j
                continue
            }
            // Python's list brackets are `punctuation.definition.list` (Shiki's `list` role); a subscript's (after a
            // name, `)` or `]`) are its arguments' punctuation, plain.
            if language == .python, c == ascii("[") || c == ascii("]") {
                if c == ascii("[") {
                    var back = i - 1
                    while back >= range.lowerBound, bytes[back] == 32 { back -= 1 }
                    let indexing = back >= range.lowerBound && (isIdent(bytes[back]) || bytes[back] == ascii(")") || bytes[back] == ascii("]"))
                    brackets.append(!indexing)
                    if !indexing { out.append((i..<i + 1, .list)) }
                } else if brackets.popLast() ?? true {
                    out.append((i..<i + 1, .list))
                }
                i += 1
                continue
            }
            if operators.contains(c) {
                var j = i + 1
                while j < end, operators.contains(bytes[j]) { j += 1 }
                out.append((i..<j, .keyword))
                i = j
                continue
            }
            i += 1
        }
        return out
    }

    /// A patch's line, whole, by the marks it starts with (Shiki's diff grammar): added, removed or a comment. A file's
    /// `--- name` and `+++ name` and a `---` rule are none of them.
    private static func patchRole(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> Role? {
        guard let mark = range.first.map({ bytes[$0] }) else { return nil }
        let line = bytes[range], run = line.prefix { $0 == mark }.count
        let after = run < line.count ? line[line.startIndex + run] : nil
        switch mark {
        case ascii("#"): return .comment
        case ascii(">"), ascii("<"):
            guard line.count == 1 || line[line.startIndex + 1] == 32 else { return nil }
            return mark == ascii(">") ? .string : .deleted
        case ascii("+"): return run == 3 && after == 32 && line.count > 4 ? nil : .string
        case ascii("-"): return run == 3 && (after == nil || after == 32 && line.count > 4) ? nil : .deleted
        default: return nil
        }
    }

    /// A name the Rust grammar reads as a type: `_?[A-Z][A-Za-z0-9_]*`.
    private static func isRustTypeName(_ word: String) -> Bool {
        let bytes = Array(word.utf8), start = bytes.first == ascii("_") ? 1 : 0
        return start < bytes.count && bytes[start] >= ascii("A") && bytes[start] <= ascii("Z")
    }

    /// The scope a grammar gives the name after a declaring keyword.
    private static func declares(_ keyword: String) -> Role? {
        switch keyword {
        case "fn", "func", "function", "def": return .function
        case "struct", "class", "enum", "interface", "trait", "protocol", "type", "impl", "extension": return .type
        default: return nil
        }
    }

    private static func keywords(_ language: CodeLanguage) -> Set<String> {
        switch language {
        case .rust:
            return ["as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "fn",
                    "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return",
                    "self", "Self", "static", "struct", "super", "trait", "type", "unsafe", "use", "where", "while"]
        case .swift:
            return ["actor", "any", "as", "async", "await", "break", "case", "catch", "class", "continue", "default",
                    "defer", "do", "else", "enum", "extension", "fileprivate", "final", "for", "func", "guard", "if",
                    "import", "in", "init", "inout", "internal", "is", "let", "private", "protocol", "public", "return",
                    "self", "Self", "some", "static", "struct", "super", "switch", "throw", "throws", "try", "var",
                    "where", "while"]
        case .typescript:
            return ["as", "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "declare",
                    "default", "delete", "do", "else", "enum", "export", "extends", "finally", "for", "from", "function",
                    "if", "implements", "import", "in", "instanceof", "interface", "let", "new", "of", "private",
                    "protected", "public", "readonly", "return", "static", "super", "switch", "this", "throw", "try",
                    "type", "typeof", "var", "void", "while", "with", "yield"]
        case .python:
            return ["and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else",
                    "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "nonlocal",
                    "not", "or", "pass", "raise", "return", "try", "while", "with", "yield"]
        case .go:
            return ["break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "for",
                    "func", "go", "goto", "if", "import", "interface", "map", "package", "range", "return", "select",
                    "struct", "switch", "type", "var"]
        case .shell:
            return ["case", "do", "done", "elif", "else", "esac", "export", "fi", "for", "function", "if", "in",
                    "local", "return", "then", "until", "while"]
        case .c:
            return ["break", "case", "char", "const", "continue", "default", "do", "double", "else", "enum", "extern",
                    "float", "for", "if", "int", "long", "return", "short", "signed", "sizeof", "static", "struct",
                    "switch", "typedef", "union", "unsigned", "void", "volatile", "while"]
        case .json, .plain, .diff, .other:
            return []
        }
    }

    private static func constants(_ language: CodeLanguage) -> Set<String> {
        switch language {
        case .python: return ["True", "False", "None"]
        case .swift, .go: return ["true", "false", "nil"]
        case .typescript: return ["true", "false", "null", "undefined", "NaN", "Infinity"]
        default: return ["true", "false", "null"]
        }
    }

    private static var rustPrimitives: Set<String> { [
        "bool", "char", "f32", "f64", "i8", "i16", "i32", "i64", "i128", "isize", "str", "u8", "u16", "u32", "u64",
        "u128", "usize",
    ] }

    private static var pythonBuiltins: Set<String> { [
        "abs", "all", "any", "bool", "bytes", "callable", "chr", "dict", "dir", "enumerate", "filter", "float", "format",
        "getattr", "hasattr", "hash", "int", "isinstance", "issubclass", "iter", "len", "list", "map", "max", "min",
        "next", "open", "ord", "print", "range", "repr", "reversed", "round", "set", "setattr", "sorted", "str", "sum",
        "super", "tuple", "type", "zip",
    ] }

    /// Python's builtins its grammar scopes `support.type` rather than `support.function.builtin`.
    private static var pythonTypes: Set<String> { [
        "bool", "bytes", "dict", "float", "int", "list", "set", "str", "super", "tuple", "type",
    ] }

    private static var operators: Set<UInt8> { Set("=+-*/%&|^!<>?~".utf8) }

    /// A Rust `'x'` character, not a lifetime (`'a`).
    private static func isCharLiteral(_ bytes: UnsafeBufferPointer<UInt8>, _ i: Int, _ end: Int) -> Bool {
        (i + 2 < end && bytes[i + 2] == ascii("'")) || (i + 3 < end && bytes[i + 1] == ascii("\\") && bytes[i + 3] == ascii("'"))
    }

    private static func ascii(_ s: Unicode.Scalar) -> UInt8 { UInt8(ascii: s) }
    private static func isDigit(_ c: UInt8) -> Bool { c >= 48 && c <= 57 }
    private static func isIdentStart(_ c: UInt8) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 }
    private static func isIdent(_ c: UInt8) -> Bool { isIdentStart(c) || isDigit(c) }
}
