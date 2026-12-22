import AppKit
@testable import CmuxRemoteLayerKit
import Testing

/// Covering cmux's window, switching tabs, minimizing and hiding cmux all hide the pane, and a person who comes back
/// types on where they were. AppKit takes the focus from a field inside a view being hidden and does not give it back
/// (2026-12-22). Headless: an off-screen window and its first responder only.
@MainActor @Suite(.serialized)
struct RemoteLayerHiddenFocusTests {
    private final class Edits: NSObject, NSTextFieldDelegate {
        var ended = 0
        func controlTextDidEndEditing(_ notification: Notification) { ended += 1 }
    }

    @Test func aHiddenPaneKeepsTheFieldAndItsSelection() throws {
        RemoteLayerApplication.adopt(.shared)
        let content = NSView(), field = NSTextField(string: "hello world"), other = NSTextField(string: "other")
        content.addSubview(field)
        content.addSubview(other)
        let surface = RemoteLayerSurface(view: content)
        defer { surface.close() }
        surface.pause(false)
        #expect(surface.window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.setSelectedRange(NSRange(location: 3, length: 4))
        let edits = Edits()
        field.delegate = edits

        surface.pause(true)
        #expect(surface.stage.isHidden)
        #expect(edits.ended == 0, "hiding the pane is not leaving the field")
        surface.pause(false)
        #expect(surface.window.firstResponder === editor && editor.selectedRange() == NSRange(location: 3, length: 4))
        editor.insertText("XY", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(field.currentEditor()?.string == "helXYorld")

        // Only the hiding itself is refused: the app may still move its focus while hidden.
        surface.pause(true)
        #expect(surface.window.makeFirstResponder(other) && edits.ended == 1)
        surface.pause(false)
        #expect(other.currentEditor() != nil)
    }

    @Test func aHiddenPaneKeepsATextViewsCaret() {
        RemoteLayerApplication.adopt(.shared)
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        text.string = "hello world"
        let surface = RemoteLayerSurface(view: text)
        defer { surface.close() }
        surface.pause(false)
        #expect(surface.window.makeFirstResponder(text))
        text.setSelectedRange(NSRange(location: 5, length: 0))
        surface.pause(true)
        surface.pause(false)
        #expect(surface.window.firstResponder === text && text.selectedRange().location == 5)
    }
}
