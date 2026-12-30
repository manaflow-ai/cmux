//! One stroke of the keybindings.json syntax: modifiers, then one key.

use crate::matching::Candidate;
use crate::{CANDIDATE_KEY_MAX, Mods};

/// A named key's canonical name, accepting a few common spellings (`esc`, `return`,
/// `arrowdown`, `page_up`).
pub(crate) fn named_key(name: &str) -> Option<&'static str> {
    match name.len() {
        2 if name.eq_ignore_ascii_case("up") => Some("up"),
        3 if name.eq_ignore_ascii_case("esc") => Some("escape"),
        4 => {
            if name.eq_ignore_ascii_case("down") {
                Some("down")
            } else if name.eq_ignore_ascii_case("left") {
                Some("left")
            } else {
                None
            }
        }
        5 => {
            if name.eq_ignore_ascii_case("enter") {
                Some("enter")
            } else if name.eq_ignore_ascii_case("right") {
                Some("right")
            } else {
                None
            }
        }
        6 => {
            if name.eq_ignore_ascii_case("escape") {
                Some("escape")
            } else if name.eq_ignore_ascii_case("return") {
                Some("enter")
            } else if name.eq_ignore_ascii_case("pageup") {
                Some("pageup")
            } else {
                None
            }
        }
        7 => {
            if name.eq_ignore_ascii_case("arrowup") {
                Some("up")
            } else if name.eq_ignore_ascii_case("page_up") {
                Some("pageup")
            } else {
                None
            }
        }
        8 if name.eq_ignore_ascii_case("pagedown") => Some("pagedown"),
        9 => {
            if name.eq_ignore_ascii_case("arrowdown") {
                Some("down")
            } else if name.eq_ignore_ascii_case("arrowleft") {
                Some("left")
            } else if name.eq_ignore_ascii_case("page_down") {
                Some("pagedown")
            } else {
                None
            }
        }
        10 if name.eq_ignore_ascii_case("arrowright") => Some("right"),
        _ => None,
    }
}

/// Splits `text` into parsed modifiers and the trimmed key token.
fn split_mods_and_key(text: &str) -> Option<(Mods, &str)> {
    let text = text.trim();
    let (mod_part, key) = if text == "+" {
        ("", "+")
    } else if let Some(rest) = text.strip_suffix("++") {
        (rest, "+")
    } else {
        match text.rsplit_once('+') {
            Some((mods, key)) => (mods, key),
            None => ("", text),
        }
    };
    let mut mods = Mods::NONE;
    if !mod_part.is_empty() {
        for name in mod_part.split('+') {
            mods = mods.with_name(name.trim())?;
        }
    }
    Some((mods, key.trim()))
}

/// A parsed stroke: `cmd+shift+]` is cmd and shift, key `]`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Stroke {
    pub mods: Mods,
    /// One character (ASCII letters lowercased) or a named key (`escape`, `pagedown`).
    pub key: String,
}

impl Stroke {
    /// Parses `ctrl+alt+shift+cmd+KEY` (any modifier order). The key may be `+` itself
    /// (`cmd++`). Returns None for an empty stroke, an unknown modifier, or a key that is
    /// neither one character nor a named key.
    pub fn parse(text: &str) -> Option<Stroke> {
        let (mods, key) = split_mods_and_key(text)?;
        if key.len() == 1
            && let Some(&b) = key.as_bytes().first()
        {
            return Some(Stroke { mods, key: String::from(b.to_ascii_lowercase() as char) });
        }
        let mut chars = key.chars();
        let key = match (chars.next(), chars.next()) {
            (Some(c), None) => c.to_lowercase().collect(),
            (Some(_), Some(_)) => named_key(key)?.to_owned(),
            (None, _) => return None,
        };
        Some(Stroke { mods, key })
    }

    /// Parses a stroke directly into an inline [`Candidate`] with zero heap allocation,
    /// matching [`Stroke::parse`] for every binding that can match a [`Candidate`].
    pub(crate) fn parse_candidate(text: &str) -> Option<Candidate> {
        let (mods, key) = split_mods_and_key(text)?;
        if key.len() == 1
            && let Some(&b) = key.as_bytes().first()
        {
            return Some(Candidate::from_ascii_byte(mods, b.to_ascii_lowercase()));
        }
        let mut chars = key.chars();
        match (chars.next(), chars.next()) {
            (Some(c), None) => {
                let mut buf = [0u8; CANDIDATE_KEY_MAX];
                let mut len = 0usize;
                let mut tmp = [0u8; 4];
                for lower in c.to_lowercase() {
                    let encoded = lower.encode_utf8(&mut tmp).as_bytes();
                    let end = len.checked_add(encoded.len())?;
                    let dst = buf.get_mut(len..end)?;
                    dst.copy_from_slice(encoded);
                    len = end;
                }
                Candidate::from_exact_bytes(mods, buf.get(..len)?)
            }
            (Some(_), Some(_)) => Candidate::from_exact_bytes(mods, named_key(key)?.as_bytes()),
            (None, _) => None,
        }
    }

    pub fn is_named(&self) -> bool {
        matches!(
            self.key.as_str(),
            "escape" | "enter" | "up" | "down" | "left" | "right" | "pageup" | "pagedown"
        )
    }
}
