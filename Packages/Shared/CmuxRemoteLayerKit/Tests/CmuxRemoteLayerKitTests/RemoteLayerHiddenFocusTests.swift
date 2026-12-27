import AppKit
@testable import CmuxRemoteLayerKit
import CmuxRemoteLayerWire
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

    private final class Typed: NSObject, NSTextFieldDelegate {
        var texts: [String] = []
        var presses = 0
        func controlTextDidChange(_ notification: Notification) { texts.append((notification.object as? NSTextField)?.stringValue ?? "") }
        @objc func press() { presses += 1 }
    }

    /// cmux's copy of the elements stays readable while its window is minimized or covered. A text set there was
    /// dropped, and the client told that it worked (2026-12-22): AppKit leaves a hidden view's elements out of the tree
    /// the action's element is looked up in.
    @Test func anActionOnTheCopyOfAHiddenPaneIsDoneAndShown() async throws {
        RemoteLayerApplication.adopt(.shared)
        let content = NSView(), field = NSTextField(string: "old"), typed = Typed()
        let button = NSButton(title: "go", target: typed, action: #selector(Typed.press))
        field.delegate = typed
        content.addSubview(field)
        content.addSubview(button)
        let surface = RemoteLayerSurface(view: content)
        defer { surface.close() }
        var trees: [[RemoteLayerMessage.AccessibilityNode]] = []
        surface.bind { if case .accessibilityTree(let tree) = $0 { trees.append(tree.nodes) } }
        func wait(_ done: () -> Bool) async throws {
            for _ in 0..<150 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        }
        surface.contentChanged()
        try await wait { !trees.isEmpty }
        let shown = try #require(trees.last), text = try #require(shown.first { $0.value == "old" })
        let go = try #require(shown.first { $0.role == "AXButton" })

        surface.pause(true)
        surface.handle(.accessibilityAction(.init(seq: 1, id: text.id, verb: .setValue, value: "new")))
        #expect(field.stringValue == "new" && typed.texts == ["new"])
        surface.handle(.accessibilityAction(.init(seq: 2, id: go.id, verb: .press)))
        try await wait { typed.presses > 0 && trees.last?.contains { $0.value == "new" } == true }
        #expect(typed.presses == 1)
        #expect(trees.last?.first { $0.id == text.id }?.value == "new", "the client reads what it set")
        #expect(surface.drawingPaused)

        // Seen and hidden again: nothing goes to cmux until the next action.
        surface.pause(false)
        surface.pause(true)
        #expect(surface.stage.isHidden)
    }
}
