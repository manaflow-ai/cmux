import CmuxNextBrowser
import CmuxNextBrowserCore
import Foundation
import Testing

@Suite struct BrowserNewTabPage120HzBenchTests {
    private static func percentiles(_ samplesNs: [Double]) -> (p50: Double, p95: Double, p99: Double, max: Double) {
        let sorted = samplesNs.sorted()
        func at(_ p: Double) -> Double {
            let idx = min(sorted.count - 1, Int(Double(sorted.count - 1) * p))
            return sorted[idx] / 1_000_000.0
        }
        return (at(0.50), at(0.95), at(0.99), (sorted.last ?? 0) / 1_000_000.0)
    }

    @Test func fastPathMatchesRustFFIForWebFileEmptyAndNewTabAddresses() {
        #expect(BrowserNewTabPage.isNewTabPage("chrome://newtab/"))
        #expect(BrowserNewTabPage.isNewTabPage("chrome://newtab"))
        #expect(BrowserNewTabPage.isNewTabPage("about:blank"))
        #expect(BrowserNewTabPage.isNewTabPage("ABOUT:BLANK"))
        #expect(BrowserNewTabPage.isNewTabPage("CHROME://NEWTAB/"))
        #expect(!BrowserNewTabPage.isNewTabPage(""))
        #expect(!BrowserNewTabPage.isNewTabPage("https://github.com/manaflow-ai/cmux"))
        #expect(!BrowserNewTabPage.isNewTabPage("http://localhost:3000"))
        #expect(!BrowserNewTabPage.isNewTabPage("file:///Users/dev/README.md"))
        #expect(!BrowserNewTabPage.isNewTabPage("chrome://settings"))
        #expect(!BrowserNewTabPage.isNewTabPage(URL(string: "https://example.com/")!))
        #expect(!BrowserNewTabPage.isNewTabPage(URL(string: "http://example.com/")!))
        #expect(!BrowserNewTabPage.isNewTabPage(URL(string: "file:///tmp/a.txt")!))
        #expect(BrowserNewTabPage.isNewTabPage(URL(string: "chrome://newtab/")!))
        #expect(BrowserNewTabPage.isNewTabPage(URL(string: "about:blank")!))
        #expect(!BrowserNewTabPage.isNewTabPage(nil as URL?))
    }

    @Test func newTabChecksAndURLDisplayStayWellWithin120HzBudget() {
        let clock = ContinuousClock()
        let urls: [URL] = [
            URL(string: "https://github.com/manaflow-ai/cmux/pull/82823")!,
            URL(string: "https://docs.swift.org/swift-book/documentation/the-swift-programming-language/")!,
            URL(string: "http://localhost:3000/dashboard?tab=metrics")!,
            URL(string: "file:///Users/dev/Projects/cmux/README.md")!,
            URL(string: "chrome://newtab/")!,
            URL(string: "about:blank")!,
        ]
        for u in urls { _ = BrowserNewTabPage.isNewTabPage(u) }

        var urlBatchSamples: [Double] = []
        urlBatchSamples.reserveCapacity(60)
        for _ in 0..<60 {
            let d = clock.measure {
                for i in 0..<200 {
                    _ = BrowserNewTabPage.isNewTabPage(urls[i % urls.count])
                }
            }
            urlBatchSamples.append(Double(d.components.seconds) * 1e9 + Double(d.components.attoseconds) / 1e9)
        }
        let batch = Self.percentiles(urlBatchSamples)

        var displaySamples: [Double] = []
        displaySamples.reserveCapacity(60)
        for _ in 0..<60 {
            let d = clock.measure {
                for i in 0..<100 {
                    _ = BrowserURLDisplay.displayText(for: urls[i % urls.count], home: "/Users/dev")
                }
            }
            displaySamples.append(Double(d.components.seconds) * 1e9 + Double(d.components.attoseconds) / 1e9)
        }
        let disp = Self.percentiles(displaySamples)

        print(String(format: "AFTER is_new_tab_page_200_urls: p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", batch.p50, batch.p95, batch.p99, batch.max))
        print(String(format: "AFTER browser_url_display_100_tabs: p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", disp.p50, disp.p95, disp.p99, disp.max))

        #expect(batch.p95 < 0.25, "200 URL isNewTabPage checks p95=\(batch.p95) ms")
        #expect(disp.p95 < 1.0, "100 tab BrowserURLDisplay.displayText p95=\(disp.p95) ms")
    }
}
