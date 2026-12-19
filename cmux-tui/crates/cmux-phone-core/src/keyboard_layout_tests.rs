use super::*;

fn typed(layout: Layout, text: &str) -> Vec<(u8, u8)> {
    text.chars()
        .flat_map(|ch| layout.chords(ch).unwrap_or_default())
        .map(|chord| (chord.modifiers, chord.usage))
        .collect()
}

const ALL: [Layout; 6] = [Layout::Us, Layout::Gb, Layout::De, Layout::Fr, Layout::Es, Layout::It];

#[test]
fn the_phone_language_picks_its_standard_layout() {
    let pick = |language: &str| Layout::for_phone(Some(language), None);
    assert_eq!(pick("en-US"), Layout::Us);
    assert_eq!(pick("en"), Layout::Us);
    assert_eq!(pick("en-AU"), Layout::Us);
    assert_eq!(pick("en-GB"), Layout::Gb);
    assert_eq!(pick("en_IE"), Layout::Gb);
    assert_eq!(pick("de-DE"), Layout::De);
    assert_eq!(pick("de-AT"), Layout::De);
    assert_eq!(pick("de"), Layout::De);
    assert_eq!(pick("fr-FR"), Layout::Fr);
    assert_eq!(pick("fr"), Layout::Fr);
    assert_eq!(pick("fr-CA"), Layout::Us, "Canadian French has its own layout");
    assert_eq!(pick("fr-CH"), Layout::De, "Swiss layouts are QWERTZ");
    assert_eq!(pick("es-ES"), Layout::Es);
    assert_eq!(pick("es-419"), Layout::Es);
    assert_eq!(pick("it-IT"), Layout::It);
    assert_eq!(pick("ja-JP"), Layout::Us);
    assert_eq!(pick("zh-Hans-CN"), Layout::Us);
    assert_eq!(pick(""), Layout::Us);
    assert_eq!(Layout::for_phone(None, None), Layout::Us);
}

/// "en" says no region: the locale's (the same language's) does; another language's does not.
#[test]
fn the_locale_gives_a_region_the_language_lacks() {
    assert_eq!(Layout::for_phone(Some("en"), Some("en_GB")), Layout::Gb);
    assert_eq!(Layout::for_phone(Some("en-US"), Some("en_GB")), Layout::Us);
    assert_eq!(Layout::for_phone(Some("fr"), Some("fr_CA")), Layout::Us);
    assert_eq!(Layout::for_phone(Some("en"), Some("de_DE")), Layout::Us);
    assert_eq!(Layout::for_phone(None, Some("de_DE")), Layout::De);
}

/// Letters, digits and ASCII punctuation each type with one chord on U.S. as before.
#[test]
fn us_keeps_its_keys() {
    assert_eq!(typed(Layout::Us, "azAZ"), vec![(0, 0x04), (0, 0x1D), (SHIFT, 0x04), (SHIFT, 0x1D)]);
    assert_eq!(
        typed(Layout::Us, "1!@~`"),
        vec![(0, 0x1E), (SHIFT, 0x1E), (SHIFT, 0x1F), (SHIFT, 0x35), (0, 0x35)]
    );
    for ch in (' '..='~').filter(char::is_ascii_graphic) {
        assert_eq!(typed(Layout::Us, &ch.to_string()).len(), 1, "{ch}");
    }
}

#[test]
fn british_moves_the_at_sign_and_pound() {
    assert_eq!(
        typed(Layout::Gb, "@£#\""),
        vec![(SHIFT, 0x1F), (SHIFT, 0x20), (OPTION, 0x20), (SHIFT, 0x34)]
    );
    assert_eq!(typed(Layout::Gb, "z"), vec![(0, 0x1D)]);
    // ~ from the accent key and Space; ` only on the unmeasured key left of 1.
    assert_eq!(typed(Layout::Gb, "~"), vec![(OPTION, 0x11), (0, 0x2C)]);
    assert_eq!(Layout::Gb.chords('`'), None);
}

#[test]
fn german_is_qwertz_with_its_umlauts() {
    assert_eq!(typed(Layout::De, "zyZ"), vec![(0, 0x1C), (0, 0x1D), (SHIFT, 0x1C)]);
    // The digit row's shifted signs: " on 2, / on 7, = on 0.
    assert_eq!(
        typed(Layout::De, "\"/=("),
        vec![(SHIFT, 0x1F), (SHIFT, 0x24), (SHIFT, 0x27), (SHIFT, 0x25)]
    );
    assert_eq!(
        typed(Layout::De, "äöüßÜ"),
        vec![(0, 0x34), (0, 0x33), (0, 0x2F), (0, 0x2D), (SHIFT, 0x2F)]
    );
    assert_eq!(
        typed(Layout::De, "@[{|\\-"),
        vec![
            (OPTION, 0x0F),
            (OPTION, 0x22),
            (OPTION, 0x25),
            (OPTION, 0x24),
            (OPTION | SHIFT, 0x24),
            (0, 0x38)
        ]
    );
    // é: the acute accent key right of ß, then E.
    assert_eq!(typed(Layout::De, "é"), vec![(0, 0x2E), (0, 0x08)]);
    assert_eq!(Layout::De.chords('<'), None, "on the unmeasured ISO key");
}

#[test]
fn french_is_azerty_with_shifted_digits() {
    assert_eq!(
        typed(Layout::Fr, "aqzwm"),
        vec![(0, 0x14), (0, 0x04), (0, 0x1A), (0, 0x1D), (0, 0x33)]
    );
    assert_eq!(typed(Layout::Fr, "12"), vec![(SHIFT, 0x1E), (SHIFT, 0x1F)]);
    assert_eq!(
        typed(Layout::Fr, "éèàçù"),
        vec![(0, 0x1F), (0, 0x24), (0, 0x27), (0, 0x26), (0, 0x34)]
    );
    assert_eq!(
        typed(Layout::Fr, "@#.,"),
        vec![(OPTION, 0x31), (OPTION | SHIFT, 0x31), (SHIFT, 0x36), (0, 0x10)]
    );
    // ê has its own Option chord; û is the circumflex key right of P, then U.
    assert_eq!(typed(Layout::Fr, "ê"), vec![(OPTION, 0x08)]);
    assert_eq!(typed(Layout::Fr, "û"), vec![(0, 0x2F), (0, 0x18)]);
}

#[test]
fn spanish_has_its_enye_and_accent_keys() {
    assert_eq!(typed(Layout::Es, "ñÑ"), vec![(0, 0x33), (SHIFT, 0x33)]);
    assert_eq!(
        typed(Layout::Es, "\"&¿¡"),
        vec![(SHIFT, 0x1F), (SHIFT, 0x23), (SHIFT, 0x2E), (0, 0x2E)]
    );
    assert_eq!(typed(Layout::Es, "@"), vec![(OPTION, 0x1F)]);
    assert_eq!(typed(Layout::Es, "á"), vec![(0, 0x34), (0, 0x04)]);
    assert_eq!(Layout::Es.chords('\\'), None, "on the unmeasured ISO key");
}

#[test]
fn italian_has_its_accented_vowels() {
    assert_eq!(
        typed(Layout::It, "èòàùì"),
        vec![(0, 0x2F), (0, 0x33), (0, 0x34), (0, 0x31), (0, 0x2E)]
    );
    assert_eq!(typed(Layout::It, "é£"), vec![(SHIFT, 0x2F), (SHIFT, 0x20)]);
    assert_eq!(typed(Layout::It, "@#"), vec![(OPTION, 0x33), (OPTION, 0x34)]);
    assert_eq!(typed(Layout::It, "zy"), vec![(0, 0x1D), (0, 0x1C)]);
}

/// Every layout types every letter and digit, and a typical sentence of its language.
#[test]
fn every_layout_types_letters_digits_and_its_prose() {
    for layout in ALL {
        for ch in ('a'..='z').chain('A'..='Z').chain('0'..='9') {
            assert!(layout.chords(ch).is_some(), "{} {ch}", layout.name());
        }
        for ch in ".,:;!?'\"()-_/".chars() {
            assert!(layout.chords(ch).is_some(), "{} {ch}", layout.name());
        }
    }
    for (layout, text) in [
        (Layout::De, "Grüße aus Köln, schön!"),
        (Layout::Fr, "Où est le café ? À côté, Noël."),
        (Layout::Es, "¿Mañana? ¡Sí, señor!"),
        (Layout::It, "Perché è già così?"),
        (Layout::Gb, "£5, “quoted” — fine"),
    ] {
        for ch in text.chars() {
            assert!(layout.chords(ch).is_some(), "{} {ch} in {text}", layout.name());
        }
    }
}

/// A Command shortcut presses the layout's letter (Command-A is the U.S. Q key on AZERTY).
#[test]
fn shortcut_letters_follow_the_layout() {
    assert_eq!(Layout::Us.letter_usage('a'), Some(0x04));
    assert_eq!(Layout::Fr.letter_usage('a'), Some(0x14));
    assert_eq!(Layout::De.letter_usage('z'), Some(0x1C));
    assert_eq!(Layout::De.letter_usage('l'), Some(0x0F));
    assert_eq!(Layout::Us.letter_usage('A'), None);
}
