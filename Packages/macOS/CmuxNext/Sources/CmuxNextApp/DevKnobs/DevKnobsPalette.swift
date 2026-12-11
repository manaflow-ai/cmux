#if DEBUG
import CmuxNextActions
import CmuxNextPalette
import CmuxNextSettingsWindow

/// The dev knobs' Command Palette rows (a Debug compile only, so DEV builds have them and NIGHTLY and
/// Release do not): the presets, the HUD, the frame time overlay, and Open Dev Knobs. Swift rows, not
/// catalog actions (cmux-action-catalog), because the knobs exist only in a Debug compile and the catalog
/// is the same in every build. Listed when the query matches ("dev", "knobs", a preset's name).
enum DevKnobsPalette {
    static func provider(services: AppServices) -> any PaletteProvider {
        let presets: [(id: String, title: String, symbol: String, words: [String])] = [
            ("off", DevKnobsStrings.paletteOff, "slider.horizontal.below.square.and.square.filled", ["off", "reset", "clear", "none"]),
            ("high-load", DevKnobsStrings.paletteHighLoad, "flame", ["high load", "cpu", "memory", "ram", "stress", "pressure", "agents"]),
            ("offline", DevKnobsStrings.paletteOffline, "wifi.slash", ["offline", "network", "no network", "airplane"]),
            ("flaky-network", DevKnobsStrings.paletteFlakyNetwork, "wifi.exclamationmark", ["flaky", "network", "latency", "jitter", "loss"]),
            ("slow-daemon", DevKnobsStrings.paletteSlowDaemon, "tortoise", ["slow", "daemon", "delay", "fail"]),
        ]
        var items: [PaletteItem] = presets.map { preset in
            row("devKnobs:preset:\(preset.id)", preset.title, preset.symbol, preset.words) { [weak services] in
                try? services?.devKnobs.preset(preset.id)
            }
        }
        items.append(row("devKnobs:hud", DevKnobsStrings.paletteShowHUD, "rectangle.on.rectangle", ["hud", "panel", "floating"]) { [weak services] in
            services?.devKnobs.showHUD(true)
        })
        items.append(row("devKnobs:frameOverlay", DevKnobsStrings.paletteFrameOverlay, "speedometer", ["fps", "frame", "frame time", "overlay", "p95"]) { [weak services] in
            try? services?.devKnobs.toggleFrameOverlay()
        })
        items.append(row("devKnobs:open", DevKnobsStrings.paletteOpen, "slider.horizontal.3", ["debug settings", "open"]) { [weak services] in
            try? services?.debugSettings.show(selection: DebugSettingsSelection(id: "dev-knobs"))
        })
        return StaticPaletteProvider(id: "dev-knobs", items: items, showsItemsForEmptyQuery: false)
    }

    private static func row(_ id: String, _ title: String, _ symbol: String, _ words: [String],
                            run: @escaping @MainActor () -> Void) -> PaletteItem {
        PaletteItem(id: id, title: title, symbol: symbol, section: RegistryPaletteProvider.section(for: .settings),
                    keywords: ["dev", "knobs", "debug", "dev knobs"] + words,
                    primary: PaletteCommand(id: "run", title: title, symbol: "return", effect: .perform(run)),
                    frecencyKey: id)
    }
}
#endif
