import CmuxMobileArtifacts
import Foundation
import Testing

/// `ArtifactExtractor.droppingFragments` must not check every reference against every whole: that
/// took 126 s for 10,000 paths on Linux (ArtifactMemCapTests). Whatever it does instead, it drops
/// exactly what the pairwise check dropped: `pairwise` below is that check, kept as the oracle.
@Suite struct ArtifactFragmentIndexTests {
    @Test func dropsWhatThePairwiseCheckDropped() {
        var rng = SplitMix(seed: 0x5A6E)
        let stems = ["/tmp/", "/private/tmp/", "/var/log/", "/private/var/", "/etc/", "~/", "/repo/", "/repo/docs/",
                     "docs/", "src/a/", "", "./", "../"]
        let names = ["a.md", "notes.txt", "cmux-e2e-091910.txt", "main.swift", "bin", "tool", "x", "plan.md", "lib"]
        for round in 0..<200 {
            var wholes: [TerminalArtifact] = []
            for order in 0..<(5 + round % 25) {
                let path = stems.randomElement(using: &rng)! + names.randomElement(using: &rng)!
                wholes.append(TerminalArtifact(reference: path, kind: path.contains(".") ? .text : .directory, order: order))
            }
            // Pieces as a wrap leaves them: any cut of a whole, from the front or from the back.
            var list = wholes
            for _ in 0..<(wholes.count * 2) {
                let whole = wholes.randomElement(using: &rng)!.reference
                guard whole.count > 1 else { continue }
                let cut = Int.random(in: 1..<whole.count, using: &rng)
                let piece = Bool.random(using: &rng) ? String(whole.prefix(cut)) : String(whole.suffix(cut))
                list.append(TerminalArtifact(reference: piece, kind: piece.contains(".") ? .text : .directory, order: list.count))
            }
            list.append(TerminalArtifact(reference: "https://cmux.com/tmp/a.md", kind: .link, order: list.count))
            list.shuffle(using: &rng)
            #expect(ArtifactExtractor.droppingFragments(list) == Self.pairwise(list), "round \(round): \(list.map(\.reference))")
        }
    }

    /// A long list checked as 20 batches check it. The pairwise check compared each reference with
    /// each whole every time: 1,500 paths took 11 s on a fleet Mac, and 6,000 take 16 times that,
    /// past the one-minute floor of a time limit; the index takes about a second.
    @Test(.timeLimit(.minutes(1))) func aFullListIsCheckedInOnePass() {
        let list = (0..<6_000).map { TerminalArtifact(reference: "src/module\($0 / 500)/file\($0).swift", kind: .code, order: $0) }
        let clock = ContinuousClock()
        let started = clock.now
        for _ in 0..<20 { #expect(ArtifactExtractor.droppingFragments(list).count == list.count) }
        print("ARTIFACT-FRAGMENTS 20 passes over 6000 paths: \(clock.now - started)")
    }

    /// The check before the index, pair by pair.
    static func pairwise(_ list: [TerminalArtifact]) -> [TerminalArtifact] {
        let canonical = ArtifactExtractor.canonical
        var wholes: [String] = []
        for artifact in list where artifact.kind != .link {
            wholes.append(artifact.reference)
            let c = canonical(artifact.reference)
            if c != artifact.reference { wholes.append(c) } else if ["/tmp/", "/var/", "/etc/"].contains(where: { artifact.reference.hasPrefix($0) }) {
                wholes.append("/private" + artifact.reference)
            }
        }
        func isFragment(_ piece: TerminalArtifact) -> Bool {
            guard piece.kind != .link else { return false }
            let r = piece.reference
            for w in wholes where w.count > r.count && canonical(w) != canonical(r) {
                if r.hasPrefix("/"), !(w.hasPrefix("/") || w.hasPrefix("~")) { continue }
                if w.hasSuffix(r), w[w.index(w.endIndex, offsetBy: -r.count - 1)] != "/" { return true }
                if w.hasPrefix(r), r.hasPrefix("/"), !(r.split(separator: "/").last ?? "").contains("."),
                   w[w.index(w.startIndex, offsetBy: r.count)] != "/" { return true }
            }
            return false
        }
        return list.filter { !isFragment($0) }
    }
}

/// A seeded generator: the same lists every run.
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
