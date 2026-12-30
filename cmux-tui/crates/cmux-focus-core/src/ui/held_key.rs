//! A held key as the daemon takes it for a terminal whose view is gone (Swift
//! `HeldKeyInput`): `text` is written as typed (`send`), `key` is a chord the
//! daemon encodes with the terminal's own modes (`send-key`). The app reads
//! each `NSEvent` into [`KeyFacts`].

use serde::{Deserialize, Serialize};

/// `NSEvent.ModifierFlags` bits.
pub const SHIFT: u64 = 1 << 17;
pub const CONTROL: u64 = 1 << 18;
pub const OPTION: u64 = 1 << 19;
pub const COMMAND: u64 = 1 << 20;
/// The device bits of the left and right Option keys (IOKit's
/// NX_DEVICELALTKEYMASK and NX_DEVICERALTKEYMASK).
pub const LEFT_OPTION: u64 = 0x20;
pub const RIGHT_OPTION: u64 = 0x40;

/// What the app reads of a key-down.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct KeyFacts {
    pub key_code: u16,
    /// `modifierFlags.rawValue`, device bits included.
    pub flags: u64,
    pub characters: Option<String>,
    pub characters_ignoring_modifiers: Option<String>,
}

/// One input for the daemon's terminal.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum HeldKeyInput {
    Text(String),
    Key(String),
}

/// The daemon's names (`key_input_from_chord`) of keys typed by key code.
pub fn key_name(code: u16) -> Option<&'static str> {
    Some(match code {
        36 | 76 => "enter",
        48 => "tab",
        49 => "space",
        53 => "esc",
        51 => "backspace",
        117 => "delete",
        114 => "insert",
        123 => "left",
        124 => "right",
        125 => "down",
        126 => "up",
        115 => "home",
        119 => "end",
        116 => "pageup",
        121 => "pagedown",
        122 => "f1",
        120 => "f2",
        99 => "f3",
        118 => "f4",
        96 => "f5",
        97 => "f6",
        98 => "f7",
        100 => "f8",
        101 => "f9",
        109 => "f10",
        103 => "f11",
        111 => "f12",
        105 => "f13",
        107 => "f14",
        113 => "f15",
        106 => "f16",
        64 => "f17",
        79 => "f18",
        80 => "f19",
        90 => "f20",
        _ => return None,
    })
}

/// One printable ASCII character (no space): what the daemon names a chord by.
fn one_printable(text: &str) -> bool {
    text.len() == 1 && text.as_bytes().first().is_some_and(|&b| b.is_ascii() && b > 0x20)
}

/// Formats `[cmd+][ctrl+][alt+][shift+]<key>` in a single exact-sized allocation.
fn format_chord(flags: u64, key: &str) -> String {
    let mut cap = key.len();
    for (bit, len) in [(COMMAND, 4usize), (CONTROL, 5), (OPTION, 4), (SHIFT, 6)] {
        if flags & bit != 0 {
            cap = cap.saturating_add(len);
        }
    }
    let mut out = String::with_capacity(cap);
    for (bit, name) in [(COMMAND, "cmd"), (CONTROL, "ctrl"), (OPTION, "alt"), (SHIFT, "shift")] {
        if flags & bit != 0 {
            out.push_str(name);
            out.push('+');
        }
    }
    out.push_str(key);
    out
}

enum BorrowedInput<'a> {
    Text(&'a str),
    Key(String),
}

fn classify<'a>(key: &'a KeyFacts, option_as_alt: Option<&str>) -> Option<BorrowedInput<'a>> {
    let flags = key.flags;
    if let Some(name) = key_name(key.key_code) {
        return Some(BorrowedInput::Key(format_chord(flags, name)));
    }
    let plain = flags & (COMMAND | CONTROL) == 0;
    if plain {
        let side = flags & (LEFT_OPTION | RIGHT_OPTION);
        let alt_key = flags & OPTION != 0
            && (option_as_alt == Some("true")
                || (option_as_alt == Some("left") && side & LEFT_OPTION != 0)
                || (option_as_alt == Some("right") && side & RIGHT_OPTION != 0));
        if alt_key {
            let base =
                key.characters_ignoring_modifiers.as_deref().filter(|base| one_printable(base))?;
            let mut out = String::with_capacity(base.len().saturating_add(4));
            out.push_str("alt+");
            out.push_str(base);
            return Some(BorrowedInput::Key(out));
        }
        let text = key.characters.as_deref().filter(|text| !text.is_empty())?;
        return Some(BorrowedInput::Text(text));
    }
    let raw = key.characters_ignoring_modifiers.as_deref()?;
    if raw.is_ascii() {
        if raw.len() != 1 {
            return None;
        }
        let byte = *raw.as_bytes().first()?;
        if byte <= 0x20 {
            return None;
        }
        let buf = [byte.to_ascii_lowercase()];
        let ch = std::str::from_utf8(&buf).ok()?;
        return Some(BorrowedInput::Key(format_chord(flags, ch)));
    }
    let character = raw.to_lowercase();
    if !one_printable(&character) {
        return None;
    }
    Some(BorrowedInput::Key(format_chord(flags, &character)))
}

/// `key` as the daemon takes it: a named key, a chord with Control or
/// Command, or an Option key that `option_as_alt` (Ghostty's
/// `macos-option-as-alt`: `true`, `left`, `right`) makes Alt is a `key`; other
/// typing is `text`. None: a key with no daemon name.
pub fn input(key: &KeyFacts, option_as_alt: Option<&str>) -> Option<HeldKeyInput> {
    match classify(key, option_as_alt)? {
        BorrowedInput::Text(text) => Some(HeldKeyInput::Text(text.to_owned())),
        BorrowedInput::Key(chord) => Some(HeldKeyInput::Key(chord)),
    }
}

/// The inputs of `keys`, in order, consecutive text merged; the count of keys
/// left out (no daemon name) is the second value.
pub fn inputs(keys: &[KeyFacts], option_as_alt: Option<&str>) -> (Vec<HeldKeyInput>, usize) {
    let mut out: Vec<HeldKeyInput> = Vec::new();
    let mut skipped = 0usize;
    for key in keys {
        let Some(one) = classify(key, option_as_alt) else {
            skipped = skipped.saturating_add(1);
            continue;
        };
        match (one, out.last_mut()) {
            (BorrowedInput::Text(more), Some(HeldKeyInput::Text(earlier))) => {
                earlier.push_str(more);
            }
            (BorrowedInput::Text(text), _) => out.push(HeldKeyInput::Text(text.to_owned())),
            (BorrowedInput::Key(chord), _) => out.push(HeldKeyInput::Key(chord)),
        }
    }
    (out, skipped)
}

#[cfg(test)]
#[path = "held_key_tests.rs"]
mod tests;
