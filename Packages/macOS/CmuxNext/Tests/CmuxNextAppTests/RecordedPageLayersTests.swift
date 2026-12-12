import AppKit
import CmuxNextDesign
import CmuxNextScreenshots
import QuartzCore
import Testing

/// A launch recording paints Chromium's own page images over the window server's frame (#65978): without the Screen
/// Recording grant the window server leaves a Chromium page's area as a plain fill, so after a chat's launch image
/// gave way to the live page every recorded frame showed the chat blank, and launch_shift.py read the blank as the
/// settled frame (relaunch-shift steps 1addc85b and accc7d5f, 2026-11-29). Leo, 2026-11-28: "first frame is good,
/// second frame ruins it, then the settled frame is the same as the first frame so you shouldnt have torn down during
/// second frame." This holds the recorded page area to the page's pixels, and the missing count to a page with none.
@MainActor @Suite(.serialized) struct RecordedPageLayersTests {
    static let window = CGSize(width: 400, height: 300)
    static let pageRect = NSRect(x: 100, y: 100, width: 200, height: 100)

    static func solid(_ gray: CGFloat, width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: gray, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    /// The frame's 16x16 cells (rows top first) as luminance 0...255, as frames.json's `cells` records them.
    static func cells(_ image: CGImage) -> [Int] {
        let hex = WindowFrameBrightness.cells(of: image)
        return stride(from: 0, to: hex.count, by: 2).map { Int(hex.dropFirst($0).prefix(2), radix: 16) ?? -1 }
    }

    /// Lets the capture task run and finish (it hops to the main actor after this turn).
    static func settle(_ pages: RecordedPageLayers, at now: CFTimeInterval) async -> [WindowImageLayer] {
        for _ in 0..<200 {
            await Task.yield()
            let layers = pages.frame(at: now)
            if !layers.isEmpty { return layers }
        }
        return pages.frame(at: now)
    }

    @Test func aShownChromiumPageIsNotBlankInTheRecordedFrame() async throws {
        let page = Self.solid(0, width: 200, height: 100) // the chat as Chromium drew it: dark on the light fill
        let pages = RecordedPageLayers { (WindowImageLayer.chromiumPage(page, Self.pageRect), 0) }
        // Before the first capture answers there is nothing to paint: that frame shows the window server's fill.
        #expect(pages.frame(at: 0).isEmpty)
        pages.refresh(at: 0)
        let layers = await Self.settle(pages, at: 0.01)
        #expect(!layers.isEmpty)
        // The window server's image: the page's area is the plain light fill a blind recording kept.
        let base = Self.solid(1, width: 400, height: 300)
        let frame = try #require(WindowImageLayer.composite(base: base, windowSize: Self.window, layers: layers))
        let cells = Self.cells(frame)
        #expect(cells.count == 256)
        // The page spans x 100-300 of 400 and y 100-200 of 300 from the bottom: cell row 7, column 7 is inside it.
        #expect(cells[7 * 16 + 7] < 40, "the page's area shows Chromium's page: \(cells[7 * 16 + 7])")
        #expect(cells[1 * 16 + 1] > 215, "outside it the window server's frame stays: \(cells[1 * 16 + 1])")
        #expect(pages.missing.last == 0)
    }

    @Test func aPageThatGivesNoImageIsCountedMissingAndKeepsTheWindowServersPixels() async {
        let pages = RecordedPageLayers { ([.notCaptured(Self.pageRect)], 1) }
        pages.refresh(at: 0)
        for _ in 0..<200 { await Task.yield() }
        // Not stripes: the recording keeps the window's own pixels there, and launch_shift.py counts the frame blind.
        #expect(pages.frame(at: 0.01).isEmpty)
        #expect(pages.missing.last == 1)
    }
}
