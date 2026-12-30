import AppKit
@testable import CmuxNextDesign
import Testing

/// Caches attributed title construction across hover/press on ``CmuxToastButton``.
@MainActor @Suite struct CmuxToastButtonTitleCacheTests {
    @Test func filledToastButtonSkipsAttributedTitleRebuildOnHoverAndInvalidatesOnTitleChange() {
        let button = CmuxToastButton(style: .filled, title: "Undo", target: nil, action: nil)
        var titleBuilds = 0
        button.makeAttributedTitle = { title, font, color in
            titleBuilds += 1
            return NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: color])
        }

        // Hover toggle changes background fill only; onAccent title ink is unchanged.
        button.showHover(true)
        button.showHover(false)
        button.showHover(true)
        #expect(titleBuilds == 0)

        // Changing title invalidates and rebuilds once.
        button.setTitle("Reopen")
        #expect(titleBuilds == 1)
        button.showHover(false)
        #expect(titleBuilds == 1)
    }

    @Test func closeToastButtonsShareCloseSymbolImage() {
        let a = CmuxToastButton(style: .close, title: "Close", target: nil, action: nil)
        let b = CmuxToastButton(style: .close, title: "Dismiss", target: nil, action: nil)
        #expect(a.image != nil)
        #expect(a.image === b.image)
    }
}
