import CmuxMobileArtifacts
import Foundation
import Testing
@testable import CmuxMobileTerminal

/// MEM-CAP for the Artifacts browser's list: a terminal that prints paths for hours kept every
/// one it found, and each batch ran the quadratic fragment check over all of them.
@MainActor @Suite struct ArtifactMemCapTests {
    /// 10,000 distinct paths in 20 batches: the list never holds more than the cap, the newest
    /// path is listed, the oldest is let go, and a path printed again lists anew as the newest.
    @Test(.timeLimit(.minutes(1))) func tenThousandPathsHoldAtMostTheCap() async {
        var most = 0
        var last: [TerminalArtifact] = []
        let collector = TerminalArtifactCollector { list in
            most = max(most, list.count)
            last = list
        }
        let clock = ContinuousClock()
        let started = clock.now
        for batch in 0..<20 {
            let lines = (0..<500).map { "M src/module\(batch)/file\(batch * 500 + $0).swift" }.joined(separator: "\r\n") + "\r\n"
            collector.scan(Data(lines.utf8))
        }
        await collector.flush()
        let elapsed = clock.now - started
        print("ARTIFACT-MEMCAP paths 10000, most held \(most), held \(last.count), cap \(1_000), scan \(elapsed)")
        #expect(most <= 1_000, "held \(most) of 10,000 paths, cap \(1_000)")
        #expect(last.contains { $0.reference == "src/module19/file9999.swift" })
        #expect(!last.contains { $0.reference == "src/module0/file0.swift" })
        // Printed again, the first path is found again, as the newest.
        collector.scan(Data("cat src/module0/file0.swift\r\n".utf8))
        await collector.flush()
        let again = last.first { $0.reference == "src/module0/file0.swift" }
        #expect(again != nil)
        #expect(again.map { a in last.allSatisfy { $0.order <= a.order } } == true)
    }

}
