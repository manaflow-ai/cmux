import AppKit
@testable import CmuxNextLayout
import Testing

@MainActor
struct DockBackdropViewFastPathTests {
    @Test func placeCachesGeometryAndPreservesThemeKeyAcrossResize() throws {
        let view = DockBackdropView(frame: .zero)

        let cover = CGRect(x: 400, y: 0, width: 320, height: 600)
        let column = CGRect(x: 408, y: 8, width: 304, height: 584)
        view.place(cover: cover, column: column, paneCornerRadius: 12)
        let initialPlaced = try #require(view.lastPlaced)
        let initialTheme = try #require(view.appliedThemeKey)
        #expect(initialPlaced.cover == cover)
        #expect(initialPlaced.column == column)

        // Identical placement preserves both geometry and theme cache keys.
        view.place(cover: cover, column: column, paneCornerRadius: 12)
        #expect(view.lastPlaced?.cover == cover)
        #expect(view.appliedThemeKey == initialTheme)

        // Moving/resizing updates cached geometry while keeping the cached theme key intact.
        let resizedCover = CGRect(x: 380, y: 0, width: 340, height: 600)
        let resizedColumn = CGRect(x: 388, y: 8, width: 324, height: 584)
        view.place(cover: resizedCover, column: resizedColumn, paneCornerRadius: 12)
        #expect(view.lastPlaced?.cover == resizedCover)
        #expect(view.lastPlaced?.column == resizedColumn)
        #expect(view.appliedThemeKey == initialTheme)

        // Repeated appearance callback with unchanged appearance preserves theme key.
        view.viewDidChangeEffectiveAppearance()
        #expect(view.appliedThemeKey == initialTheme)
    }
}
