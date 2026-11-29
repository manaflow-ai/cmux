import AppKit
import CmuxNextDesign
import CmuxNextScreenshots
import Testing

/// The launch recorder paints Chromium's own image of each page over the window server's frame, which leaves a
/// Chromium page out (its GPU process draws it in another window). Before this, every relaunch frame after a chat's
/// launch image gave way to the live page showed the chat pane blank, and launch_shift.py read that blank as settled.
@MainActor @Suite(.serialized) struct PagePicturesTests {
    static let pageRect = NSRect(x: 100, y: 100, width: 200, height: 100)

    static func solid(_ gray: CGFloat, width: Int, height: Int) -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: gray, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    final class Page {
        var fetches = 0
        var shows = true
    }

    static func pictures(_ page: Page) -> PagePictures {
        PagePictures { _ in
            guard page.shows else { return [] }
            return [ChromiumPageSource(id: ObjectIdentifier(page), rect: pageRect, holes: [], clip: nil, image: {
                page.fetches += 1
                return solid(0, width: 200, height: 100) // the page as Chromium drew it: dark
            })]
        }
    }

    static func window() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    /// Waits until the page's image request answered (it runs on the main actor, after this turn).
    static func settle(_ page: Page, _ pictures: PagePictures, _ window: NSWindow) async -> PagePictures.Frame {
        for _ in 0..<200 {
            await Task.yield()
            let frame = pictures.frame(of: window, now: 0.01)
            if frame.painted > 0 { return frame }
        }
        return pictures.frame(of: window, now: 0.01)
    }

    @Test func aShownPageIsPaintedFromChromiumsImageOverABlankWindowServerFrame() async throws {
        let page = Page(), window = Self.window()
        let pictures = Self.pictures(page)
        // The first frame asks for the image; with none yet the page counts as shown and unpainted (a blind frame).
        let first = pictures.frame(of: window, now: 0)
        #expect(first.shown == 1 && first.painted == 0 && first.layers.isEmpty)
        let painted = await Self.settle(page, pictures, window)
        #expect(painted.shown == 1 && painted.painted == 1)
        // Inside the gap the image is reused, not asked again.
        #expect(page.fetches == 1, "fetches \(page.fetches)")

        // The window server's frame: the page area is a plain light fill, as a chat pane read before this fix.
        let base = Self.solid(1, width: 400, height: 300)
        let frame = try #require(WindowImageLayer.composite(base: base, windowSize: window.frame.size, layers: painted.layers))
        let cells = WindowFrameBrightness.cells(of: frame)
        let values = stride(from: 0, to: cells.count, by: 2).map { Int(cells.dropFirst($0).prefix(2), radix: 16) ?? -1 }
        #expect(values.count == 256)
        // Cells are 16x16, rows top first; the page covers x 100..300 of 400 and y 100..200 of 300 (from the bottom).
        let inside = values[7 * 16 + 7] // row 7 (y ~ 131-150 from the top), column 7 (x ~ 175-200)
        let outside = values[1 * 16 + 1]
        #expect(inside < 40, "the page's area should show Chromium's dark page, got \(inside)")
        #expect(outside > 215, "the rest stays the window server's frame, got \(outside)")
    }

    @Test func aPageIsAskedAgainAfterTheGapAndDroppedWhenHidden() async {
        let page = Page(), window = Self.window()
        let pictures = Self.pictures(page)
        _ = pictures.frame(of: window, now: 0)
        _ = await Self.settle(page, pictures, window)
        _ = pictures.frame(of: window, now: 1)
        for _ in 0..<50 { await Task.yield() }
        #expect(page.fetches == 2, "one more request after the gap: \(page.fetches)")
        page.shows = false
        let hidden = pictures.frame(of: window, now: 2)
        #expect(hidden.shown == 0 && hidden.painted == 0 && hidden.layers.isEmpty)
        // Shown again it starts unpainted: its old picture is not reused.
        page.shows = true
        let again = pictures.frame(of: window, now: 3)
        #expect(again.shown == 1 && again.painted == 0)
    }
}
