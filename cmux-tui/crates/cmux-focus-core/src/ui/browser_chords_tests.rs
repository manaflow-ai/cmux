use super::*;

fn typed(keys: &[&str], flags: u64) -> TypedKey {
    TypedKey { is_key_down: true, keys: keys.iter().map(|k| (*k).to_owned()).collect(), flags }
}

#[test]
fn the_browser_chords_are_reserved_and_others_are_not() {
    assert!(is_chrome_chord(&typed(&["["], COMMAND)));
    assert!(is_chrome_chord(&typed(&["{", "["], COMMAND | SHIFT)), "Cmd-Shift-[ arrives as {{");
    assert!(is_chrome_chord(&typed(&["\t"], CONTROL)));
    assert!(is_chrome_chord(&typed(&["9"], COMMAND)));
    assert!(is_chrome_chord(&typed(&["L"], COMMAND)), "the key is lowercased");
    assert!(!is_chrome_chord(&typed(&["k"], COMMAND)));
    assert!(!is_chrome_chord(&typed(&["["], CONTROL)));
    assert!(!is_chrome_chord(&TypedKey { is_key_down: false, ..typed(&["["], COMMAND) }));
    assert_eq!(chrome_reserved().len(), 60);
}

#[test]
fn device_and_function_bits_do_not_count() {
    assert!(is_chrome_chord(&typed(&[LEFT_ARROW], COMMAND | (1 << 23) | (1 << 21) | 0x8)));
}

#[test]
fn a_browser_only_chord_maps_to_its_page_history_action() {
    let chords = BrowserOnlyChords {
        back: Some(Shortcut::command("[")),
        forward: Some(Shortcut::command("]")),
    };
    assert!(is_browser_only_chord(&typed(&["["], COMMAND), &chords));
    assert_eq!(page_history_action(&typed(&["]"], COMMAND), &chords), Some("focusHistoryForward"));
    assert_eq!(page_history_action(&typed(&["["], COMMAND), &chords), Some("focusHistoryBack"));
    assert_eq!(page_history_action(&typed(&["r"], COMMAND), &chords), None);
    assert!(!is_browser_only_chord(&typed(&["["], COMMAND), &BrowserOnlyChords::default()));
}
