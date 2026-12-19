import AppKit
import CmuxRemoteLayerWire
import Testing
@testable import CmuxRemoteLayerKit

/// 2026-12-15 app campaign: cmux sends Command-C, V and Z as Edit actions, and the SDK sent them only down the
/// responder chain. A spreadsheet that copies and pastes cells in `keyDown` never got Command-C or Command-V, and
/// Command-Z always stopped at the window (NSWindow implements `undo:` for its undo manager) with nothing to undo.
@Suite("Edit actions in a helper")
@MainActor
struct RemoteLayerEditTests {
    /// A view that keeps its own copy and undo, as a grid or a canvas does: it reads the shortcuts in `keyDown`.
    final class KeyReader: NSView {
        var keys: [(String, UInt16, NSEvent.ModifierFlags)] = []
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with event: NSEvent) {
            keys.append((event.charactersIgnoringModifiers ?? "", event.keyCode,
                         event.modifierFlags.intersection(.deviceIndependentFlagsMask)))
        }
    }

    /// A view that implements the Edit actions, as a text view does.
    final class ActionTaker: NSView, NSUserInterfaceValidations {
        var actions: [String] = []
        var keyDowns = 0
        var canUndo = true
        override var acceptsFirstResponder: Bool { true }
        @objc func copy(_ sender: Any?) { actions.append("copy:") }
        @objc func undo(_ sender: Any?) { actions.append("undo:") }
        override func keyDown(with event: NSEvent) { keyDowns += 1 }
        func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
            item.action == #selector(undo(_:)) ? canUndo : true
        }
    }

    static func window(with view: NSView) -> (RemoteLayerWindow, RemoteLayerInput) {
        _ = RemoteLayerApplication.shared
        let window = RemoteLayerWindow(size: NSSize(width: 200, height: 200))
        view.frame = NSRect(x: 0, y: 0, width: 200, height: 200)
        window.contentView = view
        window.makeFirstResponder(view)
        // As while the pane has cmux's keyboard in the active cmux.
        window.hostActive = true
        window.hostFocused = true
        return (window, RemoteLayerInput(window: window))
    }

    @Test("an Edit action no responder takes reaches the view as its shortcut")
    func shortcutsReachKeyDown() throws {
        let reader = KeyReader()
        let (window, input) = Self.window(with: reader)
        defer { window.close() }
        input.edit(.init(seq: 1, action: "copy:"))
        input.edit(.init(seq: 2, action: "paste:"))
        input.edit(.init(seq: 3, action: "undo:"))
        input.edit(.init(seq: 4, action: "redo:"))
        try #require(reader.keys.count == 4)
        #expect(reader.keys.map(\.0) == ["c", "v", "z", "Z"])
        #expect(reader.keys.map(\.1) == [8, 9, 6, 6])
        #expect(reader.keys[0].2 == .command)
        #expect(reader.keys[3].2 == [.command, .shift])
    }

    @Test("a responder that implements the action gets it, not the key")
    func actionsGoToTheResponder() {
        let taker = ActionTaker()
        let (window, input) = Self.window(with: taker)
        defer { window.close() }
        input.edit(.init(seq: 1, action: "copy:"))
        input.edit(.init(seq: 2, action: "undo:"))
        #expect(taker.actions == ["copy:", "undo:"])
        #expect(taker.keyDowns == 0)
    }

    @Test("an action its responder disables goes on as the key, as a disabled menu item lets it")
    func disabledActionsGoOnAsKeys() {
        let taker = ActionTaker()
        taker.canUndo = false
        let (window, input) = Self.window(with: taker)
        defer { window.close() }
        input.edit(.init(seq: 1, action: "undo:"))
        #expect(taker.actions.isEmpty)
        #expect(taker.keyDowns == 1)
        // The window's own undo: with nothing on its undo manager, Command-Z is not swallowed there.
        let reader = KeyReader()
        let (other, otherInput) = Self.window(with: reader)
        defer { other.close() }
        #expect(otherInput.editTarget(for: NSSelectorFromString("undo:")) == nil)
    }

    @Test("delete: has no shortcut, so with no responder it does nothing")
    func deleteWithoutResponder() {
        let reader = KeyReader()
        let (window, input) = Self.window(with: reader)
        defer { window.close() }
        input.edit(.init(seq: 1, action: "delete:"))
        #expect(reader.keys.isEmpty)
    }
}
