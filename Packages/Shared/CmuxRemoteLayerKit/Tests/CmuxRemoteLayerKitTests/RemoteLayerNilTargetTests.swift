import AppKit
import Testing
@testable import CmuxRemoteLayerKit

/// 2026-12-15 app campaign: a helper's window is never key for real, so `NSApp.keyWindow` and `mainWindow` were nil
/// and an action sent to no target found no responder: a text view's own Cut, Copy and Paste menu items stayed
/// disabled, a button without a target and `NSApp.sendAction(_:to: nil, from:)` did nothing.
@Suite("Actions sent to no target in a helper", .serialized)
@MainActor
struct RemoteLayerNilTargetTests {
    final class Copier: NSView {
        var copies = 0
        override var acceptsFirstResponder: Bool { true }
        @objc func copy(_ sender: Any?) { copies += 1 }
    }

    /// Runs `body` with the panes of other suites' tests (open across their awaits) unfocused, so the windows made
    /// here are the only ones that may have cmux's keyboard. Each test is synchronous on the main actor: no other test
    /// runs until it ends.
    static func alone(_ body: () throws -> Void) rethrows {
        // NSApp is nil until something makes the application: in a run where this suite comes first, nothing has.
        let others = NSApplication.shared.windows.compactMap { $0 as? RemoteLayerWindow }.filter(\.hostFocused)
        others.forEach { $0.hostFocused = false }
        defer { others.forEach { $0.hostFocused = true } }
        try body()
    }

    static func window(with view: NSView, focused: Bool = true) -> RemoteLayerWindow {
        // Another suite's window may have made a plain NSApplication first: the helper's init adopts it, so do the same.
        RemoteLayerApplication.adopt(.shared)
        let window = RemoteLayerWindow(size: NSSize(width: 300, height: 200))
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        window.contentView = view
        window.makeFirstResponder(view)
        window.hostFocused = focused
        return window
    }

    /// An assistive app focused a field and read it back as not focused while cmux was in the background (2026-12-22).
    @Test("the app names the focused element while cmux is inactive, and none without cmux's keyboard")
    func focusedElementWhileInactive() throws { try Self.alone {
        let text = NSTextView()
        let window = Self.window(with: text)
        defer { window.close() }
        #expect(!window.hostActive)
        #expect(NSApp.accessibilityFocusedUIElement as? NSObject === text)
        window.hostFocused = false
        #expect(NSApp.accessibilityFocusedUIElement as? NSObject !== text)
    } }

    @Test("an action sent to no target reaches the first responder")
    func sendActionToNil() throws { try Self.alone {
        let copier = Copier()
        let window = Self.window(with: copier)
        defer { window.close() }
        #expect(NSApp.keyWindow === window)
        #expect(NSApp.mainWindow === window)
        #expect(NSApp.sendAction(#selector(Copier.copy(_:)), to: nil, from: nil))
        #expect(copier.copies == 1)
    } }

    @Test("the pane with cmux's keyboard is the key window, of two")
    func theFocusedPaneIsKey() { Self.alone {
        let first = Self.window(with: Copier(), focused: false), second = Self.window(with: Copier(), focused: true)
        defer { first.close(); second.close() }
        #expect(NSApp.keyWindow === second)
    } }

    /// Cut and Copy, not Paste: Paste's state is the person's clipboard (a test never writes it), and a CI step
    /// outside the GUI login has no pasteboard at all.
    @Test("a text view's Cut and Copy menu items are enabled")
    func textMenuIsEnabled() throws { try Self.alone {
        let text = NSTextView()
        text.string = "Some text"
        text.setSelectedRange(NSRange(location: 0, length: 4))
        let window = Self.window(with: text)
        defer { window.close() }
        let menu = try #require(NSTextView.defaultMenu)
        let copy = try #require(menu.items.first { $0.action == #selector(NSText.copy(_:)) })
        let cut = try #require(menu.items.first { $0.action == #selector(NSText.cut(_:)) })
        menu.update()
        #expect(copy.isEnabled)
        #expect(cut.isEnabled)
    } }
}
