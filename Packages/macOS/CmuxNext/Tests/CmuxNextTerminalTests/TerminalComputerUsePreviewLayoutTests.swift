import AppKit
@testable import CmuxNextTerminal
import Testing

@MainActor @Suite struct TerminalComputerUsePreviewLayoutTests {
    @Test func tracksCursorRectInvalidationKeyAcrossSteadyAndResizedLayouts() throws {
        let preview = TerminalComputerUsePreview()
        preview.frame = NSRect(x: 0, y: 0, width: 260, height: 180)
        preview.layout()
        let first = try #require(preview.lastCursorRectKey)
        #expect(first.bounds == preview.bounds)

        // Steady layout preserves exact cursor-rect key without invalidating again.
        preview.layout()
        let steady = try #require(preview.lastCursorRectKey)
        #expect(steady.bounds == first.bounds && steady.movable == first.movable && steady.hidden == first.hidden)

        // Resizing updates the cursor-rect key.
        preview.frame = NSRect(x: 0, y: 0, width: 320, height: 220)
        preview.layout()
        let resized = try #require(preview.lastCursorRectKey)
        #expect(resized.bounds == preview.bounds)
        #expect(resized.bounds != first.bounds)
    }
}
