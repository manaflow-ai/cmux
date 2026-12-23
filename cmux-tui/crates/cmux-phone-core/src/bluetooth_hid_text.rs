//! Text typed on an iPhone through the Bluetooth keyboard (`bluetooth_hid`): each character as the
//! key chords that type it on iOS with the phone's hardware keyboard layout
//! ([`crate::keyboard_layout`]; U.S. when the phone's language has no table). Plain characters are
//! one key (with Shift for capitals and shifted symbols); typographic punctuation and accented
//! letters use the layout's Option layer and its accent keys (Option-E then E is é on U.S.), as a
//! person types them on a hardware keyboard.
//!
//! An agent's prose is full of curly quotes and dashes, and before this one curly apostrophe refused
//! the whole text with "text is not available" (iphone-use-preview15, 2026-12-18). Characters no
//! key types (emoji, other scripts) are named in the refusal, so the agent can leave them out.

pub use crate::keyboard_layout::Chord;
use crate::keyboard_layout::Layout;

/// The chords that type `text` with `layout`, or the characters no key types (each once, in order).
pub fn chords(text: &str, layout: Layout) -> Result<Vec<Chord>, Vec<char>> {
    let mut out = Vec::new();
    let mut missing: Vec<char> = Vec::new();
    for ch in text.chars() {
        match character(ch, layout) {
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

/// The refusal's words for `missing`: which characters, the layout cmux assumed, and what to do.
pub fn refusal(missing: &[char], layout: Layout) -> String {
    let shown: Vec<String> = missing.iter().take(8).map(|ch| ch.to_string()).collect();
    let more = if missing.len() > 8 { ", ..." } else { "" };
    let them = if missing.len() == 1 { "it" } else { "them" };
    format!(
        "typing {}{more}: no key types {them} on the iPhone's keyboard (the {} layout, from the \
         phone's language); send the text without {them}",
        shown.join(" "),
        layout.name(),
    )
}

/// Zero-width characters that change nothing on screen: skipped rather than refused.
fn is_invisible(ch: char) -> bool {
    matches!(ch, '\u{200B}' | '\u{200C}' | '\u{200D}' | '\u{2060}' | '\u{FEFF}')
}

fn character(ch: char, layout: Layout) -> Option<Vec<Chord>> {
    let usage = match ch {
        '\n' | '\r' => 0x28,
        '\t' => 0x2B,
        // Spaces of other widths type as a space.
        '\u{2000}'..='\u{200A}' | '\u{202F}' | '\u{205F}' | '\u{3000}' => 0x2C,
        _ => return layout.chords(ch),
    };
    Some(vec![Chord { modifiers: 0, usage }])
}

#[cfg(test)]
#[path = "bluetooth_hid_text_tests.rs"]
mod tests;
