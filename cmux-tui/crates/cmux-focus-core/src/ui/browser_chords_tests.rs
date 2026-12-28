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
fn a_browser_only_chord_is_only_the_page_back_and_forward_keys() {
    let chords = BrowserOnlyChords {
        back: Some(Shortcut::command("[")),
        forward: Some(Shortcut::command("]")),
    };
    assert!(is_browser_only_chord(&typed(&["["], COMMAND), &chords));
    assert!(is_browser_only_chord(&typed(&["]"], COMMAND), &chords));
    assert!(!is_browser_only_chord(&typed(&["r"], COMMAND), &chords));
    assert!(!is_browser_only_chord(&typed(&["["], COMMAND), &BrowserOnlyChords::default()));
    assert!(is_browser_only_chord(
        &typed(&["B"], COMMAND),
        &BrowserOnlyChords { back: Some(Shortcut::command("b")), forward: None },
    ));
    // Context-sensitive Unicode lowercasing (Greek final sigma: "ΟΣ" -> "ος") matches Shortcut::new.
    assert!(is_browser_only_chord(
        &typed(&["ΟΣ"], COMMAND),
        &BrowserOnlyChords { back: Some(Shortcut::command("ΟΣ")), forward: None },
    ));
}

#[test]
fn fast_chrome_chord_matcher_matches_reserved_table_exhaustively() {
    let reserved = chrome_reserved();
    let mut all_mods = Vec::with_capacity(16);
    for mask in 0u8..16 {
        let mut flags = 0u64;
        if mask & 1 != 0 {
            flags |= COMMAND;
        }
        if mask & 2 != 0 {
            flags |= CONTROL;
        }
        if mask & 4 != 0 {
            flags |= OPTION;
        }
        if mask & 8 != 0 {
            flags |= SHIFT;
        }
        all_mods.push(flags);
    }
    for &flags in &all_mods {
        for byte in 0u8..=127 {
            let s = String::from(char::from(byte));
            let expected = reserved.contains(&Shortcut::new(&s, flags));
            let got = is_chrome_chord(&typed(&[&s], flags));
            assert_eq!(got, expected, "mismatch for byte {byte:#x} flags {flags:#x}");
        }
        for special in [LEFT_ARROW, RIGHT_ARROW, PAGE_UP, PAGE_DOWN, "\u{212A}", "é"] {
            let expected = reserved.contains(&Shortcut::new(special, flags));
            let got = is_chrome_chord(&typed(&[special], flags));
            assert_eq!(got, expected, "mismatch for {special:?} flags {flags:#x}");
        }
    }
    for chord in reserved {
        assert!(is_chrome_chord(&typed(&[&chord.key], chord.modifiers)), "missing {chord:?}");
    }
}
