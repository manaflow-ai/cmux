import AppKit
@testable import CmuxNextBrowser
import Testing

@MainActor
@Suite struct SuggestionCardViewFastPathTests {
    @Test func cachesLayoutAndPaintKeysAcrossRepeatPasses() {
        _ = NSApplication.shared
        let view = SuggestionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 220))
        view.cardFrame = NSRect(x: 0, y: 0, width: 420, height: 180)
        view.ringFrame = NSRect(x: 0, y: 180, width: 420, height: 40)
        view.ringHole = NSRect(x: 8, y: 184, width: 404, height: 32)
        view.layout()

        let firstLayout = view.appliedLayoutKey
        let firstPaint = view.appliedPaintKey
        #expect(firstLayout != nil)
        #expect(firstPaint != nil)

        view.layout()
        #expect(view.appliedLayoutKey == firstLayout)
        #expect(view.appliedPaintKey == firstPaint)

        view.cardFrame = NSRect(x: 0, y: 0, width: 420, height: 200)
        view.layout()
        #expect(view.appliedLayoutKey != firstLayout)
    }
}
