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
        registry.context = ActionContext(rawValue: .max)
        for descriptor in registry.descriptors {
            registry.bindEffect(descriptor.id, effect: { _ in .done })
        }
        let palette = PaletteController(registry: registry, frecencyPersistence: nil)
        let scope = ThemeScope(level: .room)
        let isDark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let input = isDark
            ? ThemeInput.ghosttyDefault
            : ThemeInput(background: ThemeRGB(hex: 0xF4F6FA), foreground: ThemeRGB(hex: 0x202733))
        scope.setOverride(ThemeSpec("Palette fixture"), input: input, animated: false)
        palette.configureScopes()
        var page = palette.commandsPage()
        page.initialQuery = "tab"
        let model = palette.model
        model.reset(to: page)

        // The shooter can snapshot as soon as show() returns. The catalog is local, so rank
        // this fixed query before the first render, even on a cold start. Supersede the
        // asynchronous search scheduled by reset so it cannot replace the captured rows.
        guard let state = model.current else { return [] }
        model.searchGeneration += 1
        model.searchTask?.cancel()
        model.searchTask = nil
        var index = PaletteSearchIndex(entries: state.entries)
        let ranked = PaletteRanker().rank(
            index: &index, query: state.query, sectionOrders: state.sectionOrders,
            frecency: model.frecency, now: model.now(), showsRecent: page.showsRecent,
            keepsSectionOrder: page.keepsSectionOrder, ranksPrefixFirst: page.ranksPrefixFirst
        )
        model.deliver(state.resolve(ranked), to: state, generation: state.generation)
        // No window makes the shooter fail instead of publishing an empty command list.
        guard model.selectedItem != nil else { return [] }

        // Build the capture hierarchy before attaching it. Switching the material on a visible
        // panel reparents the field and table while AppKit is preparing the first frame.
        let panel = PalettePanel(size: PaletteLayout.windowSize(model.experiments))
        scope.adopt(panel)
        panel.backgroundColor = .windowBackgroundColor
        let content = PaletteContentView(model: model)
        content.prepareForOffscreenCapture()
        panel.contentView = content
        panel.center()
        panel.orderFront(nil)
        return [registry, palette, scope, panel]
    }
}
#endif
