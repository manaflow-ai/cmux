//! Key combos: `"cmd+shift+t"`, `"Return"`, `"ctrl+alt+Delete"`. One
//! portable vocabulary; each desktop maps [`Key`] to its own codes.

use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize, PartialOrd, Ord)]
#[serde(rename_all = "snake_case")]
pub enum Modifier {
    Shift,
    Control,
    /// Option on macOS, Alt elsewhere.
    Alt,
    /// Command on macOS, the Windows key / Super elsewhere.
    Meta,
    Fn,
}

impl Modifier {
    fn parse(token: &str) -> Option<Self> {
        if token.eq_ignore_ascii_case("shift") {
            return Some(Modifier::Shift);
        }
        if token.eq_ignore_ascii_case("ctrl") || token.eq_ignore_ascii_case("control") {
            return Some(Modifier::Control);
        }
        if token.eq_ignore_ascii_case("alt")
            || token.eq_ignore_ascii_case("option")
            || token.eq_ignore_ascii_case("opt")
        {
            return Some(Modifier::Alt);
        }
        if token.eq_ignore_ascii_case("cmd")
            || token.eq_ignore_ascii_case("command")
            || token.eq_ignore_ascii_case("meta")
            || token.eq_ignore_ascii_case("super")
            || token.eq_ignore_ascii_case("win")
            || token.eq_ignore_ascii_case("windows")
        {
            return Some(Modifier::Meta);
        }
        if token.eq_ignore_ascii_case("fn") {
            return Some(Modifier::Fn);
        }
        None
    }
}

/// A named non-character key, or one character.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Key {
    Char(char),
    Return,
    Tab,
    Space,
    Backspace,
    Delete,
    Escape,
    Left,
    Right,
    Up,
    Down,
    Home,
    End,
    PageUp,
    PageDown,
    F(u8),
}

impl Key {
    fn parse(token: &str) -> Option<Self> {
        if token.eq_ignore_ascii_case("return") || token.eq_ignore_ascii_case("enter") {
            return Some(Key::Return);
        }
        if token.eq_ignore_ascii_case("tab") {
            return Some(Key::Tab);
        }
        if token.eq_ignore_ascii_case("space") {
            return Some(Key::Space);
        }
        if token.eq_ignore_ascii_case("backspace") {
            return Some(Key::Backspace);
        }
        if token.eq_ignore_ascii_case("delete")
            || token.eq_ignore_ascii_case("del")
            || token.eq_ignore_ascii_case("forwarddelete")
        {
            return Some(Key::Delete);
        }
        if token.eq_ignore_ascii_case("escape") || token.eq_ignore_ascii_case("esc") {
            return Some(Key::Escape);
        }
        if token.eq_ignore_ascii_case("left") || token.eq_ignore_ascii_case("arrowleft") {
            return Some(Key::Left);
        }
        if token.eq_ignore_ascii_case("right") || token.eq_ignore_ascii_case("arrowright") {
            return Some(Key::Right);
        }
        if token.eq_ignore_ascii_case("up") || token.eq_ignore_ascii_case("arrowup") {
            return Some(Key::Up);
        }
        if token.eq_ignore_ascii_case("down") || token.eq_ignore_ascii_case("arrowdown") {
            return Some(Key::Down);
        }
        if token.eq_ignore_ascii_case("home") {
            return Some(Key::Home);
        }
        if token.eq_ignore_ascii_case("end") {
            return Some(Key::End);
        }
        if token.eq_ignore_ascii_case("pageup") {
            return Some(Key::PageUp);
        }
        if token.eq_ignore_ascii_case("pagedown") {
            return Some(Key::PageDown);
        }
        if token.eq_ignore_ascii_case("plus") {
            return Some(Key::Char('+'));
        }
        if let Some(rest) = token.strip_prefix(['f', 'F'])
            && let Ok(n) = rest.parse::<u8>()
            && (1..=24).contains(&n)
        {
            return Some(Key::F(n));
        }
        let mut chars = token.chars();
        let c = chars.next()?;
        if chars.next().is_some() {
            return None;
        }
        Some(Key::Char(c))
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeyCombo {
    pub modifiers: Vec<Modifier>,
    pub key: Key,
}

fn parse_modifier_iter<'a>(tokens: impl Iterator<Item = &'a str>) -> Result<Vec<Modifier>, String> {
    let mut out = Vec::new();
    for token in tokens {
        let m = Modifier::parse(token).ok_or_else(|| format!("unknown modifier {token:?}"))?;
        if !out.contains(&m) {
            out.push(m);
        }
    }
    out.sort();
    Ok(out)
}

impl KeyCombo {
    /// Parses `"cmd+shift+t"`. A lone `"+"` is the plus key.
    pub fn parse(text: &str) -> Result<Self, String> {
        let text = text.trim();
        if text.is_empty() {
            return Err("empty key combo".into());
        }
        if text == "+" {
            return Ok(Self { modifiers: vec![], key: Key::Char('+') });
        }
        // "cmd++" is Command and the plus key.
        if let Some(head) = text.strip_suffix("++") {
            let modifiers = parse_modifier_iter(head.split('+').map(str::trim))
                .map_err(|e| format!("{e} in {text:?}"))?;
            return Ok(Self { modifiers, key: Key::Char('+') });
        }
        let (modifiers, last) = match text.rsplit_once('+') {
            Some((mods, last)) => (
                parse_modifier_iter(mods.split('+').map(str::trim))
                    .map_err(|e| format!("{e} in {text:?}"))?,
                last.trim(),
            ),
            None => (Vec::new(), text),
        };
        let key = Key::parse(last).ok_or_else(|| format!("unknown key {last:?} in {text:?}"))?;
        Ok(Self { modifiers, key })
    }

    pub fn parse_modifiers(list: &[String]) -> Result<Vec<Modifier>, String> {
        parse_modifier_iter(list.iter().map(String::as_str))
    }
}

#[cfg(test)]
#[path = "keys_tests.rs"]
mod tests;
