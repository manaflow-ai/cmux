// l10n-allow-file: test output, not shipped UI.
import CmuxNextPalette
import Foundation
import Testing

/// RFD 0199 section 9: Search All Windows tested every line of every tab on each key, so 50
/// agent tabs (4,000 terminal rows plus 20,000 transcript lines each, 1.2M lines) cost a full
/// pass per key however much of the query was typed. The corpus now searches in Rust
/// (cmux-palette-ranker `global_search`): a key that extends the query tests only the lines the
/// previous one reached. These tests hold that bound and check every narrowed answer against
/// the scan the corpus used to run (`oracle`, kept here verbatim).
struct GlobalSearchScaleTests {
    static let terminalRows = 4_000
    static let transcriptLines = 20_000
    /// Twelve characters, typed one at a time. Every line holds "crate-" and "bu", so keys 1-7
    /// and 9-11's first word match much of the corpus; "crate-42" holds 1% of the lines.
    static let query = "crate-42 bui"

    struct Built {
        var corpus: GlobalSearchCorpus
        /// Each tab's texts, lowercased, for the oracle.
        var lowered: [[[String]]]
        var lines: Int
    }

    static func text(tab: Int, terminal: Bool, generation: Int = 0) -> GlobalSearchCorpus.Content {
        let count = terminal ? terminalRows : transcriptLines
        let lines = (0..<count).map { row -> String in
            let crate = (row &+ generation) % 100
            if row % 37 == 0 { return "Café ☕ ÜBER crate-\(crate) Build \(tab).\(row)" }
            return terminal ? "$ cargo build -p crate-\(crate) --release # \(tab).\(row)"
                : "tab \(tab) line \(row): built crate-\(crate) in \(row % 9) s"
        }
        return GlobalSearchCorpus.Content(origin: terminal ? .terminal : .transcript("claude"), lines: lines)
    }

    static func build(tabs: Int) -> Built {
        let sources = (0..<tabs).map { GlobalSearchCorpus.Source(tabID: "t\($0)", title: "agent tab \($0)", terminal: nil, agent: nil) }
        var corpus = GlobalSearchCorpus(titles: sources)
        var lowered: [[[String]]] = []
        for tab in 0..<tabs {
            let texts = [text(tab: tab, terminal: false), text(tab: tab, terminal: true)]
            corpus.apply(GlobalSearchCorpus.Read(index: tab, texts: texts, unreadable: false))
            lowered.append(texts.map { $0.lines.map { $0.lowercased() } })
        }
        return Built(corpus: corpus, lowered: lowered, lines: tabs * (terminalRows + transcriptLines))
    }

    /// The scan `GlobalSearchCorpus.hits` ran before RFD 0199 section 9, line for line: every
    /// line of every tab on every key.
    static func oracle(_ corpus: GlobalSearchCorpus, lowered: [[[String]]], words: [String],
                       limit: Int = GlobalSearchCorpus.limit) -> (hits: [GlobalSearchCorpus.Hit], limited: Bool) {
        guard !words.isEmpty else { return ([], false) }
        var titled: [GlobalSearchCorpus.Hit] = []
        var others: [GlobalSearchCorpus.Hit] = []
        for (position, document) in corpus.documents.enumerated() {
            let remaining = words.filter { !document.loweredTitle.contains($0) }
            var best: (line: String, origin: GlobalSearchCorpus.Origin)?
            var count = 0
            for (offset, text) in document.texts.enumerated() {
                let lowered = lowered[position][offset]
                let needs = remaining.isEmpty ? words : remaining
                for index in lowered.indices.reversed() where needs.allSatisfy({ lowered[index].contains($0) }) {
                    if best == nil { best = (text.lines[index], text.origin) }
                    count += 1
                }
            }
            let hit = { (titleMatched: Bool) in
                GlobalSearchCorpus.Hit(tabID: document.tabID, line: best?.line, origin: best?.origin, count: count,
                                       titleMatched: titleMatched)
            }
            if remaining.isEmpty {
                titled.append(hit(true))
            } else if best != nil {
                others.append(hit(false))
            }
        }
        let all = titled + others
        return (Array(all.prefix(limit)), all.count > limit)
    }

    static func millis(_ body: () async -> Void) async -> Double {
        let start = ContinuousClock.now
        await body()
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15
    }

    @Test(arguments: [10, 50])
    func testExtendingKeystrokesScanOnlyPreviousMatches(tabs: Int) async {
        var built = Self.build(tabs: tabs)
        var scanned: [Int] = []
        var newMs: [Double] = []
        var oldMs: [Double] = []
        let keys = Array(Self.query)
        for key in 1...keys.count {
            let words = GlobalSearchCorpus.words(String(keys.prefix(key)))
            // A read landing mid-typing drops only that tab's reach (key 11 rescans tab 3 whole).
            if key == 11 {
                let texts = [Self.text(tab: 3, terminal: false, generation: 1), Self.text(tab: 3, terminal: true, generation: 1)]
                built.corpus.apply(GlobalSearchCorpus.Read(index: 3, texts: texts, unreadable: false))
                built.lowered[3] = texts.map { $0.lines.map { $0.lowercased() } }
            }
            var found: (hits: [GlobalSearchCorpus.Hit], limited: Bool, linesScanned: Int) = ([], false, 0)
            newMs.append(await Self.millis { found = await built.corpus.hits(words) })
            var expected: (hits: [GlobalSearchCorpus.Hit], limited: Bool) = ([], false)
            oldMs.append(await Self.millis { expected = Self.oracle(built.corpus, lowered: built.lowered, words: words) })
            #expect(found.hits == expected.hits, "key \(key) (\(words)): the narrowed answer differs from a full scan")
            #expect(found.limited == expected.limited, "key \(key): limited differs")
            scanned.append(found.linesScanned)
        }
        let last = scanned.last ?? .max
        print("GlobalSearchScaleTests tabs=\(tabs) lines=\(built.lines) linesScanned per key=\(scanned)"
            + " key12=\(last) (\(String(format: "%.2f", 100 * Double(last) / Double(built.lines)))%; before: \(built.lines) every key)")
        print("GlobalSearchScaleTests tabs=\(tabs) ms per key, before (Swift scan) -> after: "
            + zip(oldMs, newMs).map { String(format: "%.1f->%.1f", $0, $1) }.joined(separator: " "))
        #expect(Double(last) <= 0.02 * Double(built.lines), "key 12 tested \(last) of \(built.lines) lines: more than 2%")
    }

    /// Fails open: a loaded host (more runnable work than cores) times the host, not the search.
    static func hostIsLoaded() -> Bool {
        var loads = [Double](repeating: 0, count: 3)
        guard getloadavg(&loads, 3) == 3 else { return false }
        return loads[0] > Double(ProcessInfo.processInfo.activeProcessorCount)
    }

    @Test func testFirstKeystrokeBudget() async {
        let built = Self.build(tabs: 50)
        // The first search hands the read texts to the Rust corpus; time it apart from the key.
        let handOff = await Self.millis { _ = await built.corpus.hits(["zzzz-none"]) }
        var samples: [Double] = []
        var oldSamples: [Double] = []
        for _ in 0..<5 {
            // "zzzz-none" then "c": not an extension, so "c" scans every line (each one matches).
            _ = await built.corpus.hits(["zzzz-none"])
            samples.append(await Self.millis { _ = await built.corpus.hits(["c"]) })
        }
        for _ in 0..<3 {
            oldSamples.append(await Self.millis { _ = Self.oracle(built.corpus, lowered: built.lowered, words: ["c"]) })
        }
        let median = samples.sorted()[samples.count / 2]
        let oldMedian = oldSamples.sorted()[oldSamples.count / 2]
        print("GlobalSearchScaleTests first key at \(built.lines) lines: before (Swift scan) \(String(format: "%.1f", oldMedian)) ms"
            + " -> after \(String(format: "%.1f", median)) ms median of \(samples.map { String(format: "%.1f", $0) }); text hand-off"
            + " \(String(format: "%.1f", handOff)) ms once")
        if Self.hostIsLoaded() {
            print("GlobalSearchScaleTests: host load above its core count, the 50 ms budget is not checked")
            return
        }
        #expect(median <= 50, "the first key took \(median) ms at \(built.lines) lines (budget 50 ms)")
    }
}
