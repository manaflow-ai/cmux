use super::*;
use crate::keyboard_layout::{OPTION, SHIFT};

fn typed(text: &str) -> Vec<(u8, u8)> {
    chords(text, Layout::Us)
        .unwrap_or_default()
        .iter()
        .map(|chord| (chord.modifiers, chord.usage))
        .collect()
}

/// An agent's story with curly quotes, dashes and an ellipsis was refused whole on the 16 Plus
/// (iphone-use-preview15, 2026-12-18): each now types the character itself with the Option layer.
#[test]
fn typographic_punctuation_types_with_the_option_layer() {
    assert_eq!(typed("\u{2019}"), vec![(OPTION | SHIFT, 0x30)]);
    assert_eq!(typed("\u{2018}"), vec![(OPTION, 0x30)]);
    assert_eq!(typed("\u{201C}\u{201D}"), vec![(OPTION, 0x2F), (OPTION | SHIFT, 0x2F)]);
    assert_eq!(typed("\u{2013}\u{2014}"), vec![(OPTION, 0x2D), (OPTION | SHIFT, 0x2D)]);
    assert_eq!(typed("\u{2026}"), vec![(OPTION, 0x33)]);
    let story = "\u{201C}It\u{2019}s late,\u{201D} she said \u{2014} and left\u{2026}";
    assert!(chords(story, Layout::Us).is_ok(), "{:?}", chords(story, Layout::Us));
}

#[test]
fn accented_letters_type_as_the_accent_key_then_the_letter() {
    assert_eq!(typed("é"), vec![(OPTION, 0x08), (0, 0x08)]);
    assert_eq!(typed("É"), vec![(OPTION, 0x08), (SHIFT, 0x08)]);
    assert_eq!(typed("ñ"), vec![(OPTION, 0x11), (0, 0x11)]);
    assert_eq!(typed("ü"), vec![(OPTION, 0x18), (0, 0x18)]);
    assert_eq!(typed("à"), vec![(OPTION, 0x35), (0, 0x04)]);
    assert_eq!(typed("ô"), vec![(OPTION, 0x0C), (0, 0x12)]);
    assert_eq!(typed("ç"), vec![(OPTION, 0x06)]);
    assert!(chords("Crème brûlée à São Paulo, Mañana, Zoë", Layout::Us).is_ok());
}

#[test]
fn plain_text_types_as_before() {
    assert_eq!(typed("aB!"), vec![(0, 0x04), (SHIFT, 0x05), (SHIFT, 0x1E)]);
    assert_eq!(
        typed("a\u{2009}b"),
        vec![(0, 0x04), (0, 0x2C), (0, 0x05)],
        "a thin space is a space"
    );
    assert_eq!(typed("a\u{200B}b"), vec![(0, 0x04), (0, 0x05)], "a zero-width space is skipped");
}

/// What no key types is refused by name, once each, so the agent can resend without it.
#[test]
fn characters_no_key_types_are_named() {
    assert_eq!(chords("hi 🙂 你 🙂", Layout::Us), Err(vec!['🙂', '你']));
    let why = refusal(&['🙂', '你'], Layout::Us);
    assert!(why.contains('🙂') && why.contains('你'), "{why}");
    assert!(why.contains("without them"), "{why}");
}

/// On a phone set to German, the U.S. chords typed y for z and ; for ö: the text follows the
/// layout cmux assumed from the phone's language, and the refusal names that layout.
#[test]
fn text_follows_the_phone_layout() {
    let german = |text: &str| -> Vec<(u8, u8)> {
        chords(text, Layout::De)
            .unwrap_or_default()
            .iter()
            .map(|c| (c.modifiers, c.usage))
            .collect()
    };
    assert_eq!(german("zy"), vec![(0, 0x1C), (0, 0x1D)]);
    assert_eq!(german("ö@"), vec![(0, 0x33), (OPTION, 0x0F)]);
    assert_eq!(german("\n\t"), vec![(0, 0x28), (0, 0x2B)]);
    assert_eq!(chords("a<b", Layout::De), Err(vec!['<']));
    let why = refusal(&['<'], Layout::De);
    assert!(why.contains("German layout"), "{why}");
}
