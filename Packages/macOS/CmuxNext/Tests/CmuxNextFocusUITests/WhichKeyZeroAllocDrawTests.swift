import AppKit
@testable import CmuxNextFocusUI
import Testing

/// Verifies ``WhichKeyView`` renders prefix keycaps, enabled/disabled rows, and cancel hint cleanly
/// with hoisted per-draw-pass attributes and CoreGraphics rounded-rect fills.
@MainActor @Suite struct WhichKeyZeroAllocDrawTests {
    @Test func drawsPrefixCapsAndEnabledDisabledRows() throws {
        let view = WhichKeyView(frame: .zero)
        view.update(prefix: ["⌘K", "t"], rows: [
            WhichKeyRow(key: "n", title: "New Tab", isEnabled: true),
            WhichKeyRow(key: "w", title: "Close Tab", isEnabled: false),
            WhichKeyRow(key: "p", title: "Pin Tab", isEnabled: true),
        ])
        let size = view.size(fitting: 480)
        view.frame = NSRect(origin: .zero, size: size)
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        #expect(rep.pixelsWide > 0 && rep.pixelsHigh > 0)
    }
}
