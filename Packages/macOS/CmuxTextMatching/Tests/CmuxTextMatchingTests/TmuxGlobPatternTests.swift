import CmuxTextMatching
import Darwin
import Testing

@Suite struct TmuxGlobPatternTests {
    @Test(arguments: [
        ("*", "", true),
        ("*", "anything at all", true),
        ("a*c", "abbbc", true),
        ("a*c", "abbbd", false),
        ("a?c", "abc", true),
        ("a?c", "ac", false),
        ("?", "", false),
        ("[a-c]x", "bx", true),
        ("[a-c]x", "dx", false),
        ("[!a-c]x", "dx", true),
        ("[!a-c]x", "bx", false),
        ("[^a-c]x", "dx", true),
        ("[^a-c]x", "ax", false),
        ("[]]", "]", true),
        ("[!]]", "]", false),
        ("[a-]", "-", true),
        ("\\*", "*", true),
        ("\\*", "x", false),
        ("\\?", "?", true),
        ("a[", "a[", false), // an unterminated bracket is an error to fnmatch, so nothing matches
        ("a\\", "a\\", false), // so is a trailing backslash
        ("[[:digit:]]*", "42 lines", true),
        ("[[:digit:]]*", "lines", false),
        ("*/*", "a/b", true), // no FNM_PATHNAME: * crosses slashes
        ("*", ".hidden", true), // no FNM_PERIOD
        ("ABC", "abc", false),
    ])
    func matchesWhole(pattern: String, text: String, expected: Bool) {
        #expect(TmuxGlobPattern(pattern, caseInsensitive: false).matchesWhole(text) == expected)
    }

    @Test func aC1ControlIsAControlAndNotPrintable() {
        // U+0080...U+009F are controls by their Unicode category, like ASCII's 0...31.
        for scalar in ["\u{80}", "\u{9F}"] {
            #expect(TmuxGlobPattern("[[:cntrl:]]", caseInsensitive: false).matchesWhole(scalar))
            #expect(!TmuxGlobPattern("[[:print:]]", caseInsensitive: false).matchesWhole(scalar))
            #expect(!TmuxGlobPattern("[[:graph:]]", caseInsensitive: false).matchesWhole(scalar))
            #expect(!TmuxGlobPattern("[[:punct:]]", caseInsensitive: false).matchesWhole(scalar))
        }
    }

    /// Each class checked scalar by scalar against the plain definitions: ASCII by its
    /// ranges, everything else by its Unicode properties.
    @Test(arguments: ["alnum", "alpha", "blank", "cntrl", "digit", "graph", "lower", "print", "punct", "space", "upper", "xdigit"])
    func characterClassesMatchTheirDefinitions(name: String) {
        let pattern = TmuxGlobPattern("[[:\(name):]]", caseInsensitive: false)
        let scalars = (UInt32(0)...0x3100).compactMap(Unicode.Scalar.init)
            + [0xA0, 0x1680, 0x2028, 0xFEFF, 0xFFFD, 0x1D400, 0x1F600, 0xE0001].compactMap(Unicode.Scalar.init)
        for scalar in scalars {
            let expected = Self.referenceClass(name, contains: scalar)
            #expect(pattern.matchesWhole(String(scalar)) == expected, "[[:\(name):]] U+\(String(scalar.value, radix: 16))")
        }
    }

    private static func referenceClass(_ name: String, contains character: Unicode.Scalar) -> Bool {
        let scalar = character.value
        let properties = character.properties
        let isASCII = scalar <= 127
        let isUpper = isASCII ? (0x41...0x5A).contains(scalar) : properties.isUppercase
        let isLower = isASCII ? (0x61...0x7A).contains(scalar) : properties.isLowercase
        let isAlpha = isASCII ? isUpper || isLower : properties.isAlphabetic
        let isDigit = (0x30...0x39).contains(scalar)
        let isControl = isASCII ? scalar < 0x20 || scalar == 0x7F : properties.generalCategory == .control
        let isSpace = isASCII ? scalar == 0x20 || (0x09...0x0D).contains(scalar) : properties.isWhitespace
        let isGraph = isASCII ? (0x21...0x7E).contains(scalar) : !properties.isWhitespace && !isControl
        switch name {
        case "alnum": return isAlpha || isDigit
        case "alpha": return isAlpha
        case "blank": return scalar == 0x20 || scalar == 0x09
        case "cntrl": return isControl
        case "digit": return isDigit
        case "graph": return isGraph
        case "lower": return isLower
        case "print": return isGraph || scalar == 0x20
        case "punct": return isGraph && !isAlpha && !isDigit
        case "space": return isSpace
        case "upper": return isUpper
        default: return isDigit || (0x41...0x46).contains(scalar) || (0x61...0x66).contains(scalar)
        }
    }

    @Test func caseFold() {
        #expect(TmuxGlobPattern("ABC", caseInsensitive: true).matchesWhole("abc"))
        #expect(TmuxGlobPattern("[A-C]", caseInsensitive: true).matchesWhole("b"))
        #expect(!TmuxGlobPattern("[a-c]", caseInsensitive: false).matchesWhole("B"))
    }

    /// tmux find-window wraps the string as `*s*`, so a glob finds a substring.
    @Test func firstMatchFindsTheSubstring() throws {
        let line = "error: disk full on /dev/sda1"
        let pattern = TmuxGlobPattern("disk*full", caseInsensitive: false)
        let range = try #require(pattern.firstMatch(in: line))
        #expect(line[range] == "disk full")
        #expect(TmuxGlobPattern("sd?1", caseInsensitive: false).firstMatch(in: line).map { String(line[$0]) } == "sda1")
        #expect(TmuxGlobPattern("nope", caseInsensitive: false).firstMatch(in: line) == nil)
    }

    @Test func firstMatchIsLeftmostThenShortest() throws {
        let line = "abXabYab"
        let range = try #require(TmuxGlobPattern("a*b", caseInsensitive: false).firstMatch(in: line))
        #expect(line.distance(from: line.startIndex, to: range.lowerBound) == 0)
        #expect(line[range] == "ab")
    }

    @Test func firstMatchHandlesNonASCII() throws {
        let line = "café ☕ ready"
        let range = try #require(TmuxGlobPattern("☕ r?ady", caseInsensitive: false).firstMatch(in: line))
        #expect(line[range] == "☕ ready")
    }

    /// The glob must agree with fnmatch(3), which is what tmux calls.
    @Test(arguments: [false, true])
    func agreesWithDarwinFnmatch(caseInsensitive: Bool) {
        var generator = DeterministicGenerator(seed: 0x5EED_F00D)
        // Each pattern piece comes with texts that may or may not satisfy it, so about
        // half the generated pairs are built to come close to matching.
        let pieces: [(pattern: String, samples: [String])] = [
            ("a", ["a", "A"]), ("b", ["b"]), ("C", ["C", "c"]), ("-", ["-"]), ("/", ["/"]), (".", ["."]),
            ("*", ["", "ab", "/x", "]["]), ("?", ["x", "/", "."]), ("[ab]", ["a", "b", "B"]), ("[!a]", ["b", "a"]),
            ("[^b]", ["a", "b"]), ("[a-c]", ["b", "B", "d"]), ("[A-C]", ["B", "b"]), ("[]a]", ["]", "a"]),
            ("[a-]", ["-", "a"]), ("\\*", ["*", "x"]), ("\\a", ["a"]), ("[[:digit:]]", ["1", "x"]),
            ("[[:upper:]]", ["A", "a"]), ("[[:alpha:]]", ["q", "1"]), ("[", ["["]), ("\\", ["\\"]), ("]", ["]"]),
            ("[[.a.]]", ["a"]), ("[a\\-c]", ["-", "b"]), ("[z-a]", ["m"]), ("1", ["1"]), ("[!]-a]", ["^", "b"]),
        ]
        let noise = ["a", "b", "c", "A", "B", "C", "-", "/", ".", "*", "?", "[", "]", "\\", "1", "x", ""]
        var checked = 0
        var positives = 0
        for _ in 0..<1_000 {
            let chosen = (0..<generator.next(upTo: 4) + 1).map { _ in pieces[generator.next(upTo: pieces.count)] }
            let pattern = chosen.map(\.pattern).joined()
            let text: String
            if generator.next(upTo: 2) == 0 {
                text = chosen.map { $0.samples[generator.next(upTo: $0.samples.count)] }.joined()
            } else {
                text = (0..<generator.next(upTo: 5)).map { _ in noise[generator.next(upTo: noise.count)] }.joined()
            }
            // A pattern ending in an unescaped backslash never matches in glibc or current
            // macOS, but macOS 15's fnmatch reads that backslash as a literal one. Hold those
            // patterns to the no-match answer so the test means the same thing on every Mac.
            let trailingBackslashes = pattern.reversed().prefix { $0 == "\\" }.count
            let expected = trailingBackslashes % 2 == 1
                ? false
                : fnmatch(pattern, text, caseInsensitive ? FNM_CASEFOLD : 0) == 0
            let actual = TmuxGlobPattern(pattern, caseInsensitive: caseInsensitive).matchesWhole(text)
            #expect(actual == expected, "pattern \(pattern) text \(text)")
            checked += 1
            if expected { positives += 1 }
        }
        #expect(checked == 1_000)
        // The generated set must exercise matches, not only rejections.
        #expect(positives >= 200, "only \(positives) generated pairs match")
    }
}

/// A small xorshift generator so the differential cases are the same on every run.
private struct DeterministicGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next(upTo bound: Int) -> Int {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Int(state % UInt64(bound))
    }
}
