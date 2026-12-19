import Foundation

/// The Swift port of `Fixtures/transcript_fixtures.py`: the same transcripts, byte for byte, for the same set, seed
/// and size (`jsonLines` hashes to the Python script's `--sha`; the fixture test checks it). The benches of the old
/// views (React on the Mac, UIKit on the phone) load the Python output; the Metal view builds them here, so a phone
/// needs no 100 MB file pushed to it.
public enum TranscriptFixtures {
    public enum Set: Equatable, Sendable {
        case mixed(count: Int)
        case markdownHuge(bytes: Int)
        case diffHuge(lines: Int)
        case codeHuge(lines: Int)
        case stream(bytes: Int)

        /// `mixed-1k`, `mixed-10000`, `markdown-huge`, `diff-huge`, `code-huge`, `stream`; `size` as the script's.
        public init?(name: String, size: Int? = nil) {
            if name.hasPrefix("mixed-") {
                let count = name.dropFirst("mixed-".count).replacingOccurrences(of: "k", with: "000")
                guard let value = Int(count) else { return nil }
                self = .mixed(count: value)
                return
            }
            switch name {
            case "markdown-huge": self = .markdownHuge(bytes: size ?? 100_000_000)
            case "diff-huge": self = .diffHuge(lines: size ?? 200_000)
            case "code-huge": self = .codeHuge(lines: size ?? 200_000)
            case "stream": self = .stream(bytes: size ?? 200_000)
            default: return nil
            }
        }
    }

    public static func items(_ set: Set, seed: UInt64 = 1) -> [TranscriptItem] {
        var generator = Generator(seed: seed)
        switch set {
        case .mixed(let count): return generator.mixed(count)
        case .markdownHuge(let bytes): return generator.markdownHuge(bytes)
        case .diffHuge(let lines): return generator.diffHuge(lines)
        case .codeHuge(let lines): return generator.codeHuge(lines)
        case .stream(let bytes): return generator.stream(bytes)
        }
    }

    /// The script's JSONL for these items (its `json.dumps(separators=(",", ":"), ensure_ascii=False)`).
    public static func jsonLines(_ items: [TranscriptItem]) -> [UInt8] {
        var out: [UInt8] = []
        for item in items {
            out.append(contentsOf: Array("{\"id\":".utf8))
            appendJSONString(Array(item.id.utf8), to: &out)
            out.append(contentsOf: Array(",\"role\":".utf8))
            appendJSONString(Array((item.role == .user ? "user" : "assistant").utf8), to: &out)
            out.append(contentsOf: Array(",\"kind\":".utf8))
            appendJSONString(Array(kindName(item.kind).utf8), to: &out)
            if item.kind == .tool || item.kind == .diff {
                out.append(contentsOf: Array(",\"title\":".utf8))
                appendJSONString(Array(item.title.utf8), to: &out)
                out.append(contentsOf: Array(",\"status\":".utf8))
                appendJSONString(Array((item.status == .failed ? "failed" : "completed").utf8), to: &out)
            }
            out.append(contentsOf: Array(",\"text\":".utf8))
            appendJSONString(item.text, to: &out)
            if item.kind == .image {
                out.append(contentsOf: Array(",\"w\":\(Int(item.imageSize.width)),\"h\":\(Int(item.imageSize.height))".utf8))
            }
            out.append(contentsOf: Array("}\n".utf8))
        }
        return out
    }

    private static func kindName(_ kind: TranscriptItem.Kind) -> String {
        switch kind {
        case .text: return "text"
        case .thought: return "thought"
        case .tool: return "tool"
        case .diff: return "diff"
        case .image: return "image"
        }
    }

    private static func appendJSONString(_ bytes: [UInt8], to out: inout [UInt8]) {
        out.append(UInt8(ascii: "\""))
        let hex = Array("0123456789abcdef".utf8)
        for byte in bytes {
            switch byte {
            case UInt8(ascii: "\""): out.append(contentsOf: [92, 34])
            case UInt8(ascii: "\\"): out.append(contentsOf: [92, 92])
            case 10: out.append(contentsOf: [92, UInt8(ascii: "n")])
            case 13: out.append(contentsOf: [92, UInt8(ascii: "r")])
            case 9: out.append(contentsOf: [92, UInt8(ascii: "t")])
            case 8: out.append(contentsOf: [92, UInt8(ascii: "b")])
            case 12: out.append(contentsOf: [92, UInt8(ascii: "f")])
            case 0..<32:
                out.append(contentsOf: Array("\\u00".utf8))
                out.append(hex[Int(byte >> 4)])
                out.append(hex[Int(byte & 15)])
            default: out.append(byte)
            }
        }
        out.append(UInt8(ascii: "\""))
    }
}

/// splitmix64, the script's `Rng`.
struct FixtureRng {
    var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
}

private let fixtureWords: [[UInt8]] = (
    "the agent reads file and then runs tests before it writes a patch for review while the build "
        + "finishes on fleet with every check green except one flaky step that retries once more so we "
        + "can land change pane scroll view frame layout glyph atlas metal render cache prefix sum height "
        + "stream token message transcript selection anchor offset index row block line text code diff"
).split(separator: " ").map { Array($0.utf8) }

private let fixtureCode: [[UInt8]] = [
    "fn layout(blocks: &[Block], width: f32) -> Vec<Line> {",
    "    let mut lines = Vec::with_capacity(blocks.len() * 4);",
    "    for (index, block) in blocks.iter().enumerate() {",
    "        let height = measure(block, width); // cached per width",
    "        lines.push(Line { index, height, top: 0.0 });",
    "    }",
    "    if lines.is_empty() { return Vec::new(); }",
    "    let label = format!(\"{} lines\", lines.len());",
    "    lines",
    "}",
    "struct Atlas { width: u32, height: u32, shelves: Vec<Shelf> }",
    "const MAX_GLYPHS: usize = 65_536;",
].map { Array($0.utf8) }

private let fixtureLangs: [[UInt8]] = ["rust", "swift", "ts", "python"].map { Array($0.utf8) }

private struct Generator {
    var rng: FixtureRng
    init(seed: UInt64) { rng = FixtureRng(seed: seed) }

    mutating func word() -> [UInt8] { fixtureWords[rng.below(fixtureWords.count)] }

    mutating func sentence() -> [UInt8] {
        let count = 6 + rng.below(14)
        var words: [[UInt8]] = []
        words.reserveCapacity(count)
        for _ in 0..<count { words.append(word()) }
        let style = rng.below(10)
        if style == 0 {
            words[1] = [UInt8(ascii: "`")] + words[1] + [UInt8(ascii: "`")]
        } else if style == 1 {
            words[2] = Array("**".utf8) + words[2] + Array("**".utf8)
        } else if style == 2 {
            words[0] = [UInt8(ascii: "[")] + words[0] + Array("](https://cmux.dev/".utf8) + words[0]
                + [UInt8(ascii: ")")]
        }
        var text = join(words, UInt8(ascii: " "))
        if let first = text.first, first >= UInt8(ascii: "a"), first <= UInt8(ascii: "z") { text[0] = first - 32 }
        text.append(UInt8(ascii: "."))
        return text
    }

    mutating func paragraph() -> [UInt8] {
        let count = 1 + rng.below(4)
        var parts: [[UInt8]] = []
        for _ in 0..<count { parts.append(sentence()) }
        return join(parts, UInt8(ascii: " "))
    }

    mutating func codeBlock(lines: Int) -> [UInt8] {
        let lang = fixtureLangs[rng.below(fixtureLangs.count)]
        let start = rng.below(fixtureCode.count)
        var out = Array("```".utf8) + lang + [10]
        out.reserveCapacity(lines * 48)
        for i in 0..<lines {
            if i > 0 { out.append(10) }
            out.append(contentsOf: fixtureCode[(start + i) % fixtureCode.count])
        }
        out.append(contentsOf: Array("\n```".utf8))
        return out
    }

    mutating func table() -> [UInt8] {
        var rows: [[UInt8]] = [Array("| step | ms | state |".utf8), Array("| --- | ---: | --- |".utf8)]
        let count = 2 + rng.below(5)
        for _ in 0..<count {
            let name = word()
            let ms = rng.below(5000)
            rows.append(Array("| ".utf8) + name + Array(" | \(ms) | ok |".utf8))
        }
        return join(rows, 10)
    }

    mutating func bulletList() -> [UInt8] {
        let count = 2 + rng.below(5)
        var rows: [[UInt8]] = []
        for _ in 0..<count { rows.append(Array("- ".utf8) + sentence()) }
        return join(rows, 10)
    }

    mutating func assistantMarkdown() -> [UInt8] {
        var parts: [[UInt8]] = []
        let count = 1 + rng.below(4)
        for _ in 0..<count {
            let kind = rng.below(10)
            if kind < 5 {
                parts.append(paragraph())
            } else if kind < 7 {
                parts.append(bulletList())
            } else if kind < 9 {
                let lines = 3 + rng.below(18)
                parts.append(codeBlock(lines: lines))
            } else {
                parts.append(table())
            }
        }
        if rng.below(6) == 0 {
            var heading = sentence()
            while heading.last == UInt8(ascii: ".") { heading.removeLast() }
            parts.insert(Array("## ".utf8) + heading, at: 0)
        }
        return join(parts, [10, 10])
    }

    mutating func diffText(lines: Int) -> [UInt8] {
        var out: [[UInt8]] = [Array("--- a/src/transcript/layout.rs".utf8), Array("+++ b/src/transcript/layout.rs".utf8)]
        out.reserveCapacity(lines + lines / 6 + 2)
        var line = 1 + rng.below(400)
        var emitted = 0
        let marks: [UInt8] = [UInt8(ascii: " "), UInt8(ascii: "+"), UInt8(ascii: "-")]
        while emitted < lines {
            let hunk = min(lines - emitted, 6 + rng.below(20))
            out.append(Array("@@ -\(line),\(hunk) +\(line),\(hunk) @@".utf8))
            for _ in 0..<hunk {
                let mark = marks[rng.below(3)]
                out.append([mark] + fixtureCode[rng.below(fixtureCode.count)])
            }
            emitted += hunk
            line += hunk + rng.below(40)
        }
        return join(out, 10)
    }

    static func itemID(_ index: Int) -> String {
        let digits = String(index)
        return "m" + String(repeating: "0", count: max(0, 6 - digits.count)) + digits
    }

    mutating func mixed(_ count: Int) -> [TranscriptItem] {
        var items: [TranscriptItem] = []
        items.reserveCapacity(count)
        for index in 0..<count {
            let id = Self.itemID(index)
            if index % 2 == 0 {
                items.append(TranscriptItem(id: id, role: .user, kind: .text, text: paragraph()))
                continue
            }
            let pick = rng.below(20)
            if pick < 12 {
                items.append(TranscriptItem(id: id, role: .assistant, kind: .text, text: assistantMarkdown()))
            } else if pick < 15 {
                let title = "Run `cargo test -p " + String(decoding: word(), as: UTF8.self) + "`"
                let status: TranscriptItem.Status = rng.below(8) == 0 ? .failed : .completed
                let lineCount = 2 + rng.below(8)
                var lines: [[UInt8]] = []
                for _ in 0..<lineCount { lines.append(fixtureCode[rng.below(fixtureCode.count)]) }
                items.append(TranscriptItem(id: id, role: .assistant, kind: .tool, title: title, status: status,
                                            text: join(lines, 10)))
            } else if pick < 18 {
                let lines = 4 + rng.below(30)
                items.append(TranscriptItem(id: id, role: .assistant, kind: .diff, title: "Edit layout.rs",
                                            status: .completed, text: diffText(lines: lines)))
            } else if pick < 19 {
                items.append(TranscriptItem(id: id, role: .assistant, kind: .thought, text: paragraph()))
            } else {
                let width = 640 + 8 * rng.below(80)
                let height = 360 + 8 * rng.below(60)
                items.append(TranscriptItem(id: id, role: .assistant, kind: .image, string: "screenshot.png",
                                            imageSize: CGSize(width: width, height: height)))
            }
        }
        return items
    }

    mutating func joinedMarkdown(bytes size: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(size + 4096)
        var total = 0
        while total < size {
            let piece = assistantMarkdown()
            if !out.isEmpty { out.append(contentsOf: [10, 10]) }
            out.append(contentsOf: piece)
            total += piece.count + 2
        }
        return out
    }

    mutating func markdownHuge(_ size: Int) -> [TranscriptItem] {
        let body = joinedMarkdown(bytes: size)
        return [
            TranscriptItem(id: Self.itemID(0), role: .user, kind: .text, string: "Paste the whole design doc."),
            TranscriptItem(id: Self.itemID(1), role: .assistant, kind: .text, text: body),
        ]
    }

    mutating func diffHuge(_ lines: Int) -> [TranscriptItem] {
        let body = diffText(lines: lines)
        return [
            TranscriptItem(id: Self.itemID(0), role: .user, kind: .text, string: "Rewrite the layout module."),
            TranscriptItem(id: Self.itemID(1), role: .assistant, kind: .diff, title: "Edit layout.rs",
                           status: .completed, text: body),
        ]
    }

    mutating func codeHuge(_ lines: Int) -> [TranscriptItem] {
        let body = codeBlock(lines: lines)
        return [
            TranscriptItem(id: Self.itemID(0), role: .user, kind: .text, string: "Print the generated file."),
            TranscriptItem(id: Self.itemID(1), role: .assistant, kind: .text, text: body),
        ]
    }

    mutating func stream(_ size: Int) -> [TranscriptItem] {
        [TranscriptItem(id: "stream", role: .assistant, kind: .text, text: joinedMarkdown(bytes: size))]
    }
}

private func join(_ parts: [[UInt8]], _ separator: UInt8) -> [UInt8] { join(parts, [separator]) }

private func join(_ parts: [[UInt8]], _ separator: [UInt8]) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(parts.reduce(0) { $0 + $1.count + separator.count })
    for (index, part) in parts.enumerated() {
        if index > 0 { out.append(contentsOf: separator) }
        out.append(contentsOf: part)
    }
    return out
}
