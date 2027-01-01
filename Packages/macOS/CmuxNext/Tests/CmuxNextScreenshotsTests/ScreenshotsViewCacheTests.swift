import AppKit
import CmuxNextFileGrid
@testable import CmuxNextScreenshots
import Testing

@Suite("ScreenshotsView cache")
@MainActor
struct ScreenshotsViewCacheTests {
    private final class DummyWorkspace: ScreenshotsWorkspace {
        func open(_ urls: [URL]) {}
        func reveal(_ urls: [URL]) {}
    }

    @Test func skipsIdenticalLayoutAndInvalidatesOnResizeOrFontChange() {
        let model = ScreenshotsModel(listsAtOnce: false)
        let view = ScreenshotsView(model: model, cache: ThumbnailCache(), workspace: DummyWorkspace())
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 480)

        var layouts = 0
        view.onLayoutPass = { layouts += 1 }

        view.layout()
        view.layout()
        #expect(layouts == 1)

        view.frame = NSRect(x: 0, y: 0, width: 720, height: 480)
        view.layout()
        #expect(layouts == 2)

        let titleFont = NSFont.systemFont(ofSize: 16, weight: .semibold)
        let bodyFont = NSFont.systemFont(ofSize: 13)
        view.promptFonts = (titleFont, bodyFont)
        view.layout()
        #expect(layouts == 3)

        view.promptFonts = (titleFont, bodyFont)
        view.layout()
        #expect(layouts == 3)
    }
}
