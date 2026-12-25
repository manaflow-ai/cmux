//! Which strokes a key event means, and whether a stroke matches it, per
//! `app.shortcutLayout` (key-vectors.json's `$shortcutComment`).

use crate::stroke::named_key;
use crate::table::table;
use crate::{KeyEvent, Mods, ShortcutLayout, Stroke};

#[inline]
fn named_code_for_mac(mac: u16) -> Option<&'static str> {
    match mac {
        36 => Some("Enter"),
        53 => Some("Escape"),
        76 => Some("NumpadEnter"),
        116 => Some("PageUp"),
        121 => Some("PageDown"),
        123 => Some("ArrowLeft"),
        124 => Some("ArrowRight"),
        125 => Some("ArrowDown"),
        126 => Some("ArrowUp"),
        _ => None,
    }
}

#[inline]
fn named_physical_by_code(code: &str) -> Option<(&'static str, u16)> {
    match code {
        "Enter" => Some(("enter", 36)),
        "NumpadEnter" => Some(("enter", 76)),
        "Escape" => Some(("escape", 53)),
        "PageUp" => Some(("pageup", 116)),
        "PageDown" => Some(("pagedown", 121)),
        "ArrowLeft" => Some(("left", 123)),
        "ArrowRight" => Some(("right", 124)),
        "ArrowDown" => Some(("down", 125)),
        "ArrowUp" => Some(("up", 126)),
        _ => None,
    }
}

/// The W3C code of a macOS virtual key code (kVK_*), from key-styles.json's `keys` and the
/// named keys (Escape, Enter, the arrows, PageUp, PageDown).
pub fn code_for_mac_key_code(mac: u16) -> Option<&'static str> {
    if let Some(key) = table().find_by_mac(mac) {
        return Some(key.code.as_str());
    }
    named_code_for_mac(mac)
}

/// The macOS virtual key code of a W3C code, the inverse of [`code_for_mac_key_code`].
pub fn mac_key_code_for_code(code: &str) -> Option<u16> {
    if let Some(key) = table().find_by_code(code) {
        return Some(key.mac);
    }
    named_physical_by_code(code).map(|(_, mac)| mac)
}

/// What the key at W3C `code` types on the US layout (`KeyZ` is `z`, `BracketLeft` is `[`).
pub fn qwerty_char(code: &str) -> Option<&'static str> {
    table().find_by_code(code).map(|k| k.qwerty.as_str())
}

/// The named key of an event: by its key name (`escape`), else by its code (`ArrowDown`).
#[inline]
fn event_named(event: &KeyEvent<'_>) -> Option<&'static str> {
    let key = event.key;
    if key.len() >= 2
        && key.len() <= 10
        && key.is_ascii()
        && let Some(named) = named_key(key)
    {
        return Some(named);
    }
    let code = event.code?;
    named_physical_by_code(code).map(|(name, _)| name)
}

#[inline]
fn is_dead_or_non_ascii(key: &str) -> bool {
    key.is_empty() || key == "Dead" || !key.is_ascii()
}

/// The longest candidate key, in bytes (a named key such as `pagedown`, or one character).
pub const CANDIDATE_KEY_MAX: usize = 15;
/// At most this many candidates per key: the typed character, the digit, the Shift-consumed one.
pub const CANDIDATES_MAX: usize = 3;

/// One stroke a key-down may mean, held inline (no allocation): `key` is lowercase UTF-8.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Candidate {
    pub mods: Mods,
    bytes: [u8; CANDIDATE_KEY_MAX],
    len: u8,
}

impl Candidate {
    const EMPTY: Candidate =
        Candidate { mods: Mods::NONE, bytes: [0u8; CANDIDATE_KEY_MAX], len: 0 };

    #[inline]
    pub(crate) fn from_ascii_byte(mods: Mods, byte: u8) -> Self {
        let mut bytes = [0u8; CANDIDATE_KEY_MAX];
        if let Some(slot) = bytes.first_mut() {
            *slot = byte;
        }
        Candidate { mods, bytes, len: 1 }
    }

    #[inline]
    pub(crate) fn from_exact_bytes(mods: Mods, src: &[u8]) -> Option<Self> {
        if src.is_empty() || src.len() > CANDIDATE_KEY_MAX {
            return None;
        }
        let len = u8::try_from(src.len()).ok()?;
        let mut bytes = [0u8; CANDIDATE_KEY_MAX];
        if let Some(dst) = bytes.get_mut(..src.len()) {
            dst.copy_from_slice(src);
        }
        Some(Candidate { mods, bytes, len })
    }

    #[inline]
    fn new(mods: Mods, key: &str) -> Option<Self> {
        let key_bytes = key.as_bytes();
        if key_bytes.len() == 1
            && let Some(&b) = key_bytes.first()
        {
            return Some(Self::from_ascii_byte(mods, b.to_ascii_lowercase()));
        }
        if key_bytes.is_empty() || key_bytes.len() > CANDIDATE_KEY_MAX {
            return None;
        }
        let len = u8::try_from(key_bytes.len()).ok()?;
        let mut bytes = [0u8; CANDIDATE_KEY_MAX];
        for (dst, &src) in bytes.iter_mut().zip(key_bytes) {
            *dst = src.to_ascii_lowercase();
        }
        Some(Candidate { mods, bytes, len })
    }

    /// The key, lowercase (ASCII letters lowered; other characters as typed).
    pub fn key(&self) -> &str {
        std::str::from_utf8(self.key_bytes()).unwrap_or("")
    }

    /// The key's UTF-8 bytes.
    #[inline]
    pub fn key_bytes(&self) -> &[u8] {
        self.bytes.get(..usize::from(self.len)).unwrap_or(&[])
    }

    /// Copies the candidate's zero-padded key bytes into a 16-byte NUL-terminated buffer.
    #[inline]
    pub(crate) fn copy_nul_terminated(&self) -> [u8; 16] {
        let mut out = [0u8; 16];
        if let Some(dst) = out.get_mut(..CANDIDATE_KEY_MAX) {
            dst.copy_from_slice(&self.bytes);
        }
        out
    }

    #[inline]
    pub fn matches(&self, stroke: &Stroke) -> bool {
        self.mods == stroke.mods && self.key_bytes() == stroke.key.as_bytes()
    }

    pub fn to_stroke(&self) -> Stroke {
        Stroke { mods: self.mods, key: self.key().to_owned() }
    }
}

/// The candidates of one key-down, in priority order, without duplicates.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Candidates {
    items: [Candidate; CANDIDATES_MAX],
    len: u8,
}

impl Default for Candidates {
    #[inline]
    fn default() -> Self {
        Candidates { items: [Candidate::EMPTY; CANDIDATES_MAX], len: 0 }
    }
}

impl Candidates {
    #[inline]
    fn push(&mut self, candidate: Option<Candidate>) {
        let Some(candidate) = candidate else { return };
        let used = usize::from(self.len);
        if self.as_slice().contains(&candidate) {
            return;
        }
        if let Some(slot) = self.items.get_mut(used) {
            *slot = candidate;
            self.len = self.len.saturating_add(1);
        }
    }

    #[inline]
    pub(crate) fn as_slice(&self) -> &[Candidate] {
        self.items.get(..usize::from(self.len)).unwrap_or(&[])
    }

    pub fn iter(&self) -> impl Iterator<Item = &Candidate> {
        self.as_slice().iter()
    }

    pub fn len(&self) -> usize {
        usize::from(self.len)
    }

    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    #[inline]
    pub fn contains(&self, stroke: &Stroke) -> bool {
        self.as_slice().iter().any(|c| c.matches(stroke))
    }

    #[inline]
    pub(crate) fn contains_candidate(&self, target: &Candidate) -> bool {
        self.as_slice().contains(target)
    }

    #[inline]
    pub(crate) fn mods_mask(&self) -> u16 {
        let mut mask = 0u16;
        for c in self.as_slice() {
            mask |= 1u16.wrapping_shl(c.mods.bits());
        }
        mask
    }
}

/// The strokes a key-down may mean in the `layout` mode, in priority order and deduplicated,
/// each with its own modifiers, with no allocation (a surface looks each one up in its
/// binding index). [`stroke_matches`] is "the candidates contain the binding".
///
/// - A named key (by key name or W3C code): that name, with the event's modifiers.
/// - qwertyPositions with a known physical key: the US character of that key.
/// - followLayout (and qwertyPositions without a physical key): the character the layout
///   types (a dead key or a non-ASCII character counts as its US position), then a digit-row
///   key's digit, then a character the layout types only with Shift, with Shift taken out of
///   the modifiers (never a letter's capital).
pub fn key_candidates(layout: ShortcutLayout, event: &KeyEvent<'_>) -> Candidates {
    let mut out = Candidates::default();
    if let Some(named) = event_named(event) {
        out.push(Candidate::from_exact_bytes(event.mods, named.as_bytes()));
        return out;
    }
    if layout == ShortcutLayout::QwertyPositions
        && let Some(us) = event.code.and_then(qwerty_char)
    {
        out.push(Candidate::new(event.mods, us));
        return out;
    }
    let typed = if is_dead_or_non_ascii(event.key) {
        event.code.and_then(qwerty_char)
    } else {
        Some(event.key)
    };
    out.push(typed.and_then(|key| Candidate::new(event.mods, key)));
    if let Some(digit) = event.code.and_then(|c| c.strip_prefix("Digit"))
        && digit.len() == 1
        && let Some(&b) = digit.as_bytes().first()
        && b.is_ascii_digit()
    {
        out.push(Some(Candidate::from_ascii_byte(event.mods, b)));
    }
    if event.mods.shift
        && let Some(shifted) = event.shifted_key
        && shifted.is_ascii()
        && !shifted.bytes().any(|b| b.is_ascii_alphabetic())
    {
        out.push(Candidate::new(event.mods.without_shift(), shifted));
    }
    out
}

/// [`key_candidates`] as owned strokes.
pub fn candidates(layout: ShortcutLayout, event: &KeyEvent<'_>) -> Vec<Stroke> {
    key_candidates(layout, event).iter().map(Candidate::to_stroke).collect()
}

/// Whether `stroke` matches `event` in the `layout` mode: whether it is one of the key's
/// [`key_candidates`]. Modifiers always match exactly, Shift included, except for a character
/// the layout types only with Shift (followLayout).
pub fn stroke_matches(layout: ShortcutLayout, stroke: &Stroke, event: &KeyEvent<'_>) -> bool {
    key_candidates(layout, event).contains(stroke)
}
