import AppKit
@testable import CmuxNextPalette
import Testing

/// ``PaletteFooterView/layout()`` caches its formatted hint attributed string while hints, font,
/// and theme inks are unchanged so palette keystrokes do not rebuild it on every layout pass.
@MainActor @Suite struct PaletteFooterHintCacheTests {
    @Test func cachesHintTextAcrossRepeatedLayoutsAndRebuildsWhenHintsChange() {
        let footer = PaletteFooterView(frame: NSRect(x: 0, y: 0, width: 520, height: 42))
        var builds: [[PaletteFooterHint]] = []
        footer.buildHintText = { hints in
            builds.append(hints)
            return NSAttributedString(string: hints.map { "\($0.prefix) \($0.title)" }.joined(separator: "  "))
        }

        let firstHints = [PaletteFooterHint(prefix: "@", title: "Tabs"), PaletteFooterHint(prefix: "#", title: "Workspaces")]
        footer.update(pageTitle: "All", pageSymbol: "magnifyingglass", primaryTitle: "Open", actionsEnabled: true, hints: firstHints)
        footer.layout()
        footer.layout()
        footer.layout()
        #expect(builds == [firstHints])

        let secondHints = [PaletteFooterHint(prefix: ">", title: "Commands")]
        footer.update(pageTitle: "All", pageSymbol: "magnifyingglass", primaryTitle: "Open", actionsEnabled: true, hints: secondHints)
        footer.layout()
        footer.layout()
        #expect(builds == [firstHints, secondHints])
    }
}
