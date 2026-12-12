import Foundation
import Testing
@testable import CmuxHomeCore

/// The big button's detail line breaks only between phrases (Chief widgets round 3: the iPhone drew
/// "cmd-enter-steer · 6a2e569 · built 4 min" / "ago").
@Suite struct ChiefWidgetPhrasesTests {
    let nbsp = "\u{00A0}"

    @Test func aNumberStaysWithTheWordAfterIt() {
        #expect(ChiefWidgetPhrases.phrases("cmd-enter-steer · 6a2e569 · built 4 min ago")
            == ["cmd-enter-steer", "6a2e569", "built 4\(nbsp)min ago"])
        #expect(ChiefWidgetPhrases.phrases("Saves $3.80/day · no disk backup") == ["Saves $3.80/day", "no disk backup"])
        #expect(ChiefWidgetPhrases.phrases("$0.50 per 1,000 lookups") == ["$0.50\(nbsp)per 1,000\(nbsp)lookups"])
    }

    @Test func layoutsGoFromOneLineToTheFirstPhraseAlone() {
        let layouts = ChiefWidgetPhrases.layouts("a · b · c")
        #expect(layouts == [["a · b · c"], ["a · b", "c"], ["a", "b · c"], ["a · b"], ["a", "b"], ["a"]])
        #expect(ChiefWidgetPhrases.layouts("a · b · c", maxLines: 1) == [["a · b · c"], ["a · b"], ["a"]])
        #expect(ChiefWidgetPhrases.layouts("") == [])
    }

    /// Every line of every layout is whole phrases of the detail, in order.
    @Test func noLayoutBreaksInsideAPhrase() {
        for detail in Self.catalogDetails {
            let phrases = ChiefWidgetPhrases.phrases(detail)
            for layout in ChiefWidgetPhrases.layouts(detail) {
                let parts = layout.flatMap { $0.components(separatedBy: ChiefWidgetPhrases.separator) }
                #expect(Array(phrases.prefix(parts.count)) == parts, "\(detail): \(layout)")
                #expect(layout.count <= 2)
            }
        }
    }

    /// The pick at a narrow width: the most phrases that fit, split as late as possible, and the first phrase
    /// alone only when nothing else fits. Width is in characters here; the renderers measure points.
    @Test func pickKeepsTheMostPhrasesThatFit() {
        let detail = "cmd-enter-steer · 6a2e569 · built 4 min ago"
        let chars = { (line: String) in Double(line.count) }
        #expect(ChiefWidgetPhrases.pick(detail, width: 60, measure: chars) == ["cmd-enter-steer · 6a2e569 · built 4\(nbsp)min ago"])
        #expect(ChiefWidgetPhrases.pick(detail, width: 30, measure: chars) == ["cmd-enter-steer · 6a2e569", "built 4\(nbsp)min ago"])
        #expect(ChiefWidgetPhrases.pick(detail, width: 16, measure: chars) == ["cmd-enter-steer", "6a2e569"])
        #expect(ChiefWidgetPhrases.pick(detail, width: 5, measure: chars) == ["cmd-enter-steer"])
    }

    static var catalogDetails: [String] {
        ChiefWidgetCatalog.all.flatMap { $0.variants.flatMap { $0.widget.actions.compactMap(\.detail) } }
    }
}
