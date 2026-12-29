import AppKit
@testable import CmuxNextAgentPane
import Testing

@MainActor @Suite struct UIPointerHighlightCacheTests {
    @Test func cachesChipAttributedTextAndWidthAcrossRepaintsAndInvalidatesOnChipChange() throws {
        let view = UIPointerHighlightView(frame: NSRect(x: 0, y: 0, width: 240, height: 80))
        let firstElement = UIPointerNativeElement(
            kind: .control, title: "New Workspace", identifier: nil,
            frame: NSRect(x: 10, y: 10, width: 120, height: 28), role: nil, viewType: "NSButton"
        )
        view.show(firstElement, look: .outline, outlineIn: NSRect(x: 0, y: 0, width: 240, height: 80), around: firstElement.frame)

        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 240, pixelsHigh: 80,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))

        func drawOnce() {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            view.draw(view.bounds)
            NSGraphicsContext.restoreGraphicsState()
        }

        drawOnce()
        let first = try #require(view.cachedChipText)
        #expect(first.chip == view.chip)
        #expect(first.width > 0)

        drawOnce()
        let second = try #require(view.cachedChipText)
        #expect(first.text === second.text)
        #expect(first.width == second.width)

        let secondElement = UIPointerNativeElement(
            kind: .tab, title: "Settings", identifier: nil,
            frame: NSRect(x: 10, y: 10, width: 100, height: 28), role: nil, viewType: "TabCell"
        )
        view.show(secondElement, look: .filled, outlineIn: NSRect(x: 0, y: 0, width: 240, height: 80), around: secondElement.frame)
        drawOnce()
        let updated = try #require(view.cachedChipText)
        #expect(updated.chip == view.chip)
        #expect(updated.text !== first.text)
    }
}
