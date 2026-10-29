import AppKit
import CmuxNextDesign
@testable import CmuxNextPalette
import Testing

@MainActor
struct PaletteLoadingStateTests {
    @Test func pendingEmptyResultsShowLoadedRowGeometry() async {
        _ = NSApplication.shared
        let model = PaletteModel()
        let content = PaletteContentView(model: model)
        model.isLoading = true
        await Task.yield()

        #expect(content.loadingPlaceholdersVisible)
        #expect(!content.emptyHintVisible)
    }

    @Test func settledEmptyResultsExplainTheEmptyPage() async {
        _ = NSApplication.shared
        let model = PaletteModel()
        let content = PaletteContentView(model: model)
        model.isLoading = true
        await Task.yield()
        model.isLoading = false
        await Task.yield()

        #expect(!content.loadingPlaceholdersVisible)
        #expect(content.emptyHintVisible)
    }
}
