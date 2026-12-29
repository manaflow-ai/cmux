import AppKit
import CmuxNextDesign
import Testing

/// Verifies ``ChromeHover`` skips redundant border mutations when unfocused, updates the focus ring
/// when focused, and keeps sublayer geometry synced across layout passes.
@MainActor @Suite struct ChromeHoverFastPathTests {
    @Test func unfocusedHoverLeavesBorderZeroAndFocusUpdatesBorder() throws {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 80, height: 28))
        let hover = ChromeHover(host, outset: NSSize(width: 2, height: 2))
        hover.layout()
        let fill = try #require(host.layer?.sublayers?.first)
        #expect(fill.frame == NSRect(x: -2, y: -2, width: 84, height: 32))

        hover.state.hovering = true
        hover.refresh(animated: false)
        #expect(fill.borderWidth == 0)

        hover.state.focused = true
        hover.refresh(animated: false)
        #expect(fill.borderWidth > 0)
        #expect(fill.borderColor != nil)

        hover.state.focused = false
        hover.refresh(animated: false)
        #expect(fill.borderWidth == 0)

        host.frame.size = NSSize(width: 100, height: 32)
        hover.layout()
        #expect(fill.frame == NSRect(x: -2, y: -2, width: 104, height: 36))
    }
}
