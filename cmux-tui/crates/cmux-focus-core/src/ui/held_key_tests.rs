use super::*;

fn key(characters: &str, flags: u64, ignoring: Option<&str>, code: u16) -> KeyFacts {
    KeyFacts {
        key_code: code,
        flags,
        characters: Some(characters.to_owned()),
        characters_ignoring_modifiers: Some(ignoring.unwrap_or(characters).to_owned()),
    }
}

fn option_a(left: bool) -> KeyFacts {
    key("å", OPTION | if left { LEFT_OPTION } else { RIGHT_OPTION }, Some("a"), 0)
}

#[test]
fn option_is_alt_when_the_setting_says_so() {
    let (left, right) = (option_a(true), option_a(false));
    let alt = Some(HeldKeyInput::Key("alt+a".into()));
    let composed = Some(HeldKeyInput::Text("å".into()));
    assert_eq!(input(&left, Some("true")), alt);
    assert_eq!(input(&right, Some("true")), alt);
    assert_eq!(input(&left, Some("left")), alt);
    assert_eq!(
        input(&right, Some("left")),
        composed,
        "the right Option key composes when only the left one is Alt"
    );
    assert_eq!(input(&right, Some("right")), alt);
    assert_eq!(input(&left, Some("false")), composed);
    assert_eq!(input(&left, None), composed);
}

#[test]
fn control_arrows_and_text_keep_their_order() {
    const FUNCTION: u64 = 1 << 23;
    const NUMERIC_PAD: u64 = 1 << 21;
    let keys = [
        key("l", 0, None, 37),
        key("s", 0, None, 1),
        key("\u{F700}", FUNCTION | NUMERIC_PAD, None, 126),
        key("\u{3}", CONTROL, Some("c"), 8),
        key("\r", 0, None, 36),
    ];
    let (got, skipped) = inputs(&keys, None);
    assert_eq!(
        got,
        vec![
            HeldKeyInput::Text("ls".into()),
            HeldKeyInput::Key("up".into()),
            HeldKeyInput::Key("ctrl+c".into()),
            HeldKeyInput::Key("enter".into()),
        ]
    );
    assert_eq!(skipped, 0);
}

#[test]
fn a_chord_names_its_unshifted_character_and_a_key_with_no_name_is_skipped() {
    assert_eq!(
        input(&key("C", COMMAND | SHIFT, Some("C"), 8), None),
        Some(HeldKeyInput::Key("cmd+shift+c".into()))
    );
    assert_eq!(
        input(&key("\u{0}", CONTROL, Some(" "), 49), None),
        Some(HeldKeyInput::Key("ctrl+space".into()))
    );
    let (got, skipped) =
        inputs(&[key("x", CONTROL, Some("é"), 200), key("", 0, Some(""), 0)], None);
    assert!(got.is_empty());
    assert_eq!(skipped, 2);
    // Non-ASCII character that lowercases to printable ASCII (Kelvin sign -> 'k') matches baseline.
    assert_eq!(
        input(&key("\u{212A}", COMMAND, Some("\u{212A}"), 40), None),
        Some(HeldKeyInput::Key("cmd+k".into()))
    );
}
