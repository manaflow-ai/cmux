//! Show Verbose Transcript (`agentPane.toggleVerboseTranscript`) puts the focused chat's transcript at
//! Verbose and back, from the command palette; a search for "verbose" finds it. Leo, 2026-12-03:
//! "why dont we have verbose mode for claude code/the transcript".
use cmux_action_catalog::model::{KEYBOARD, PALETTE};
use cmux_action_catalog::{find, strings};

#[test]
fn show_verbose_transcript_is_a_palette_row_on_the_focused_chat() {
    let action = find("agentPane.toggleVerboseTranscript").expect("Show Verbose Transcript");
    assert_eq!(strings::resolve(&action.title, 0), "Show Verbose Transcript");
    assert_eq!(action.default_shortcut, None, "no default key: the person binds one");
    assert_ne!(action.surfaces & PALETTE, 0, "the row is in the palette");
    assert_ne!(action.surfaces & KEYBOARD, 0, "a key can be bound to it");
    assert_eq!(action.requires, ["agentPaneFocused"]);
    assert_eq!(action.targets, ["pane"]);
    for word in [
        "verbose",
        "transcript",
        "ctrl+o",
        "detail",
        "thinking",
        "tool output",
        "hooks",
        "full transcript",
    ] {
        assert!(action.keywords.contains(&word), "a search for {word:?} finds it");
    }
}
