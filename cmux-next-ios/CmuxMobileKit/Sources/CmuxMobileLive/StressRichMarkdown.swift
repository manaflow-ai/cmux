// DEBUG and Demo builds only: assistant messages for the stress chat's bench (`CMUX_MOBILE_STRESS_RICH`).
#if DEBUG
import Foundation

/// Markdown in the proportions a real Codex chat holds, so the bench's list has the rows a real chat has
/// (the bench's recorded turns are short mock-Codex answers). The proportions were counted off a recorded
/// real chat (2026-12-09, 118 answers; only counts, no text): 8% hold a table (up to 14 columns), 16% fenced
/// code, 6% nested lists, 5% headings, 3% quotes, 18% links, 40% inline code, 3% inline math, 2% right-to-left
/// text, 3% emoji, and the lengths run from a line (median 300 characters) to 30 KB (p90 4.7 KB).
/// `hosted` adds what the list draws in SwiftUI instead of natively: display math and more inline math.
/// A message is the same each run (its index seeds it).
enum StressRichMarkdown {
    static func message(index: Int, hosted: Bool) -> String {
        var rng = Seed(UInt64(index) &* 0x9E37_79B9_7F4A_7C15 &+ 0xC0DE)
        var parts: [String] = []
        if rng.chance(0.05) { parts.append("## " + words(&rng, 3, 7).capitalized) }
        // Length: median 300 characters, p90 about 4.7 KB, a rare 30 KB answer.
        let unit = rng.unit()
        let length = Int(min(30_000, 300 * pow(unit < 0.5 ? 0.35 + unit : 1 + (unit - 0.5) * 2.2, unit < 0.5 ? 1 : (unit < 0.9 ? 9 : 28))))
        parts.append(paragraphs(&rng, length: max(length, 80)))
        if rng.chance(0.40) { parts.append("Run `" + words(&rng, 1, 2).replacingOccurrences(of: " ", with: "_") + "()` and check `" + words(&rng, 1, 1) + ".swift`.") }
        if rng.chance(0.18) { parts.append("See [\(words(&rng, 2, 4))](https://example.com/\(words(&rng, 1, 1))) and [the notes](https://example.com/notes/\(rng.next() % 900)).") }
        if rng.chance(0.06) {
            parts.append("- \(words(&rng, 3, 8))\n  - \(words(&rng, 3, 8))\n    - \(words(&rng, 3, 8))\n  - \(words(&rng, 3, 8))\n- \(words(&rng, 3, 8))")
        }
        if rng.chance(0.03) { parts.append("> " + words(&rng, 8, 20)) }
        if rng.chance(0.08) { parts.append(table(&rng)) }
        if rng.chance(0.16) { parts.append(code(&rng)) }
        if rng.chance(0.02) { parts.append("هذا نص عربي يوضح الاتجاه من اليمين إلى اليسار مع كلمات إنجليزية mixed in \(words(&rng, 2, 3)) ثم يستمر النص.") }
        if rng.chance(0.03) { parts.append("Done \u{1F680} \u{2705} \(words(&rng, 3, 6)) \u{1F389}") }
        if rng.chance(hosted ? 0.15 : 0.03) { parts.append("The bound is $O(n \\log n)$ and $x_{i}^{2} + y_{i}^{2} = r^{2}$ for each $i$.") }
        if hosted, rng.chance(0.15) {
            parts.append("$$\n\\int_0^1 x^{\(rng.next() % 5 + 2)}\\,dx = \\frac{1}{\(rng.next() % 5 + 3)}\n$$")
        }
        return parts.joined(separator: "\n\n")
    }

    private static let vocabulary = ["list", "row", "height", "measure", "scroll", "frame", "cache", "layout", "page", "turn", "tool", "diff",
                                     "stream", "token", "chunk", "queue", "index", "offset", "window", "render", "commit", "reload", "anchor",
                                     "budget", "native", "hosted", "cell", "view", "state", "event", "batch", "spill", "seed", "trim"]

    private static func words(_ rng: inout Seed, _ low: Int, _ high: Int) -> String {
        let count = low + Int(rng.next() % UInt64(high - low + 1))
        return (0..<count).map { _ in vocabulary[Int(rng.next() % UInt64(vocabulary.count))] }.joined(separator: " ")
    }

    private static func paragraphs(_ rng: inout Seed, length: Int) -> String {
        var out: [String] = []
        var total = 0
        while total < length {
            var sentence = words(&rng, 6, 18)
            sentence = sentence.prefix(1).uppercased() + sentence.dropFirst() + "."
            if rng.chance(0.12), !out.isEmpty { out.append("\n\n" + sentence); total += sentence.count + 2; continue }
            out.append(sentence)
            total += sentence.count + 1
        }
        return out.joined(separator: " ").replacingOccurrences(of: " \n\n", with: "\n\n")
    }

    private static func table(_ rng: inout Seed) -> String {
        // Most are narrow; one in five is wide (up to 14 columns).
        let columns = rng.chance(0.2) ? 8 + Int(rng.next() % 7) : 2 + Int(rng.next() % 3)
        let rows = 2 + Int(rng.next() % 6)
        let head = (0..<columns).map { "col\($0 + 1)" }
        var lines = ["| " + head.joined(separator: " | ") + " |", "|" + String(repeating: " --- |", count: columns)]
        for _ in 0..<rows { lines.append("| " + (0..<columns).map { _ in words(&rng, 1, 3) }.joined(separator: " | ") + " |") }
        return lines.joined(separator: "\n")
    }

    private static func code(_ rng: inout Seed) -> String {
        let language = ["swift", "rust", "python", "bash", "go", "diff", ""][Int(rng.next() % 7)]
        let count = 3 + Int(rng.next() % (rng.chance(0.2) ? 60 : 12))
        let body = (0..<count).map { line in "    let \(words(&rng, 1, 1).replacingOccurrences(of: " ", with: "_"))\(line) = \(rng.next() % 1000) // \(words(&rng, 2, 6))" }
        return "```\(language)\n" + body.joined(separator: "\n") + "\n```"
    }

    /// A fixed-seed generator (xorshift64*): the same messages each launch.
    struct Seed {
        private var state: UInt64
        init(_ seed: UInt64) { state = seed == 0 ? 0x2545_F491_4F6C_DD1D : seed }
        mutating func next() -> UInt64 {
            state ^= state >> 12
            state ^= state << 25
            state ^= state >> 27
            return state &* 0x2545_F491_4F6C_DD1D
        }
        mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
        mutating func chance(_ probability: Double) -> Bool { unit() < probability }
    }
}
#endif
