//! Chords a browser owns while a page, the address bar or the find bar has
//! the keyboard (Swift `BrowserChordTable`, plans/cmux-next/focus.md section
//! 5). The key router refuses the Ghostty-keybind fallback for every chord in
//! [`chrome_reserved`]; cmux's own bindings resolve before this table.
//!
//! A [`Shortcut`] keeps `Shortcut`'s matching rules: the key lowercased, and
//! only Command, Shift, Option and Control.

use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use std::sync::OnceLock;

use super::held_key::{COMMAND, CONTROL, OPTION, SHIFT};

/// The modifiers that take part in matching.
pub const RELEVANT: u64 = COMMAND | SHIFT | OPTION | CONTROL;
pub const LEFT_ARROW: &str = "\u{F702}";
pub const RIGHT_ARROW: &str = "\u{F703}";
pub const PAGE_UP: &str = "\u{F72C}";
pub const PAGE_DOWN: &str = "\u{F72D}";

/// A key equivalent and its modifiers.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Shortcut {
    pub key: String,
    pub modifiers: u64,
}

impl Shortcut {
    pub fn new(key: &str, modifiers: u64) -> Self {
        let key = if key.is_ascii() { key.to_ascii_lowercase() } else { key.to_lowercase() };
        Self { key, modifiers: modifiers & RELEVANT }
    }

    /// The key with Command, as `Shortcut(key)` makes it.
    pub fn command(key: &str) -> Self {
        Self::new(key, COMMAND)
    }
}

/// A key event as the app reads it.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct TypedKey {
    pub is_key_down: bool,
    /// `charactersIgnoringModifiers` and `characters(byApplyingModifiers: [])`,
    /// in that order, the ones the event has.
    pub keys: Vec<String>,
    /// `modifierFlags.rawValue`.
    pub flags: u64,
}

impl TypedKey {
    /// The key as typed and its unshifted base, as `ActionRegistry.resolveShortcut` reads it.
    pub fn shortcuts(&self) -> Vec<Shortcut> {
        if !self.is_key_down {
            return Vec::new();
        }
        self.keys.iter().map(|key| Shortcut::new(key, self.flags)).collect()
    }
}

/// The standard browser shortcuts on macOS, limited to Command and Control chords.
pub fn chrome_reserved() -> &'static BTreeSet<Shortcut> {
    static SET: OnceLock<BTreeSet<Shortcut>> = OnceLock::new();
    SET.get_or_init(|| {
        let cmd = Shortcut::command;
        let with = Shortcut::new;
        let cs = COMMAND | SHIFT;
        let co = COMMAND | OPTION;
        let mut set: BTreeSet<Shortcut> = [
            // Navigation: Back, Forward.
            cmd("["),
            cmd("]"),
            cmd(LEFT_ARROW),
            cmd(RIGHT_ARROW),
            // Reload, hard reload, stop.
            cmd("r"),
            with("r", cs),
            cmd("."),
            // Address bar, new tab, reopen tab, close tab/window, new window, incognito.
            cmd("l"),
            cmd("t"),
            with("t", cs),
            cmd("w"),
            with("w", cs),
            cmd("n"),
            with("n", cs),
            // Find, find next/previous, use selection for find.
            cmd("f"),
            cmd("g"),
            with("g", cs),
            cmd("e"),
            // Bookmarks.
            cmd("d"),
            with("d", cs),
            with("b", cs),
            with("b", co),
            // History, downloads, print, save, open file, view source, developer tools, JS console.
            cmd("y"),
            with("j", cs),
            cmd("p"),
            cmd("s"),
            cmd("o"),
            with("u", co),
            with("i", co),
            with("j", co),
            with("c", co),
            // Zoom.
            cmd("="),
            cmd("+"),
            cmd("-"),
            cmd("0"),
            // Next/previous tab.
            with(RIGHT_ARROW, co),
            with(LEFT_ARROW, co),
            with("]", cs),
            with("[", cs),
            with("\t", CONTROL),
            with("\t", CONTROL | SHIFT),
            with(PAGE_DOWN, CONTROL),
            with(PAGE_UP, CONTROL),
            // Edit chords a page or the address bar handles.
            cmd("a"),
            cmd("c"),
            cmd("v"),
            cmd("x"),
            cmd("z"),
            with("z", cs),
            with("v", cs),
            with("v", cs | OPTION),
        ]
        .into_iter()
        .collect();
        // Select tab 1-8, last tab.
        for digit in 1..=9 {
            set.insert(cmd(&digit.to_string()));
        }
        set
    })
}

/// Zero-allocation exact match against [`chrome_reserved`].
fn is_chrome_reserved_key(key: &str, modifiers: u64) -> bool {
    const CS: u64 = COMMAND | SHIFT;
    const CO: u64 = COMMAND | OPTION;
    const CSO: u64 = COMMAND | SHIFT | OPTION;
    const CTRL_S: u64 = CONTROL | SHIFT;

    if key.len() == 1 {
        let Some(&byte) = key.as_bytes().first() else {
            return false;
        };
        let lower = byte.to_ascii_lowercase();
        return match modifiers {
            COMMAND => matches!(
                lower,
                b'[' | b']'
                    | b'r'
                    | b'.'
                    | b'l'
                    | b't'
                    | b'w'
                    | b'n'
                    | b'f'
                    | b'g'
                    | b'e'
                    | b'd'
                    | b'y'
                    | b'p'
                    | b's'
                    | b'o'
                    | b'='
                    | b'+'
                    | b'-'
                    | b'0'..=b'9' | b'a' | b'c' | b'v' | b'x' | b'z'
            ),
            CS => matches!(
                lower,
                b'r' | b't' | b'w' | b'n' | b'g' | b'd' | b'b' | b'j' | b']' | b'[' | b'z' | b'v'
            ),
            CO => matches!(lower, b'b' | b'u' | b'i' | b'j' | b'c'),
            CSO => lower == b'v',
            CONTROL | CTRL_S => lower == b'\t',
            _ => false,
        };
    }

    match modifiers {
        COMMAND | CO => key == LEFT_ARROW || key == RIGHT_ARROW,
        CONTROL => key == PAGE_UP || key == PAGE_DOWN,
        _ => false,
    }
}

fn eq_lowercased(raw: &str, target: &str) -> bool {
    if raw.is_ascii() {
        raw.len() == target.len()
            && raw.bytes().zip(target.bytes()).all(|(a, b)| a.to_ascii_lowercase() == b)
    } else {
        raw.chars().flat_map(char::to_lowercase).eq(target.chars())
    }
}

/// Whether `key` is a chord in [`chrome_reserved`].
pub fn is_chrome_chord(key: &TypedKey) -> bool {
    if !key.is_key_down {
        return false;
    }
    let mods = key.flags & RELEVANT;
    if mods == 0 {
        return false;
    }
    key.keys.iter().any(|k| is_chrome_reserved_key(k, mods))
}

/// The actions whose chords act only in a browser context.
pub const BROWSER_ONLY_ACTIONS: [&str; 2] = ["browserBack", "browserForward"];

/// The effective chords of the browser-only actions (the app reads them from its registry).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct BrowserOnlyChords {
    pub back: Option<Shortcut>,
    pub forward: Option<Shortcut>,
}

/// Whether `key` is the effective chord of a browser-only action.
pub fn is_browser_only_chord(key: &TypedKey, chords: &BrowserOnlyChords) -> bool {
    if !key.is_key_down {
        return false;
    }
    let mods = key.flags & RELEVANT;
    [chords.back.as_ref(), chords.forward.as_ref()].into_iter().flatten().any(|chord| {
        chord.modifiers == mods && key.keys.iter().any(|k| eq_lowercased(k, &chord.key))
    })
}

#[cfg(test)]
#[path = "browser_chords_tests.rs"]
mod tests;
