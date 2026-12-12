import GhosttyNextKit

/// cmux's Ghostty keybind defaults, loaded before the user's files, so a
/// later `keybind` line of theirs for the same trigger replaces the unbind
/// inside Ghostty's config. Ghostty's macOS default
/// `super+j=scroll_to_selection` is unbound: Cmd-J is cmux's leader key
/// (`LeaderLayer` in CmuxNextActions), and Scroll to Selection moved to
/// Cmd-J J (`terminal.scrollToSelection`). The key router arms the leader
/// before a terminal sees the key, so a user's Ghostty `super+j` keybind
/// runs only once the leader chords are unbound in cmux.json.
///
/// Like the shipping cmux (plans/cmux-next/terminal-shortcuts.md), these
/// Ghostty window defaults are unbound so the keys reach the terminal
/// program: `super+enter=toggle_fullscreen` (cmux's full screen is
/// Ctrl-Cmd-F), `super+alt+w=close_tab:this` (Cmd-W closes a tab) and
/// `super+alt+shift+w=close_all_windows`.
///
/// Ghostty's macOS `super+[` / `super+]` (`goto_split:previous` / `next`) are unbound too: pane focus
/// keys are Ctrl-Cmd-H/J/K/L and the Cmd-Opt arrows, and a web page and the Markdown viewer take
/// Cmd-[ / Cmd-] for Back / Forward. Kept, they were a second default key for a pane the other keys
/// already reach, whose meaning changed with focus (Lawrence 2026-12-06: "i see cmd[] shortcuts when
/// i hold cmd like same thing as cmd ctrl l which is a conflict and is bad and should not be the
/// default"). They surfaced once Cmd-[ / Cmd-] stopped being Go Back / Go Forward (2026-12-02).
extension GhosttyRuntime {
    nonisolated static let cmuxDefaultKeybindLines = [
        "keybind = super+j=unbind",
        "keybind = super+enter=unbind",
        "keybind = super+alt+w=unbind",
        "keybind = super+alt+shift+w=unbind",
        "keybind = super+[=unbind",
        "keybind = super+]=unbind",
    ]

    /// Loads the defaults into `config`; call before the user's files.
    static func loadKeybindDefaults(into config: ghostty_config_t) {
        for line in cmuxDefaultKeybindLines {
            line.withCString { ghostty_config_load_string(config, $0, UInt(line.utf8.count), "cmux-next") }
        }
    }

    /// Whether Ghostty `action` has a keybind in a user config made of
    /// `text` (Ghostty config lines), loaded the way `loadConfig` loads it,
    /// for tests.
    static func isBound(_ action: String, configText text: String) -> Bool {
        guard let config = ghostty_config_new() else { return false }
        defer { ghostty_config_free(config) }
        loadKeybindDefaults(into: config)
        text.withCString { ghostty_config_load_string(config, $0, UInt(text.utf8.count), "test") }
        ghostty_config_finalize(config)
        let trigger = action.withCString { ghostty_config_trigger(config, $0, UInt(action.utf8.count)) }
        switch trigger.tag {
        case GHOSTTY_TRIGGER_UNICODE: return trigger.key.unicode != 0
        case GHOSTTY_TRIGGER_PHYSICAL: return trigger.key.physical != GHOSTTY_KEY_UNIDENTIFIED
        default: return false
        }
    }
}
