@testable import CmuxMetalList
@testable import CmuxMetalListCore
import Foundation
import Metal
import QuartzCore
import Testing

/// A frame that places exactly what the screen shows is laid out and not drawn: the iPhone Workspaces list's open drew
/// one after its first (only the content's height below the screen had changed), its busiest frame after the mount
/// (1.1 ms, 2026-12-22). A change the screen shows, or one to the renderer's own state, still draws.
@Suite struct ListFrameSkipTests {
    @MainActor private func surface() throws -> (ListSurface, CAMetalLayer) {
        let surface = try #require(ListSurface(presenter: ListFixturePresenter(), motion: .none, scale: 2))
        surface.engine.backgroundLayout = false
        // iOS's behaviour (its default there); the Mac draws every due frame (`skipsAlikeFramesWhereTheyCameFrom`).
        surface.skipsAlikeFrames = true
        surface.engine.setViewport(width: 240, height: 200, scale: 2)
        // No working rows: their spinners turn each frame (a host's Core Animation spinner does not).
        var fixture = ListFixture.make(count: 50)
        fixture.workspaces = fixture.workspaces.map { workspace in
            var still = workspace
            if still.status == .working { still.status = .idle }
            return still
        }
        surface.engine.apply(fixture.snapshot(), animated: false)
        let layer = CAMetalLayer()
        layer.device = surface.renderer.device
        layer.pixelFormat = .bgra8Unorm
        layer.drawableSize = CGSize(width: 480, height: 400)
        surface.configure(layer)
        return (surface, layer)
    }

    @MainActor @Test func aFrameLikeTheOneShownIsNotDrawn() throws {
        let (surface, layer) = try surface()
        #expect(surface.drawIfNeeded(layer: layer, now: 1))
        #expect(!surface.engine.lastFrame.hasSpinner)
        #expect(surface.stats.framesSkipped == 0)
        #expect(surface.stats.lastCpuMs > 0)
        // Something nobody sees: the bottom inset (the content's height) changes.
        surface.engine.contentInsetBottom = 40
        #expect(surface.engine.needsDisplay)
        #expect(surface.drawIfNeeded(layer: layer, now: 1.1))
        #expect(surface.stats.framesSkipped == 1)
        #expect(surface.stats.lastCpuMs == 0)
    }

    @MainActor @Test func aChangeOnScreenOrInTheRendererDraws() throws {
        let (surface, layer) = try surface()
        surface.drawIfNeeded(layer: layer, now: 1)
        // A scroll moves every row.
        surface.engine.setOffset(30)
        surface.drawIfNeeded(layer: layer, now: 1.1)
        #expect(surface.stats.framesSkipped == 0)
        // The clear colour: the rows are where they were, the screen is not.
        surface.backgroundColor = ListColor(r: 1, g: 0, b: 0)
        surface.drawIfNeeded(layer: layer, now: 1.2)
        #expect(surface.stats.framesSkipped == 0)
    }

    /// Skipping is iOS's (msb-ios-metal); the Mac draws every due frame as before the engines merged, so its bench and
    /// lost-frame handling (`ListSurface.frameLost`) see each one.
    @MainActor @Test func skipsAlikeFramesWhereTheyCameFrom() throws {
        #if os(iOS)
        #expect(ListSurface.skipsAlikeFramesByDefault)
        #else
        #expect(!ListSurface.skipsAlikeFramesByDefault)
        let (surface, layer) = try surface()
        surface.skipsAlikeFrames = false
        surface.drawIfNeeded(layer: layer, now: 1)
        surface.engine.contentInsetBottom = 40
        #expect(surface.drawIfNeeded(layer: layer, now: 1.1))
        #expect(surface.stats.framesSkipped == 0)
        #endif
    }

    private static func display() -> ListRowDisplay {
        ListRowDisplay(key: ListLayoutKey(contentHash: 0, width: 100, scale: 2, appearance: ListAppearance(), state: []),
                       height: 40, items: [], glyphs: [], textFrames: [:], regions: [])
    }

    @Test func framesAlikeAreTheSameRowsAndDrawingsAtTheSamePlaces() {
        let display = Self.display()
        var row = ListVisibleRow(id: "a", index: 0, row: nil, display: display, origin: .zero, opacity: 1, scale: 1,
                                 overrides: [:], fadingOut: [], hidden: [], isLifted: false, under: [])
        var shown = ListFrame()
        shown.viewportSize = CGSize(width: 100, height: 200)
        shown.rows = [row]
        var next = shown
        next.contentHeight = 900
        #expect(ListSurface.drawsAlike(shown, next))
        row.origin.y = 1
        next.rows = [row]
        #expect(!ListSurface.drawsAlike(shown, next))
        next = shown
        next.hasSpinner = true
        #expect(!ListSurface.drawsAlike(shown, next), "a timed drawing moves each frame")
        next = shown
        next.rows[0].display = Self.display()
        #expect(!ListSurface.drawsAlike(shown, next), "a new drawing of the row")
    }
}
