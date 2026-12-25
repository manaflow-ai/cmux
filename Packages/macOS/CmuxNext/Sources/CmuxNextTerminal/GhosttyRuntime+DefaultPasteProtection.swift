import GhosttyNextKit

/// cmux's `clipboard-paste-protection` default, which differs from Ghostty's: off. Ghostty asks
/// "Paste into the terminal?" before every multi-line paste while the program has bracketed paste
/// off; cmux classic never asked unless the person turned its Confirm Unsafe Paste setting on
/// (`confirmUnsafePaste`, off by default). It is loaded before the user's Ghostty config files, so
/// a `clipboard-paste-protection = true` of theirs still turns the prompt on.
extension GhosttyRuntime {
    static let pasteProtectionDefaultLine = "clipboard-paste-protection = false"

    /// Loads the default before the user's files.
    static func loadPasteProtectionDefault(into config: ghostty_config_t) {
        let line = pasteProtectionDefaultLine
        line.withCString { ghostty_config_load_string(config, $0, UInt(line.utf8.count), "cmux-next") }
    }

    /// The `clipboard-paste-protection` a user config made of `text` (Ghostty config lines)
    /// resolves to, loaded the way `loadConfig` loads it, for tests.
    static func pasteProtection(configText text: String) -> Bool? {
        _ = shared // runs ghostty_init, which config_new needs
        guard let config = ghostty_config_new() else { return nil }
        defer { ghostty_config_free(config) }
        loadPasteProtectionDefault(into: config)
        text.withCString { ghostty_config_load_string(config, $0, UInt(text.utf8.count), "test") }
        ghostty_config_finalize(config)
        var value = true
        return configGet(config, &value, key: "clipboard-paste-protection") ? value : nil
    }
}
