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
        var page = palette.commandsPage()
        // The empty root is intentionally Recent-only. A stable catalog query keeps this
        // screenshot fixture populated while exercising the same search path as typing in the
        // real palette.
        page.initialQuery = "tab"
        palette.show(page: page)
        if let panel = palette.visiblePanel,
           let content = panel.contentView as? PaletteContentView {
            scope.adopt(panel)
            // The existing Reduce Transparency material gives bitmap capture a solid backdrop.
            content.glass.materialOverride = .opaque
            panel.backgroundColor = .windowBackgroundColor
            FocusRoute(.system, "End editing for the Palette capture").moveKeyboard(in: panel, to: nil)
            // The command page defers hidden providers and its first search render until the
            // frame opened above has committed. Let that frame and its model update land before
            // replacing the scroll host for an offscreen bitmap capture.
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
            var settled = false
            Task { @MainActor in
                await palette.model.settle()
                settled = true
            }
            while !settled {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            let sectionSummary = palette.model.sections.map { "\($0.title):\($0.rows.count)" }.joined(separator: ",")
            print("PALETTE_CAPTURE query=\(palette.model.query) sections=\(sectionSummary) version=\(palette.model.resultsVersion) loading=\(palette.model.isLoading) ranking=\(palette.model.isRanking) ranker=\(String(describing: palette.model.searcher.loadError))")
            // Observation schedules view updates on the main actor. The model is settled above, so apply the
            // settled rows synchronously before replacing the scroll host for bitmap capture.
            content.render()
            content.prepareForOffscreenCapture()
        }
        return [registry, palette, scope]
    }
}
#endif
