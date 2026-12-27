import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct FloatingDialogEscapeTests {
    private static func escapeKey(in window: NSWindow, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil,
                                      characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                      isARepeat: false, keyCode: 53))
    }

    @Test func floatingDialogWithoutCancelButtonIgnoresModifiedEscapeAndActiveIME() throws {
        _ = NSApplication.shared
        let spec = CmuxDialogSpec(
            title: "Run failed",
            lines: ["Something failed."],
            buttons: [CmuxDialogButton(id: "ok", title: "OK", role: .default)],
            identifier: "test.floatingDialog.escape")
        let panel = CmuxFloatingDialogPanel(identifier: "test.floatingDialog.escape.panel")
        defer { panel.hide(); panel.close() }
        _ = panel.show(spec) { _ in }
        #expect(panel.isVisible)

        // Modified Escape must not dismiss.
        panel.sendEvent(try Self.escapeKey(in: panel, modifiers: [.command]))
        panel.sendEvent(try Self.escapeKey(in: panel, modifiers: [.option]))
        #expect(panel.isVisible)

        // Active IME composition in firstResponder must not be dismissed by Escape.
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        panel.contentView?.addSubview(editor)
        #expect(panel.makeFirstResponder(editor))
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(editor.hasMarkedText())
        panel.sendEvent(try Self.escapeKey(in: panel))
        #expect(panel.isVisible, "Escape while IME has marked text must not close the floating dialog")

        // Plain Escape after IME unmarks dismisses the dialog.
        editor.unmarkText()
        panel.sendEvent(try Self.escapeKey(in: panel))
        #expect(!panel.isVisible)
    }

    @Test func nativePopupContentIgnoresModifiedEscapeAndClosesOnPlainEscape() throws {
        _ = NSApplication.shared
        let content = NativePopupContent(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        let window = NSWindow(contentRect: content.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = content

        var dismissed = 0
        content.onDismiss = { dismissed += 1 }

        content.keyDown(with: try Self.escapeKey(in: window, modifiers: [.shift]))
        content.keyDown(with: try Self.escapeKey(in: window, modifiers: [.option]))
        #expect(dismissed == 0, "modified Escape must not dismiss NativePopupContent")

        content.keyDown(with: try Self.escapeKey(in: window))
        #expect(dismissed == 1)
    }
}
