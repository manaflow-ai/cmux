@testable import CmuxNextUpdater
import Foundation
import Testing

/// Interleaved 5-round BEFORE -> AFTER microbenchmarks for `CmuxNextUpdater` runtime hot paths
/// (Wave 20B). Gated by `CMUX_RUN_UPDATER_BENCH=1` so routine CI test passes stay sub-millisecond.
@Suite struct UpdaterRuntimeHotPathBenchTests {
    private nonisolated static let refLineBreakRegex = try? NSRegularExpression(pattern: "<br\\s*/?>|</p>|</li>")
    private nonisolated static let refHTMLTagRegex = try? NSRegularExpression(pattern: "<[^>]+>")
    private nonisolated static let refListMarkers = CharacterSet(charactersIn: "-•* ")

    @Test func interleavedBenchmarks() {
        guard ProcessInfo.processInfo.environment["CMUX_RUN_UPDATER_BENCH"] == "1" else { return }
        let clock = ContinuousClock()

        func durationMs(_ d: Duration) -> Double {
            Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
        }

        func measure(_ name: String, rounds: Int = 5, before: () -> Int, after: () -> Int) {
            _ = before()
            _ = after()
            var bTimes: [Double] = []
            var aTimes: [Double] = []
            for r in 0..<rounds {
                if r % 2 == 0 {
                    let t0 = clock.now; let bv = before(); let bMs = durationMs(t0.duration(to: clock.now))
                    let t1 = clock.now; let av = after(); let aMs = durationMs(t1.duration(to: clock.now))
                    #expect(av == bv, "Benchmark parity mismatch for \(name)")
                    bTimes.append(bMs); aTimes.append(aMs)
                } else {
                    let t1 = clock.now; let av = after(); let aMs = durationMs(t1.duration(to: clock.now))
                    let t0 = clock.now; let bv = before(); let bMs = durationMs(t0.duration(to: clock.now))
                    #expect(av == bv, "Benchmark parity mismatch for \(name)")
                    bTimes.append(bMs); aTimes.append(aMs)
                }
            }
            let bMed = bTimes.sorted()[bTimes.count / 2]
            let aMed = aTimes.sorted()[aTimes.count / 2]
            let speedup = bMed / max(aMed, 1e-9)
            let label = name.padding(toLength: 42, withPad: " ", startingAt: 0)
            print("BENCH | \(label) | BEFORE=\(String(format: "%8.3f", bMed)) ms | AFTER=\(String(format: "%8.3f", aMed)) ms | SPEEDUP=\(String(format: "%6.2f", speedup))x")
        }

        let htmlDesc = "<ul><li>New: Sidebar groups take a palette color</li><li>Fixed: Terminal keeps scrollback</li></ul><p>More<br/>details</p>"
        measure("UpdateChangelog.lines HTML (1k)") {
            var acc = 0
            for _ in 0..<1_000 {
                let withNL = Self.refLineBreakRegex?.stringByReplacingMatches(
                    in: htmlDesc, range: NSRange(htmlDesc.startIndex..., in: htmlDesc), withTemplate: "\n") ?? htmlDesc
                let plain = Self.refHTMLTagRegex?.stringByReplacingMatches(
                    in: withNL, range: NSRange(withNL.startIndex..., in: withNL), withTemplate: "") ?? withNL
                acc &+= plain.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: Self.refListMarkers) }
                    .filter { !$0.isEmpty }.count
            }
            return acc
        } after: {
            var acc = 0
            for _ in 0..<1_000 { acc &+= UpdateChangelog.lines(htmlDesc).count }
            return acc
        }

        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(identifier: "UTC")
        fmt.dateFormat = "yyyy-MM-dd"
        let dates = (0..<1_000).map { Date(timeIntervalSince1970: 1_750_000_000.0 + Double($0 * 43_200)) }
        measure("UpdaterCivilTime day+instant (2k)") {
            var acc = 0
            for d in dates {
                acc &+= fmt.string(from: d).utf8.count
                let t = d.formatted(.iso8601)
                if !t.hasSuffix("T00:00:00Z") { acc &+= t.utf8.count }
            }
            return acc
        } after: {
            var acc = 0
            for d in dates {
                acc &+= UpdateHighlights.day(d).utf8.count
                acc &+= UpdateHighlights.instant(d)?.utf8.count ?? 0
            }
            return acc
        }
    }
}
