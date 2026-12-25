@testable import CmuxNextBrowserCore
import Foundation
import Testing

/// RFD 0226 slice 6: the sidebar asks `BrowserNewTabPage.isNewTabPage` for every row's page on each
/// row flush, on the main actor. Before, each ask was a JSON encode, a Rust FFI call and a JSON
/// decode (`BrowserLinkRulesFFI.call`); now an address the rule already answered costs a dictionary
/// lookup. The bench runs both paths over the same rows in one harness and prints
/// `NEWTAB-RULE rows=… before_p50_us=… after_p50_us=… before_calls=… after_calls=…` per row count.
@Suite(.serialized) struct NewTabPageAnswersBench {
    /// Row pages as the sidebar holds them: mostly web pages, some New Tab and blank pages.
    static func addresses(_ rows: Int, run: String) -> [String] {
        (0..<rows).map { row in
            switch row % 10 {
            case 0: "chrome://newtab/"
            case 1: "about:blank"
            default: "https://site\(row).example/\(run)/page?id=\(row)"
            }
        }
    }

    static func p50(_ samples: [Duration]) -> Double {
        let sorted = samples.sorted()
        let middle = sorted[sorted.count / 2].components
        return Double(middle.seconds) * 1e6 + Double(middle.attoseconds) / 1e12
    }

    @Test func aRepeatedAddressAsksTheRuleOnce() {
        let answers = NewTabPageAnswers()
        var calls = 0
        let ask = { (text: String) -> Bool in
            calls += 1
            return BrowserNewTabPage.ruleAnswer(text)
        }
        let rows = Self.addresses(1_100, run: UUID().uuidString)
        let first = rows.map { answers.answer($0, ask: ask) }
        #expect(calls == Set(rows).count)
        for _ in 0..<3 {
            #expect(rows.map { answers.answer($0, ask: ask) } == first, "a kept answer is the rule's answer")
        }
        #expect(calls == Set(rows).count, "an unchanged flush makes no bridge call")
        #expect(first == rows.map(BrowserNewTabPage.ruleAnswer))
    }

    @Test func keptAnswersAreTheRules() {
        for text in ["about:blank", "ABOUT:BLANK", "chrome://newtab/", "chrome://newtab", "Chrome://NewTab/", "https://example.com/", ""] {
            #expect(BrowserNewTabPage.isNewTabPage(text) == BrowserNewTabPage.ruleAnswer(text), "\(text)")
            #expect(BrowserNewTabPage.isNewTabPage(text) == BrowserNewTabPage.ruleAnswer(text), "\(text), kept")
        }
    }

    @Test func pastItsLimitTheTableStartsOver() {
        let answers = NewTabPageAnswers(limit: 4)
        for row in 0..<4 { _ = answers.answer("https://\(row).example/", ask: { _ in false }) }
        #expect(answers.count == 4)
        #expect(answers.answer("about:blank", ask: { _ in true }))
        #expect(answers.count == 1)
    }

    @Test func benchOneRowFlush() {
        let clock = ContinuousClock()
        for rows in [50, 200, 1_100, 5_000] {
            let addresses = Self.addresses(rows, run: UUID().uuidString)
            var before: [Duration] = [], after: [Duration] = []
            var beforeCalls = 0, afterCalls = 0
            let answers = NewTabPageAnswers()
            _ = addresses.map { answers.answer($0, ask: BrowserNewTabPage.ruleAnswer) }  // the first flush fills it
            for _ in 0..<9 {
                var shown = 0
                before.append(clock.measure {
                    for address in addresses where BrowserNewTabPage.ruleAnswer(address) { shown += 1 }
                })
                beforeCalls = addresses.count
                var calls = 0
                after.append(clock.measure {
                    for address in addresses where answers.answer(address, ask: { calls += 1; return BrowserNewTabPage.ruleAnswer($0) }) {
                        shown -= 1
                    }
                })
                afterCalls = calls
                #expect(shown == 0, "both paths answer the same")
            }
            print("NEWTAB-RULE rows=\(rows) before_p50_us=\(String(format: "%.1f", Self.p50(before))) "
                  + "after_p50_us=\(String(format: "%.1f", Self.p50(after))) before_calls=\(beforeCalls) after_calls=\(afterCalls)")
            #expect(afterCalls == 0)
        }
    }
}
