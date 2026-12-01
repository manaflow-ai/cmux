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
    let mut chars = text.chars();
    matches!((chars.next(), chars.next()), (Some(c), None) if c.is_ascii() && u32::from(c) > 0x20)
}

/// `key` as the daemon takes it: a named key, a chord with Control or
/// Command, or an Option key that `option_as_alt` (Ghostty's
/// `macos-option-as-alt`: `true`, `left`, `right`) makes Alt is a `key`; other
/// typing is `text`. None: a key with no daemon name.
pub fn input(key: &KeyFacts, option_as_alt: Option<&str>) -> Option<HeldKeyInput> {
    let flags = key.flags;
    let side = flags & (LEFT_OPTION | RIGHT_OPTION);
    let has = |bit: u64| flags & bit != 0;
    let alt_key = has(OPTION)
        && (option_as_alt == Some("true")
            || (option_as_alt == Some("left") && side & LEFT_OPTION != 0)
            || (option_as_alt == Some("right") && side & RIGHT_OPTION != 0));
    let mut mods: Vec<&str> = Vec::new();
    for (bit, name) in [(COMMAND, "cmd"), (CONTROL, "ctrl"), (OPTION, "alt"), (SHIFT, "shift")] {
        if has(bit) {
            mods.push(name);
        }
    }
    if let Some(name) = key_name(key.key_code) {
        mods.push(name);
        return Some(HeldKeyInput::Key(mods.join("+")));
    }
    let plain = !has(COMMAND) && !has(CONTROL);
    if plain && alt_key {
        let base =
            key.characters_ignoring_modifiers.as_deref().filter(|base| one_printable(base))?;
        return Some(HeldKeyInput::Key(format!("alt+{base}")));
    }
    if plain {
        let text = key.characters.as_deref().filter(|text| !text.is_empty())?;
        return Some(HeldKeyInput::Text(text.to_owned()));
    }
    let character = key.characters_ignoring_modifiers.as_deref()?.to_lowercase();
    if !one_printable(&character) {
        return None;
    }
    mods.push(&character);
    Some(HeldKeyInput::Key(mods.join("+")))
}

/// The inputs of `keys`, in order, consecutive text merged; the count of keys
/// left out (no daemon name) is the second value.
pub fn inputs(keys: &[KeyFacts], option_as_alt: Option<&str>) -> (Vec<HeldKeyInput>, usize) {
    let mut out: Vec<HeldKeyInput> = Vec::new();
    let mut skipped = 0;
    for key in keys {
        let Some(one) = input(key, option_as_alt) else {
            skipped += 1;
            continue;
        };
        match (one, out.last_mut()) {
            (HeldKeyInput::Text(more), Some(HeldKeyInput::Text(earlier))) => {
                earlier.push_str(&more);
            }
            (one, _) => out.push(one),
        }
    }
    (out, skipped)
}

#[cfg(test)]
#[path = "held_key_tests.rs"]
mod tests;
