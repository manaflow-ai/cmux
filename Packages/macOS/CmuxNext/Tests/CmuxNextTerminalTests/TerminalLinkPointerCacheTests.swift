import AppKit
@testable import CmuxNextTerminal
import Foundation
import GhosttyNextKit
import Testing

@MainActor
struct TerminalLinkPointerCacheTests {
    @Test func poolsUnderlineViewsAcrossUpdatesAndReappliesColorWhenCleared() {
        _ = NSApplication.shared
        _ = GhosttyRuntime.shared
        let (_, continuation) = AsyncStream<TerminalOutgoing>.makeStream()
        defer { continuation.finish() }
        let surface = TerminalSurfaceView(
            io: GHOSTTY_SURFACE_IO_MANUAL,
            input: TerminalInputSink(continuation: continuation),
            session: nil
        )
        let pointer = TerminalLinkPointer(view: surface)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        let blue = NSColor.systemBlue.cgColor
        let green = NSColor.systemGreen.cgColor

        let twoRects = [CGRect(x: 4, y: 20, width: 80, height: 1), CGRect(x: 4, y: 36, width: 60, height: 1)]
        pointer.applyUnderlineRects(twoRects, color: blue, in: host)
        #expect(pointer.underlineViewAllocCount == 2)
        #expect(host.subviews.count == 2)

        // Releasing moves underline views into the pool; re-applying reuses them without new allocations.
        pointer.releaseUnderlines()
        #expect(host.subviews.isEmpty)

        pointer.applyUnderlineRects(twoRects, color: blue, in: host)
        #expect(pointer.underlineViewAllocCount == 2)
        #expect(host.subviews.count == 2)

        // Clearing layer backgroundColor forces re-apply on next update.
        host.subviews[0].layer?.backgroundColor = nil
        pointer.applyUnderlineRects(twoRects, color: blue, in: host)
        #expect(host.subviews[0].layer?.backgroundColor != nil)

        // Theme/color change while a second view remains pooled must still repaint it when popped.
        pointer.releaseUnderlines()
        pointer.applyUnderlineRects([twoRects[0]], color: green, in: host)
        #expect(pointer.underlineViewAllocCount == 2)
        #expect(host.subviews.count == 1)
        #expect(host.subviews[0].layer?.backgroundColor == green)

        pointer.applyUnderlineRects(twoRects, color: green, in: host)
        #expect(pointer.underlineViewAllocCount == 2)
        #expect(host.subviews.count == 2)
        #expect(host.subviews.allSatisfy { $0.layer?.backgroundColor == green })

        // Growing to three segments allocates only one additional view.
        let threeRects = twoRects + [CGRect(x: 4, y: 52, width: 40, height: 1)]
        pointer.applyUnderlineRects(threeRects, color: green, in: host)
        #expect(pointer.underlineViewAllocCount == 3)
        #expect(host.subviews.count == 3)
    }
}
