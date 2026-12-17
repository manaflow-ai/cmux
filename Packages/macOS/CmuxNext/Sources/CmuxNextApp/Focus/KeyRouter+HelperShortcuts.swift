import AppKit
import CmuxNextActions
import CmuxNextRemoteLayerPane

// A helper app in an any-content pane takes cmux's shortcuts only when the person said so for that app, on cmux's
// card (RemoteLayerPanes+Shortcuts, off by default), and only while its pane's view has the keyboard: the same hand-over
// as browser focus mode's to a web page, with its own way back. The pane decides (`takesShortcuts`, read at each key);
// the router only asks it, here and in ``HelperPaneKeys/takes(_:focus:facts:)``.
/// A pane whose app may take cmux's shortcuts (an any-content pane's view): the router asks it at each key.
@MainActor protocol ShortcutsTakingPane: NSView {
    /// Whether a key bound to a cmux action goes to the pane's app now instead of running.
    var takesShortcuts: Bool { get }
    /// cmux has its shortcuts again in this pane; whether the key that says so was the pane's to take (its app had
    /// them, or just gave them back).
    func returnShortcuts() -> Bool
}

extension RemoteLayerPaneView: ShortcutsTakingPane {}

extension KeyRouter {
    /// The actions no helper app takes: Quit, and the window's own state (full screen, show or hide every window),
    /// which no app in a pane can stand in for. The way back to cmux is no action at all
    /// (``returnsHelperShortcuts(_:in:)``), so no binding moves or removes it.
    nonisolated static let helperKeptActions: Set<ActionID> = ["quit", "toggleFullScreen", "showHideAllWindows"]

    /// The any-content pane that has `window`'s keyboard and whose helper app takes cmux's shortcuts now.
    static func helperTakingShortcuts(in window: NSWindow?) -> (any ShortcutsTakingPane)? {
        guard let pane = window?.firstResponder as? any ShortcutsTakingPane, pane.takesShortcuts else { return nil }
        return pane
    }

    /// Option-Command-Return (`RemoteLayerShortcutsReturnKey`) while a helper app has cmux's shortcuts: cmux has them
    /// again in that pane, and the key is consumed. It runs before the chord, the binding table and the pane's view, so
    /// the helper never sees the key and nothing it does keeps the shortcuts. Elsewhere the key routes as always.
    func returnsHelperShortcuts(_ event: NSEvent, in window: NSWindow?) -> Bool {
        guard RemoteLayerShortcutsReturnKey.matches(keyCode: event.keyCode, modifiers: event.modifierFlags),
              let pane = window?.firstResponder as? any ShortcutsTakingPane, pane.returnShortcuts() else { return false }
        cancelChord()
        return true
    }
}
