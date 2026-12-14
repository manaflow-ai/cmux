@testable import CmuxNextDaemon
@testable import CmuxNextWorkspaceNaming
import Foundation
import Testing

@MainActor
@Suite struct WorkspaceAutoNameNewTabBenchTests {
    private static func percentiles(_ samplesNs: [Double]) -> (p50: Double, p95: Double, p99: Double, max: Double) {
        let sorted = samplesNs.sorted()
        func at(_ p: Double) -> Double {
            let idx = min(sorted.count - 1, Int(Double(sorted.count - 1) * p))
            return sorted[idx] / 1_000_000.0
        }
        return (at(0.50), at(0.95), at(0.99), (sorted.last ?? 0) / 1_000_000.0)
    }

    @Test func cachedNewTabNameMatchesStaticLocalizedName() {
        let hold = WorkspaceAutoNameHold()
        let expected = NewWorkspaceName.newTabName
        #expect(hold.newTabName() == expected)
        #expect(hold.newTabName() == expected)
    }

    @Test func cachedNewTabNameCutsLocalizationOverheadWellWithin120HzBudget() {
        let hold = WorkspaceAutoNameHold()
        let reader = WorkspaceAutoNameReader(
            enabled: { true },
            isNewTabPage: { _ in false },
            livePage: { _ in (title: nil, url: URL(string: "chrome://newtab/")) },
            incognitoTitle: { _ in nil },
            terminal: { _ in NewWorkspaceName.Tab(kind: .browser, userName: nil, title: nil, pageTitle: nil, url: "chrome://newtab/", cwd: nil) },
            hold: hold
        )
        let tab = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 1), kind: .browser, name: nil, cwd: nil))
        _ = NewWorkspaceName.newTabName
        _ = hold.newTabName()
        _ = reader.front(tab)

        let clock = ContinuousClock()
        var uncachedLabelSamples: [Double] = []
        var cachedLabelSamples: [Double] = []
        var readerSamples: [Double] = []
        uncachedLabelSamples.reserveCapacity(60)
        cachedLabelSamples.reserveCapacity(60)
        readerSamples.reserveCapacity(60)

        for _ in 0..<60 {
            let u = clock.measure { for _ in 0..<200 { _ = NewWorkspaceName.newTabName } }
            uncachedLabelSamples.append(Double(u.components.seconds) * 1e9 + Double(u.components.attoseconds) / 1e9)
            let c = clock.measure { for _ in 0..<200 { _ = hold.newTabName() } }
            cachedLabelSamples.append(Double(c.components.seconds) * 1e9 + Double(c.components.attoseconds) / 1e9)
            let r = clock.measure { for _ in 0..<200 { _ = reader.front(tab) } }
            readerSamples.append(Double(r.components.seconds) * 1e9 + Double(r.components.attoseconds) / 1e9)
        }
        let u = Self.percentiles(uncachedLabelSamples)
        let c = Self.percentiles(cachedLabelSamples)
        let r = Self.percentiles(readerSamples)
        print(String(format: "BEFORE new_tab_localized_200_rows: p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", u.p50, u.p95, u.p99, u.max))
        print(String(format: "AFTER  new_tab_localized_200_rows: p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", c.p50, c.p95, c.p99, c.max))
        print(String(format: "AFTER  workspace_autoname_new_tab_200_rows: p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", r.p50, r.p95, r.p99, r.max))

        #expect(c.p95 < u.p95, "cached newTabName (\(c.p95) ms) should be faster than uncached (\(u.p95) ms)")
        #expect(c.p95 < 0.25, "cached newTabName 200 rows p95=\(c.p95) ms")
    }
}
