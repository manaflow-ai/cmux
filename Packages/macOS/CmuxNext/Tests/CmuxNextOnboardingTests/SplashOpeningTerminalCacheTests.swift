import AppKit
@testable import CmuxNextOnboarding
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.closesItsWindows) struct SplashOpeningTerminalCacheTests {
    private static func drawView(_ view: NSView) {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: max(1, Int(view.bounds.width)), pixelsHigh: max(1, Int(view.bounds.height)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
    }

    @Test func cachesBoundsPathsAndSkipsRedundantRedrawOnSteadyLayout() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.closeAfterTest() }
        let terminal = SplashOpeningTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        window.contentView?.addSubview(terminal)
        terminal.layout()
        #expect(terminal.contentView.frame == terminal.bounds)

        // Draw once to populate cached bounds paths, then verify steady redraw reuses exact CGPath instances.
        Self.drawView(terminal.contentView)
        let first = try #require(terminal.contentView.cachedBoundsPaths)
        Self.drawView(terminal.contentView)
        let second = try #require(terminal.contentView.cachedBoundsPaths)
        #expect(first.card === second.card)
        #expect(first.rim === second.rim)

        // Steady layout with unchanged bounds must not re-dirty contentView.
        terminal.contentView.displayIfNeeded()
        terminal.contentView.needsDisplay = false
        terminal.layout()
        #expect(!terminal.contentView.needsDisplay)
        #expect(terminal.contentView.layer?.needsDisplay() != true)

        // Resizing updates frame, dirties display, and rebuilds cached CGPaths.
        terminal.frame = NSRect(x: 0, y: 0, width: 720, height: 440)
        terminal.layout()
        #expect(terminal.contentView.frame == terminal.bounds)
        #expect(terminal.contentView.needsDisplay || terminal.contentView.layer?.needsDisplay() == true)
        Self.drawView(terminal.contentView)
        let resized = try #require(terminal.contentView.cachedBoundsPaths)
        #expect(resized.card !== first.card)
        #expect(resized.rim !== first.rim)
    }
}
