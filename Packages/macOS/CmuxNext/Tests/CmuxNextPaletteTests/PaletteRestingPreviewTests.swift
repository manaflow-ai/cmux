import Foundation
@testable import CmuxNextPalette
import Testing

/// Set Space Background's live preview repaints the whole window and decodes a full-size picture, so it runs only
/// once the selection rests (Lucas 2026-12-08: "super laggy").
@MainActor @Suite struct PaletteRestingPreviewTests {
    @Test func aHeldArrowPreviewsOnlyWhereTheSelectionStops() async {
        var shown: [String?] = []
        let previews = PaletteRestingPreview({ shown.append($0) }, showing: "inherit")
        for value in ["a", "b", "c", "d"] { previews.schedule(value) }
        #expect(shown.isEmpty)
        try? await Task.sleep(for: .seconds(PaletteRestingPreview.delay * 3))
        #expect(shown == ["d"])
    }

    @Test func theSavedValueNeedsNoPreviewAndLeavingWithoutOneRestoresNothing() async {
        var shown: [String?] = []
        let previews = PaletteRestingPreview({ shown.append($0) }, showing: "inherit")
        previews.schedule("inherit")
        try? await Task.sleep(for: .seconds(PaletteRestingPreview.delay * 3))
        previews.leave()
        #expect(shown.isEmpty)
    }

    @Test func leavingAfterAPreviewShowsTheSavedValueAgain() async {
        var shown: [String?] = []
        let previews = PaletteRestingPreview({ shown.append($0) }, showing: nil)
        previews.schedule("a")
        try? await Task.sleep(for: .seconds(PaletteRestingPreview.delay * 3))
        previews.leave()
        #expect(shown == ["a", nil])
    }
}
