//! Text typed on an iPhone through the Bluetooth keyboard (`bluetooth_hid`): each character as the
//! key chords a US keyboard types it with on iOS. Plain ASCII is one key (with Shift for capitals
//! and shifted symbols); typographic punctuation and accented Latin letters use the layout's Option
//! layer and its accent keys (Option-E then E is é), as a person types them on a hardware keyboard.
//!
//! An agent's prose is full of curly quotes and dashes, and before this one curly apostrophe refused
//! the whole text with "text is not available" (iphone-use-preview15, 2026-12-18). Characters no
//! key types (emoji, other scripts) are named in the refusal, so the agent can leave them out.

use crate::input;

/// The modifier bits of a keyboard report (`bluetooth_hid::SHIFT`, `OPTION`).
const SHIFT: u8 = 0x02;
const OPTION: u8 = 0x04;

/// One key pressed with modifiers held.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Chord {
    pub modifiers: u8,
    pub usage: u8,
}

/// The chords that type `text`, or the characters no key types (each once, in order).
pub fn chords(text: &str) -> Result<Vec<Chord>, Vec<char>> {
    let mut out = Vec::new();
    let mut missing: Vec<char> = Vec::new();
    for ch in text.chars() {
        match character(ch) {
            Some(keys) => out.extend(keys),
            None if is_invisible(ch) => {}
            None => {
                if !missing.contains(&ch) {
                    missing.push(ch);
                }
            }
        }
    }
    if missing.is_empty() { Ok(out) } else { Err(missing) }
}

/// The refusal's words for `missing`: which characters, and what to do.
pub fn refusal(missing: &[char]) -> String {
    let shown: Vec<String> = missing.iter().take(8).map(|ch| ch.to_string()).collect();
    let more = if missing.len() > 8 { ", ..." } else { "" };
    format!(
        "typing {}{more}: no key types {} on the iPhone's keyboard; send the text without {}",
        shown.join(" "),
        if missing.len() == 1 { "it" } else { "them" },
        if missing.len() == 1 { "it" } else { "them" },
    )
}

/// Zero-width characters that change nothing on screen: skipped rather than refused.
fn is_invisible(ch: char) -> bool {
    matches!(ch, '\u{200B}' | '\u{200C}' | '\u{200D}' | '\u{2060}' | '\u{FEFF}')
}

fn key(modifiers: u8, usage: u8) -> Chord {
    Chord { modifiers, usage }
}

/// The usage of a letter key.
fn letter(ch: char) -> u8 {
    0x04 + (ch.to_ascii_lowercase() as u8 - b'a')
}

fn character(ch: char) -> Option<Vec<Chord>> {
    if let Some(stroke) = input::stroke(ch) {
        let usage = u8::try_from(stroke.usage).ok()?;
        return Some(vec![key(if stroke.shift { SHIFT } else { 0 }, usage)]);
    }
    if let Some((modifiers, usage)) = option_layer(ch) {
        return Some(vec![key(modifiers, usage)]);
    }
    if let Some((accent, base)) = accented(ch) {
        let shift = if base.is_ascii_uppercase() { SHIFT } else { 0 };
        return Some(vec![key(OPTION, accent), key(shift, letter(base))]);
    }
    // Spaces of other widths type as a space; an ellipsis character as three periods would change
    // nothing a reader sees, but Option-; types the character itself.
    if matches!(ch, '\u{2000}'..='\u{200A}' | '\u{202F}' | '\u{205F}' | '\u{3000}') {
        return Some(vec![key(0, 0x2C)]);
    }
    None
}

/// A character the US layout's Option layer types with one chord: (modifiers, key usage).
fn option_layer(ch: char) -> Option<(u8, u8)> {
    const O: u8 = OPTION;
    const OS: u8 = OPTION | SHIFT;
    Some(match ch {
        '\u{201C}' => (O, 0x2F),  // “ Option-[
        '\u{201D}' => (OS, 0x2F), // ” Option-Shift-[
        '\u{2018}' => (O, 0x30),  // ‘ Option-]
        '\u{2019}' => (OS, 0x30), // ’ Option-Shift-]
        '\u{2013}' => (O, 0x2D),  // – Option-hyphen
        '\u{2014}' => (OS, 0x2D), // — Option-Shift-hyphen
        '\u{2026}' => (O, 0x33),  // … Option-;
        '\u{2022}' => (O, 0x25),  // • Option-8
        '\u{00B0}' => (OS, 0x25), // ° Option-Shift-8
        '\u{00A0}' => (O, 0x2C),  // no-break space, Option-Space
        '\u{00AB}' => (O, 0x31),  // « Option-backslash
        '\u{00BB}' => (OS, 0x31), // » Option-Shift-backslash
        '\u{00A1}' => (O, 0x1E),  // ¡ Option-1
        '\u{00BF}' => (OS, 0x38), // ¿ Option-Shift-/
        '\u{20AC}' => (OS, 0x1F), // € Option-Shift-2
        '\u{00A3}' => (O, 0x20),  // £ Option-3
        '\u{00A2}' => (O, 0x21),  // ¢ Option-4
        '\u{00A5}' => (O, 0x1C),  // ¥ Option-Y
        '\u{00A7}' => (O, 0x23),  // § Option-6
        '\u{00B6}' => (O, 0x24),  // ¶ Option-7
        '\u{00A9}' => (O, 0x0A),  // © Option-G
        '\u{00AE}' => (O, 0x15),  // ® Option-R
        '\u{2122}' => (O, 0x1F),  // ™ Option-2
        '\u{00B1}' => (OS, 0x2E), // ± Option-Shift-=
        '\u{2260}' => (O, 0x2E),  // ≠ Option-=
        '\u{2264}' => (O, 0x36),  // ≤ Option-,
        '\u{2265}' => (O, 0x37),  // ≥ Option-.
        '\u{00F7}' => (O, 0x38),  // ÷ Option-/
        '\u{2248}' => (O, 0x1B),  // ≈ Option-X
        '\u{221E}' => (O, 0x22),  // ∞ Option-5
        '\u{03C0}' => (O, 0x13),  // π Option-P
        '\u{00E7}' => (O, 0x06),  // ç Option-C
        '\u{00C7}' => (OS, 0x06), // Ç Option-Shift-C
        '\u{00DF}' => (O, 0x16),  // ß Option-S
        '\u{00F8}' => (O, 0x12),  // ø Option-O
        '\u{00D8}' => (OS, 0x12), // Ø Option-Shift-O
        '\u{00E5}' => (O, 0x04),  // å Option-A
        '\u{00C5}' => (OS, 0x04), // Å Option-Shift-A
        '\u{00E6}' => (O, 0x34),  // æ Option-'
        '\u{00C6}' => (OS, 0x34), // Æ Option-Shift-'
        '\u{0153}' => (O, 0x14),  // œ Option-Q
        '\u{0152}' => (OS, 0x14), // Œ Option-Shift-Q
        _ => return None,
    })
}

/// An accented letter as the US layout's accent key (pressed with Option) and the base letter.
fn accented(ch: char) -> Option<(u8, char)> {
    const ACUTE: u8 = 0x08; // Option-E
    const GRAVE: u8 = 0x35; // Option-`
    const CIRCUMFLEX: u8 = 0x0C; // Option-I
    const DIAERESIS: u8 = 0x18; // Option-U
    const TILDE: u8 = 0x11; // Option-N
    const TABLE: &[(u8, &str, &str)] = &[
        (ACUTE, "áéíóúÁÉÍÓÚ", "aeiouAEIOU"),
        (GRAVE, "àèìòùÀÈÌÒÙ", "aeiouAEIOU"),
        (CIRCUMFLEX, "âêîôûÂÊÎÔÛ", "aeiouAEIOU"),
        (DIAERESIS, "äëïöüÿÄËÏÖÜŸ", "aeiouyAEIOUY"),
        (TILDE, "ãñõÃÑÕ", "anoANO"),
    ];
    TABLE.iter().find_map(|(accent, accented, base)| {
        let index = accented.chars().position(|c| c == ch)?;
        base.chars().nth(index).map(|letter| (*accent, letter))
    })
}

#[cfg(test)]
#[path = "bluetooth_hid_text_tests.rs"]
mod tests;
