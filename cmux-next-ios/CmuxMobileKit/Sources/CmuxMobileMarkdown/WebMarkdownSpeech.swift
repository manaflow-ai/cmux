import Foundation

/// What VoiceOver says for a web body before its web view has drawn it (the Feed's text stand-in), and for a
/// transcript's math block: the markdown as plain text, its math read as words, its links by their text. Its
/// links come out separately (the host offers each as an action) and its math's source too (the hint).
///
/// Prices stay prices ("$5 and $10"): only a `$` pair that `MarkdownInlineMath` takes for math is math.
public enum WebMarkdownSpeech {
    public struct Link: Equatable, Sendable {
        public var text: String
        public var url: String
    }

    public struct Spoken: Equatable, Sendable {
        /// The body as it is read.
        public var label: String
        /// The TeX source of each formula, in order.
        public var math: [String]
        public var links: [Link]
    }

    public static func spoken(_ markdown: String) -> Spoken {
        var out = Spoken(label: "", math: [], links: [])
        var lines: [String] = []
        var inFence = false
        var display: [String]?
        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            // Code is read as written.
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }
            if inFence {
                lines.append(raw)
                continue
            }
            // Display math, on one line or several.
            if var tex = display {
                if let end = trimmed.range(of: "$$") ?? trimmed.range(of: "\\]") {
                    tex.append(String(trimmed[..<end.lowerBound]))
                    let source = tex.joined(separator: " ").trimmingCharacters(in: .whitespaces)
                    out.math.append(source)
                    lines.append(words(tex: source))
                    display = nil
                } else {
                    tex.append(trimmed)
                    display = tex
                }
                continue
            }
            if trimmed.hasPrefix("$$") || trimmed.hasPrefix("\\[") {
                let rest = String(trimmed.dropFirst(2))
                if let end = rest.range(of: trimmed.hasPrefix("$$") ? "$$" : "\\]") {
                    let source = String(rest[..<end.lowerBound]).trimmingCharacters(in: .whitespaces)
                    out.math.append(source)
                    lines.append(words(tex: source))
                } else {
                    display = [rest]
                }
                continue
            }
            // A table's rule row says nothing; its cells are read in order.
            if trimmed.hasPrefix("|"), trimmed.allSatisfy({ "|-: ".contains($0) }) { continue }
            var line = trimmed
            if line.hasPrefix("|") {
                line = line.trimmingCharacters(in: CharacterSet(charactersIn: "|"))
                    .split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: ", ")
            }
            line = blockPrefixStripped(line)
            lines.append(inline(line, into: &out))
        }
        if let tex = display {
            let source = tex.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            out.math.append(source)
            lines.append(words(tex: source))
        }
        out.label = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
        return out
    }

    /// The text that stands in for a web body until its web view draws it: the markdown as written, its math
    /// (`$$` blocks, and a `$` pair `MarkdownInlineMath` reads as math) as the plain text closest to its drawing
    /// (`glyphs(tex:)`: "dₙ = min(dₘₐₓ, d₀ · 2ⁿ)", not its source "d_n = \min\left(d_{\max}"), prices and `\$` as
    /// `$`. The Feed shows it while a math row waits for its web view (2026-12-17: the TeX source flashed there).
    public static func standIn(_ markdown: String) -> String {
        let chars = Array(markdown)
        var result = ""
        var index = 0
        while index < chars.count {
            let c = chars[index]
            if c == "\\", index + 1 < chars.count, chars[index + 1] == "$" {
                result.append("$")
                index += 2
                continue
            }
            if c == "$", index + 1 < chars.count, chars[index + 1] == "$" {
                // A display block: its text up to the closing `$$`; an unclosed one loses only its opening.
                var end = index + 2
                while end + 1 < chars.count, !(chars[end] == "$" && chars[end + 1] == "$") { end += 1 }
                if end + 1 < chars.count {
                    result += glyphs(tex: String(chars[(index + 2) ..< end]))
                    index = end + 2
                } else {
                    index += 2
                }
                continue
            }
            if c == "$", let end = mathEnd(chars, at: index) {
                result += glyphs(tex: String(chars[(index + 1) ..< end]))
                index = end + 1
                continue
            }
            result.append(c)
            index += 1
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A heading's `#`s, a quote's `>`, a list item's marker (and a task's box).
    static func blockPrefixStripped(_ line: String) -> String {
        var line = line
        while line.hasPrefix(">") { line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces) }
        if let match = line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) { line.removeSubrange(match) }
        if let match = line.range(of: #"^([-*+]|\d{1,3}[.)])\s+"#, options: .regularExpression) { line.removeSubrange(match) }
        if let match = line.range(of: #"^\[[ xX]\]\s+"#, options: .regularExpression) { line.removeSubrange(match) }
        return line
    }

    /// One line's inline markdown as it is read: code as written, math in words, a link or an image by its text,
    /// emphasis marks and escapes gone.
    static func inline(_ line: String, into out: inout Spoken) -> String {
        let chars = Array(line)
        var result = ""
        var index = 0
        func closing(_ target: Character, from start: Int) -> Int? {
            var end = start
            while end < chars.count, chars[end] != target { end += 1 }
            return end < chars.count ? end : nil
        }
        while index < chars.count {
            let c = chars[index]
            // An escaped mark is the mark itself.
            if c == "\\", index + 1 < chars.count, "\\`*_{}[]()#+-.!$|<>~".contains(chars[index + 1]) {
                if chars[index + 1] == "(", let end = Self.range(of: "\\)", in: chars, from: index + 2) {
                    let source = String(chars[(index + 2) ..< end]).trimmingCharacters(in: .whitespaces)
                    out.math.append(source)
                    result += words(tex: source)
                    index = end + 2
                    continue
                }
                result.append(chars[index + 1])
                index += 2
                continue
            }
            if c == "`", let end = closing("`", from: index + 1) {
                result += String(chars[(index + 1) ..< end])
                index = end + 1
                continue
            }
            if c == "$", let end = mathEnd(chars, at: index) {
                let source = String(chars[(index + 1) ..< end])
                out.math.append(source)
                result += words(tex: source)
                index = end + 1
                continue
            }
            // [text](url) and ![alt](url): the text.
            let image = c == "!" && index + 1 < chars.count && chars[index + 1] == "["
            if c == "[" || image {
                let open = image ? index + 1 : index
                if let close = closing("]", from: open + 1), close + 1 < chars.count, chars[close + 1] == "(",
                   let paren = closing(")", from: close + 2) {
                    let text = inline(String(chars[(open + 1) ..< close]), into: &out)
                    let url = String(chars[(close + 2) ..< paren]).split(separator: " ").first.map(String.init) ?? ""
                    if !image { out.links.append(Link(text: text, url: url)) }
                    result += text
                    index = paren + 1
                    continue
                }
            }
            // <https://…>: the address.
            if c == "<", let end = closing(">", from: index + 1) {
                let inside = String(chars[(index + 1) ..< end])
                if inside.contains("://") || inside.hasPrefix("mailto:") {
                    out.links.append(Link(text: inside, url: inside))
                    result += inside
                    index = end + 1
                    continue
                }
                // An HTML tag says nothing.
                if inside.range(of: #"^/?[A-Za-z][A-Za-z0-9]*( [^>]*)?/?$"#, options: .regularExpression) != nil {
                    result += " "
                    index = end + 1
                    continue
                }
            }
            // Emphasis: `**`, `__`, `~~` always; a single `*` or `_` when it opens or closes a word.
            if c == "*" || c == "~" || c == "_" {
                let doubled = index + 1 < chars.count && chars[index + 1] == c
                if doubled {
                    index += 2
                    continue
                }
                let before = index > 0 ? chars[index - 1] : " "
                let after = index + 1 < chars.count ? chars[index + 1] : " "
                let opens = (before.isWhitespace || before.isPunctuation) && !after.isWhitespace
                let closes = !before.isWhitespace && (after.isWhitespace || after.isPunctuation)
                if c != "~", opens || closes, !(c == "_" && before.isLetter && after.isLetter) {
                    index += 1
                    continue
                }
            }
            result.append(c)
            index += 1
        }
        return result.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
    }

    /// Where a `$` at `index` closes, if it opens inline math (`MarkdownInlineMath`'s rule: not a price).
    static func mathEnd(_ chars: [Character], at index: Int) -> Int? {
        if index > 0, chars[index - 1] == "\\" || chars[index - 1] == "$" || chars[index - 1].isLetter || chars[index - 1].isNumber { return nil }
        guard index + 1 < chars.count, !chars[index + 1].isWhitespace, chars[index + 1] != "$" else { return nil }
        var end = index + 1
        while end < chars.count, chars[end] != "$", chars[end] != "\n" { end += 1 }
        guard end < chars.count, chars[end] == "$", !chars[end - 1].isWhitespace else { return nil }
        if end + 1 < chars.count, chars[end + 1].isLetter || chars[end + 1].isNumber { return nil }
        return end
    }

    static func range(of needle: String, in chars: [Character], from start: Int) -> Int? {
        let target = Array(needle)
        guard start <= chars.count - target.count else { return nil }
        for i in start ... (chars.count - target.count) where Array(chars[i ..< i + target.count]) == target { return i }
        return nil
    }

    // MARK: TeX as text

    /// TeX as the plain text closest to its drawing, for a stand-in that swaps for the drawing without a jolt:
    /// Greek letters and operators as their symbols, sub- and superscripts as Unicode's where it has them, a
    /// fraction as `a/b`, a root as `√`, font and text commands as their text, sizing and spacing commands as
    /// at most a space. Anything else keeps its name.
    public static func glyphs(tex: String) -> String {
        var reader = TeXGlyphs(Array(tex))
        return reader.read(until: nil)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: TeX in words

    /// TeX read as words, for the common constructs: fractions, powers, subscripts, roots, Greek letters,
    /// relations and the named functions. Anything else is read by its name.
    public static func words(tex: String) -> String {
        var reader = TeXReader(Array(tex))
        let spoken = reader.read(until: nil)
        return spoken.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+([,.;)])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\(\s+"#, with: "(", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    static let symbols: [String: String] = [
        "cdot": "times", "times": "times", "div": "divided by", "pm": "plus or minus", "mp": "minus or plus",
        "le": "less than or equal to", "leq": "less than or equal to", "ge": "greater than or equal to",
        "geq": "greater than or equal to", "ne": "not equal to", "neq": "not equal to", "approx": "approximately",
        "equiv": "is equivalent to", "sim": "similar to", "propto": "proportional to", "to": "to", "rightarrow": "to",
        "leftarrow": "from", "Rightarrow": "implies", "implies": "implies", "iff": "if and only if", "in": "in",
        "notin": "not in", "subset": "subset of", "subseteq": "subset of or equal to", "cup": "union", "cap": "intersection",
        "infty": "infinity", "sum": "the sum", "prod": "the product", "int": "the integral", "partial": "partial",
        "nabla": "nabla", "ldots": "dot dot dot", "cdots": "dot dot dot", "dots": "dot dot dot", "forall": "for all",
        "exists": "there exists", "neg": "not", "land": "and", "lor": "or", "circ": "degrees", "prime": "prime",
        "ln": "natural log", "lim": "the limit",
    ]
    static let functions: Set<String> = ["min", "max", "log", "exp", "sin", "cos", "tan", "sec", "csc", "cot",
                                         "arcsin", "arccos", "arctan", "sinh", "cosh", "tanh", "det", "gcd", "arg",
                                         "deg", "dim", "ker", "sup", "inf", "Pr", "mod", "bmod"]
    static let greek: Set<String> = ["alpha", "beta", "gamma", "delta", "epsilon", "varepsilon", "zeta", "eta",
                                     "theta", "vartheta", "iota", "kappa", "lambda", "mu", "nu", "xi", "pi", "rho",
                                     "sigma", "tau", "upsilon", "phi", "varphi", "chi", "psi", "omega"]
    static let silent: Set<String> = ["left", "right", "big", "Big", "bigg", "Bigg", "displaystyle", "textstyle",
                                      "limits", "nolimits", ",", ";", ":", "!", " ", "quad", "qquad"]
    static let literal: Set<String> = ["text", "mathrm", "mathit", "mathbf", "mathsf", "mathtt", "mathcal",
                                       "mathbb", "operatorname", "textbf", "textit", "boldsymbol", "mbox"]

    struct TeXReader {
        let chars: [Character]
        var index = 0

        init(_ chars: [Character]) { self.chars = chars }

        mutating func read(until stop: Character?) -> String {
            var parts: [String] = []
            while index < chars.count {
                let c = chars[index]
                if let stop, c == stop {
                    index += 1
                    break
                }
                switch c {
                case "{":
                    index += 1
                    parts.append(read(until: "}"))
                case "}":
                    index += 1
                case "^":
                    index += 1
                    let power = argument()
                    parts.append(power == "2" ? "squared" : power == "3" ? "cubed" : "to the power \(power)")
                case "_":
                    index += 1
                    parts.append("sub \(argument())")
                case "\\":
                    parts.append(command())
                case "=": index += 1; parts.append("equals")
                case "+": index += 1; parts.append("plus")
                case "-": index += 1; parts.append("minus")
                case "<": index += 1; parts.append("less than")
                case ">": index += 1; parts.append("greater than")
                case "/": index += 1; parts.append("over")
                case "*": index += 1; parts.append("times")
                case "&", "~": index += 1; parts.append(" ")
                default:
                    index += 1
                    // A run of letters is one name (d_n's "d", "max"); digits stay a number.
                    if c.isLetter || c.isNumber {
                        var run = String(c)
                        // A number keeps its decimal point ("1.41").
                        while c.isNumber, index < chars.count,
                              chars[index].isNumber || (chars[index] == "." && index + 1 < chars.count && chars[index + 1].isNumber) {
                            run.append(chars[index])
                            index += 1
                        }
                        parts.append(run)
                    } else {
                        parts.append(String(c))
                    }
                }
            }
            return parts.joined(separator: " ")
        }

        /// A script's or a command's argument: a group, a command, or one character.
        mutating func argument() -> String {
            while index < chars.count, chars[index] == " " { index += 1 }
            guard index < chars.count else { return "" }
            if chars[index] == "{" {
                index += 1
                return read(until: "}")
            }
            if chars[index] == "\\" { return command() }
            let c = chars[index]
            index += 1
            return String(c)
        }

        mutating func command() -> String {
            index += 1
            guard index < chars.count else { return "" }
            var name = ""
            if chars[index].isLetter {
                while index < chars.count, chars[index].isLetter { name.append(chars[index]); index += 1 }
            } else {
                name = String(chars[index])
                index += 1
            }
            if silent.contains(name) { return " " }
            if name == "{" { return "(" }
            if name == "}" { return ")" }
            if name == "frac" || name == "dfrac" || name == "tfrac" {
                let top = argument(), bottom = argument()
                return "\(top) over \(bottom)"
            }
            if name == "sqrt" {
                var degree: String?
                if index < chars.count, chars[index] == "[" {
                    index += 1
                    degree = read(until: "]")
                }
                let inner = argument()
                return degree.map { "the \($0) root of \(inner)" } ?? "the square root of \(inner)"
            }
            if literal.contains(name) { return argument() }
            if let word = symbols[name] { return word }
            if functions.contains(name) { return name }
            if greek.contains(name) { return name.hasPrefix("var") ? String(name.dropFirst(3)) : name }
            if let first = name.first, first.isUppercase, greek.contains(name.lowercased()) { return "capital \(name.lowercased())" }
            return name
        }
    }
}

/// Reads TeX into the text closest to its drawing (`WebMarkdownSpeech.glyphs(tex:)`).
private struct TeXGlyphs {
    let chars: [Character]
    var index = 0

    init(_ chars: [Character]) { self.chars = chars }

    mutating func read(until close: Character?) -> String {
        var out = ""
        while index < chars.count {
            let c = chars[index]
            if let close, c == close {
                index += 1
                return out
            }
            switch c {
            case "\\":
                out += command()
            case "{":
                index += 1
                out += read(until: "}")
            case "}":
                index += 1
            case "^", "_":
                index += 1
                out += Self.script(argument(), superscript: c == "^")
            case "-":
                index += 1
                out += "\u{2212}"
            case "&", "~":
                index += 1
                out += " "
            default:
                index += 1
                out.append(c)
            }
        }
        return out
    }

    /// One argument: a group, a command, or one character.
    mutating func argument() -> String {
        while index < chars.count, chars[index] == " " { index += 1 }
        guard index < chars.count else { return "" }
        let c = chars[index]
        if c == "{" {
            index += 1
            return read(until: "}")
        }
        if c == "\\" { return command() }
        index += 1
        return c == "-" ? "\u{2212}" : String(c)
    }

    mutating func command() -> String {
        index += 1
        guard index < chars.count else { return "" }
        let first = chars[index]
        guard first.isLetter else {
            index += 1
            switch first {
            case ",", ";", ":", " ", "\\": return " "
            case "!": return ""
            default: return String(first)
            }
        }
        var name = ""
        while index < chars.count, chars[index].isLetter {
            name.append(chars[index])
            index += 1
        }
        switch name {
        case "left", "right", "big", "Big", "bigg", "Bigg", "bigl", "bigr", "Bigl", "Bigr", "biggl", "biggr":
            // The delimiter after it draws as itself; `.` draws none.
            if index < chars.count, chars[index] == "." { index += 1 }
            return ""
        case "frac", "dfrac", "tfrac":
            let top = argument()
            let bottom = argument()
            return Self.grouped(top) + "/" + Self.grouped(bottom)
        case "sqrt":
            return "\u{221A}" + Self.grouped(argument())
        case "text", "textrm", "textbf", "textit", "mbox", "mathrm", "mathcal", "mathbb", "mathbf", "mathit", "mathsf",
             "mathtt", "mathscr", "mathfrak", "operatorname", "boldsymbol":
            return argument()
        case "quad", "qquad":
            return " "
        default:
            return Self.symbols[name] ?? name
        }
    }

    /// A fraction's part or a root's radicand: in parentheses when it is more than one term.
    static func grouped(_ text: String) -> String {
        text.count > 1 && text.contains(where: { !$0.isLetter && !$0.isNumber && $0 != "." }) ? "(\(text))" : text
    }

    /// A sub- or superscript in Unicode's raised or lowered letters when it has each one; else a superscript
    /// keeps a `^` (an exponent read flat would change the number) and a subscript reads on the line.
    static func script(_ text: String, superscript: Bool) -> String {
        let table = superscript ? raised : lowered
        let mapped = text.map { table[$0] ?? (table.values.contains($0) ? $0 : nil) }
        if !text.isEmpty, mapped.allSatisfy({ $0 != nil }) { return String(mapped.compactMap { $0 }) }
        return superscript ? "^" + grouped(text) : text
    }

    static let raised: [Character: Character] = [
        "0": "\u{2070}", "1": "\u{00B9}", "2": "\u{00B2}", "3": "\u{00B3}", "4": "\u{2074}", "5": "\u{2075}",
        "6": "\u{2076}", "7": "\u{2077}", "8": "\u{2078}", "9": "\u{2079}", "+": "\u{207A}", "\u{2212}": "\u{207B}",
        "=": "\u{207C}", "(": "\u{207D}", ")": "\u{207E}", "n": "\u{207F}", "i": "\u{2071}", "a": "\u{1D43}",
        "b": "\u{1D47}", "c": "\u{1D9C}", "d": "\u{1D48}", "e": "\u{1D49}", "k": "\u{1D4F}", "m": "\u{1D50}",
        "t": "\u{1D57}", "x": "\u{02E3}", "y": "\u{02B8}", "T": "\u{1D40}",
    ]

    static let lowered: [Character: Character] = [
        "0": "\u{2080}", "1": "\u{2081}", "2": "\u{2082}", "3": "\u{2083}", "4": "\u{2084}", "5": "\u{2085}",
        "6": "\u{2086}", "7": "\u{2087}", "8": "\u{2088}", "9": "\u{2089}", "+": "\u{208A}", "\u{2212}": "\u{208B}",
        "=": "\u{208C}", "(": "\u{208D}", ")": "\u{208E}", "a": "\u{2090}", "e": "\u{2091}", "o": "\u{2092}",
        "x": "\u{2093}", "h": "\u{2095}", "k": "\u{2096}", "l": "\u{2097}", "m": "\u{2098}", "n": "\u{2099}",
        "p": "\u{209A}", "s": "\u{209B}", "t": "\u{209C}", "i": "\u{1D62}", "j": "\u{2C7C}", "r": "\u{1D63}",
        "u": "\u{1D64}", "v": "\u{1D65}",
    ]

    static let symbols: [String: String] = [
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ε", "varepsilon": "ε", "zeta": "ζ",
        "eta": "η", "theta": "θ", "iota": "ι", "kappa": "κ", "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ",
        "pi": "π", "rho": "ρ", "sigma": "σ", "tau": "τ", "phi": "φ", "varphi": "φ", "chi": "χ", "psi": "ψ",
        "omega": "ω", "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ", "Pi": "Π", "Sigma": "Σ",
        "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
        "cdot": "·", "times": "×", "div": "÷", "pm": "±", "mp": "∓", "sim": "∼", "approx": "≈", "simeq": "≃",
        "equiv": "≡", "le": "≤", "leq": "≤", "ge": "≥", "geq": "≥", "ne": "≠", "neq": "≠", "ll": "≪", "gg": "≫",
        "infty": "∞", "partial": "∂", "nabla": "∇", "sum": "∑", "prod": "∏", "int": "∫", "in": "∈", "notin": "∉",
        "subset": "⊂", "subseteq": "⊆", "cup": "∪", "cap": "∩", "forall": "∀", "exists": "∃", "to": "→",
        "rightarrow": "→", "leftarrow": "←", "Rightarrow": "⇒", "Leftarrow": "⇐", "mapsto": "↦", "ldots": "…",
        "dots": "…", "cdots": "⋯", "circ": "∘", "prime": "′", "lfloor": "⌊", "rfloor": "⌋", "lceil": "⌈",
        "rceil": "⌉", "langle": "⟨", "rangle": "⟩", "vert": "|", "mid": "|",
    ]
}
