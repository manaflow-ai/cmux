import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor
struct PaletteKeycapsLayoutCacheTests {
    @Test func intrinsicSizeTracksKeycapsChangesAndChordSeparators() {
        let view = PaletteKeycapsView()
        #expect(view.intrinsicContentSize == .zero)

        view.keycaps = ["⌘", "K"]
        let singleStroke = view.intrinsicContentSize
        #expect(singleStroke.width > 0)
        #expect(view.intrinsicContentSize == singleStroke)

        view.keycaps = ["⌘", "J", " ", "S"]
        let chord = view.intrinsicContentSize
        #expect(chord.width > singleStroke.width)

        view.keycaps = []
        #expect(view.intrinsicContentSize == .zero)
    }
}
