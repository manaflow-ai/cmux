@testable import CmuxMetalList
@testable import CmuxMetalListCore
import CoreGraphics
import Foundation
import QuartzCore
import Testing

@Suite struct ListRenderQueueTests {
    @MainActor func golden(offMain: Bool, scale: CGFloat) throws -> (CGImage, ListSurface) {
        let surface = try #require(ListSurface(presenter: GoldenRowPresenter(), motion: .none, scale: scale))
        surface.engine.backgroundLayout = false
        surface.fontSmoothing = false
        surface.backgroundColor = .white
        surface.engine.setViewport(width: 240, height: 44, scale: scale)
        surface.engine.apply(ListSnapshot(sections: [ListSection(id: "s", rows: [ListRow(id: "golden", content: 0)])]),
                             animated: false)
        surface.rendersOffMain = offMain
        return (try #require(surface.renderImage(surface.engine.frame(at: 1))), surface)
    }

    /// A frame drawn on the render queue is the frame drawn on the main thread, pixel for pixel.
    @MainActor @Test func drawingOffTheMainThreadDrawsTheSamePixels() throws {
        for scale in [CGFloat(2), 3] {
            let (onMain, _) = try golden(offMain: false, scale: scale)
            let (offMain, surface) = try golden(offMain: true, scale: scale)
            #expect(surface.renderQueue != nil)
            let result = diff(pixels(onMain), pixels(offMain))
            print("METALOFFMAIN @\(Int(scale))x max=\(result.max) mean=\(result.mean)")
            #expect(result.max == 0)
            surface.rendersOffMain = false
            #expect(surface.renderQueue == nil)
        }
    }

    /// Frames handed over while one is drawn wait one at a time: each newer one replaces the one waiting, so the queue
    /// draws the newest next and never builds a backlog.
    @MainActor @Test func aBusyQueueKeepsOnlyTheNewestFrame() throws {
        let (_, surface) = try golden(offMain: true, scale: 2)
        let queue = try #require(surface.renderQueue)
        let layer = CAMetalLayer()
        surface.configure(layer)
        layer.drawableSize = CGSize(width: 480, height: 88)
        let gate = DispatchSemaphore(value: 0)
        // The queue is busy (as with a frame waiting for a drawable) while ten frames are handed over.
        queue.queue.async { gate.wait() }
        let before = (queue.framesDrawn, queue.framesDropped)
        for tick in 1...10 {
            let frame = surface.engine.frame(at: Double(tick))
            queue.submit(ListRenderJob(frame: frame, scale: 2, settings: surface.settings,
                                       pictures: .resolved(surface.pictures(for: frame)), recordsFrame: false),
                         layer: layer)
        }
        gate.signal()
        queue.waitUntilIdle()
        let drawn = queue.framesDrawn - before.0, dropped = queue.framesDropped - before.1
        print("METALQUEUE handed=10 drawn=\(drawn) dropped=\(dropped) last=\(queue.lastFrameTime)")
        #expect(drawn == 1)
        #expect(dropped == 9)
        #expect(queue.lastFrameTime == 10)
        #expect(surface.framesDropped == queue.framesDropped)
    }

    /// A frame the renderer finds no drawable for is due again, and the view is asked to run its frame loop: the screen
    /// still shows the frame before it. On the render queue and on the main thread.
    ///
    /// Regression: the engine marked a frame drawn when it was handed over, and a frame with no drawable was dropped, so
    /// the screen kept the frame before it until the next change: the pins still on cmux23 (r19, the first build drawing
    /// off the main thread) kept the frame from before the pose scrolled back to the top, rows 4 pt up, 13.8% of pixels
    /// over 8 (r16: 0.16%).
    @MainActor @Test func aFrameWithNoDrawableIsDueAgain() async throws {
        for offMain in [true, false] {
            let (_, surface) = try golden(offMain: offMain, scale: 2)
            var due = 0
            surface.onFrameDue = { due += 1 }
            // No drawable size: the layer hands out no drawable.
            let layer = CAMetalLayer()
            surface.configure(layer)
            layer.drawableSize = .zero
            surface.engine.setNeedsDisplay()
            #expect(surface.drawIfNeeded(layer: layer, now: 2))
            surface.renderQueue?.waitUntilIdle()
            try await Task.sleep(for: .milliseconds(50))
            print("METALLOSTFRAME offMain=\(offMain) lost=\(surface.framesLost) due=\(due) wants=\(surface.wantsFrame)")
            #expect(surface.framesLost == 1, "offMain \(offMain): the frame with no drawable was not counted lost")
            #expect(due == 1, "offMain \(offMain): the view was not asked to draw again")
            #expect(surface.wantsFrame, "offMain \(offMain): the lost frame is not due again")
            #expect(surface.renderQueue?.framesLost ?? 1 == 1)

            // A list with no size draws nothing, and is not asked again (no frame loop spinning on it).
            surface.engine.setViewport(width: 0, height: 0, scale: 2)
            surface.engine.setNeedsDisplay()
            _ = surface.drawIfNeeded(layer: layer, now: 3)
            surface.renderQueue?.waitUntilIdle()
            try await Task.sleep(for: .milliseconds(50))
            #expect(due == 1, "offMain \(offMain): a list with no size was asked to draw again")
            surface.rendersOffMain = false
        }
    }

    /// A row drawn again at the same phase reuses its placed glyph runs (no atlas lookup per glyph) and draws the same
    /// pixels; a row moved by a fraction of a pixel places them again.
    @MainActor @Test func glyphRunsAreKeptWhileTheirPhaseHolds() throws {
        let (first, surface) = try golden(offMain: false, scale: 2)
        let renderer = surface.renderer
        let misses = renderer.glyphRunMisses
        let again = try #require(surface.renderImage(surface.engine.frame(at: 2)))
        let hits = renderer.glyphRunHits
        print("METALGLYPHRUN first-misses=\(misses) second-hits=\(hits) second-misses=\(renderer.glyphRunMisses - misses)")
        #expect(misses > 0)
        #expect(renderer.glyphRunMisses == misses)
        #expect(hits >= misses)
        #expect(diff(pixels(first), pixels(again)).max == 0)
        var moved = surface.engine.frame(at: 3)
        moved.rows[0].origin.x += 0.125
        _ = surface.renderImage(moved)
        #expect(renderer.glyphRunMisses > misses)
    }

    /// A row's clip clips everything it draws (and its highlight): nothing of it shows outside.
    @MainActor @Test func aRowsClipClipsItsPrimitives() throws {
        let red = ListColor(r: 1, g: 0, b: 0)
        let presenter = DrawingPresenter(height: 40) { b in
            b.rect(CGRect(x: 0, y: 0, width: 100, height: 40), fill: red)
            b.rect(CGRect(x: 10, y: 10, width: 80, height: 20), fill: red, radius: 6, curve: .continuous)
        }
        let surface = try drawingSurface(presenter, width: 100, scale: 2)
        var frame = surface.engine.frame(at: 1)
        let row = try #require(frame.rows.first)
        frame.rows[0].clip = CGRect(x: 0, y: row.origin.y, width: 50, height: 20)
        frame.highlights = [ListPlacedHighlight(kind: .hover, rowID: row.id,
                                                highlight: ListHighlight(frame: row.frame, fill: red), opacity: 1)]
        let image = try #require(surface.renderImage(frame))
        let bytes = pixels(image)
        var inside = 0, insideRed = 0, outside = 0, outsideWhite = 0
        for y in 0..<image.height {
            for x in 0..<image.width {
                let i = (y * image.width + x) * 4
                let isRed = bytes[i + 2] > 250 && bytes[i + 1] < 5 && bytes[i] < 5
                let isWhite = bytes[i] > 250 && bytes[i + 1] > 250 && bytes[i + 2] > 250
                if x < 100, y < 40 {
                    inside += 1
                    if isRed { insideRed += 1 }
                } else {
                    outside += 1
                    if isWhite { outsideWhite += 1 }
                }
            }
        }
        print("METALROWCLIP inside=\(inside) red=\(insideRed) outside=\(outside) white=\(outsideWhite)")
        #expect(insideRed == inside)
        #expect(outsideWhite == outside)
    }
}
