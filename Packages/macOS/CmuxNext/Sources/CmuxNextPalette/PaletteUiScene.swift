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
        let palette = PaletteController(registry: registry, frecencyPersistence: nil)
        let scope = ThemeScope(level: .room)
        let isDark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let input = isDark
            ? ThemeInput.ghosttyDefault
            : ThemeInput(background: ThemeRGB(hex: 0xF4F6FA), foreground: ThemeRGB(hex: 0x202733))
        scope.setOverride(ThemeSpec("Palette fixture"), input: input, animated: false)
        palette.show(.commands)
        palette.preparePanelForPreview(in: scope)
        return [registry, palette, scope]
    }
}
#endif
