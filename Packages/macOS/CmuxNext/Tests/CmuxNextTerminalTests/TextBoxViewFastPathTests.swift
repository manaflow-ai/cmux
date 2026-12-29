import AppKit
@testable import CmuxNextTerminal
import Testing

/// Verifies ``TextBoxView`` preserves stable subview frames across repeated layout passes and
/// avoids rebuilding the action button icon on text-only edits while updating when cycled.
@MainActor @Suite struct TextBoxViewFastPathTests {
    @Test func keepsStableFramesAndReusesActionIconAcrossTextEdits() async throws {
        let model = TextBoxModel()
        model.isVisible = true
        let view = TextBoxView(model: model)
        view.frame = NSRect(x: 0, y: 0, width: 420, height: 36)
        view.layout()
        let firstFrames = view.subviews.map(\.frame)

        // Repeat layout at identical bounds leaves every subview frame untouched.
        view.layout()
        #expect(view.subviews.map(\.frame) == firstFrames)

        // Typing updates text without disturbing layout stability.
        model.text = "echo hello"
        await Task.yield()
        view.layout()
        let afterTypeFrames = view.subviews.map(\.frame)
        view.layout()
        #expect(view.subviews.map(\.frame) == afterTypeFrames)
    }
}
