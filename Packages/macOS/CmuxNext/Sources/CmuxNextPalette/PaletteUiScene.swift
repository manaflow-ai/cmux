#if DEBUG
public import AppKit
import CmuxNextActions
import CmuxNextDesign
import CmuxTheme

/// DEBUG ONLY: the UI shell's Palette scene (Prototypes/UiLayerHost `cmux-ui-palette --shoot DIR --scene
/// palette-commands`, goal auto-ui-preview-under-60s). It opens the Cmd-Shift-P command palette over the full action
/// catalog (``ActionRegistry/standard()``) with no frecency history, so a push to CmuxNextPalette (a row, the field,
/// the chrome, a ranking) gets a before and after without the app.
@MainActor
public struct PaletteUiScene {
    public init() {}

    /// Opens the palette's panel (the shooter draws every window a scene opens) and returns what the caller keeps
    /// alive for the shot.
    public static func show() -> [AnyObject] {
        let registry = ActionRegistry.standard()
        let fixtureActions: [ActionID] = [
            "newWindow", "newTab", "openBrowser", "splitRight", "toggleSidebar",
            "terminal.increaseFontSize", "globalSearch", "openSettings",
        ]
        for action in fixtureActions {
            registry.bindEffect(action, effect: { _ in .done })
        }
        let palette = PaletteController(registry: registry, frecencyPersistence: nil)
        let scope = ThemeScope(level: .room)
        let isDark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let input = isDark
            ? ThemeInput.ghosttyDefault
            : ThemeInput(background: ThemeRGB(hex: 0xF4F6FA), foreground: ThemeRGB(hex: 0x202733))
        scope.setOverride(ThemeSpec("Palette fixture"), input: input, animated: false)
        let existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        palette.show(.commands)
        if let panel = NSApp.windows.first(where: { $0 is PalettePanel && !existingWindows.contains(ObjectIdentifier($0)) }),
           let content = panel.contentView as? PaletteContentView {
            scope.adopt(panel)
            // The offscreen cache leaves the glass-hosted content blank. Use the
            // existing Reduce Transparency material with the same content and layout.
            content.glass.materialOverride = .opaque
            panel.backgroundColor = .windowBackgroundColor
            FocusRoute(.system, "End editing for the Palette capture").moveKeyboard(in: panel, to: nil)
        }
        return [registry, palette, scope]
    }
}
#endif
