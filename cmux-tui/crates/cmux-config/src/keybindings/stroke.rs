//! One keystroke of a binding in keybindings.json syntax (`cmd+shift+p`,
//! `ctrl+k`, `f5`): modifiers joined by `+`, then one key token. The
//! normalized form puts modifiers in the order cmd, shift, opt, ctrl and
//! names keys like the app's parser (`Shortcut` in CmuxNextSettings), so
//! the app reads every stroke this module accepts.

/// Key names the app understands besides one character and `f1`..`f20`.
const NAMED_KEYS: &[&str] = &[
    "left",
    "right",
    "up",
    "down",
    "tab",
    "return",
    "escape",
    "delete",
    "space",
    "home",
    "end",
    "pageup",
    "pagedown",
    "plus",
    "comma",
    "period",
    "slash",
    "backslash",
    "semicolon",
    "quote",
    "backtick",
    "minus",
    "leftbracket",
    "rightbracket",
];

/// Aliases of key names, mapped to the name in [`NAMED_KEYS`].
const KEY_ALIASES: &[(&str, &str)] = &[
    ("arrowleft", "left"),
    ("leftarrow", "left"),
    ("arrowright", "right"),
    ("rightarrow", "right"),
    ("arrowup", "up"),
    ("uparrow", "up"),
    ("arrowdown", "down"),
    ("downarrow", "down"),
    ("enter", "return"),
    ("esc", "escape"),
    ("backspace", "delete"),
    ("spacebar", "space"),
    ("dot", "period"),
    ("apostrophe", "quote"),
    ("grave", "backtick"),
    ("hyphen", "minus"),
    ("equals", "plus"),
    ("openbracket", "leftbracket"),
    ("closebracket", "rightbracket"),
];

use std::borrow::Cow;

/// `text` in normal form, or `None` when it is not one stroke.
pub fn normalize(text: &str) -> Option<String> {
    let text = text.trim();
    // `cmd++` is the plus key.
    let (modifiers_text, key) = match text.strip_suffix("++") {
        Some(head) => (head, "+"),
        None => match text.rsplit_once('+') {
            Some((head, key)) => (head, key),
            None => ("", text),
        },
    };
    let (mut cmd, mut shift, mut opt, mut ctrl) = (false, false, false, false);
    for token in modifiers_text.split('+').filter(|token| !token.is_empty()) {
        if token.eq_ignore_ascii_case("cmd")
            || token.eq_ignore_ascii_case("command")
            || token.eq_ignore_ascii_case("meta")
            || token == "⌘"
        {
            cmd = true;
        } else if token.eq_ignore_ascii_case("shift") || token == "⇧" {
            shift = true;
        } else if token.eq_ignore_ascii_case("opt")
            || token.eq_ignore_ascii_case("option")
            || token.eq_ignore_ascii_case("alt")
            || token == "⌥"
        {
            opt = true;
        } else if token.eq_ignore_ascii_case("ctrl")
            || token.eq_ignore_ascii_case("control")
            || token.eq_ignore_ascii_case("ctl")
            || token == "⌃"
        {
            ctrl = true;
        } else {
            return None;
        }
    }
    let key = key_name(key)?;
    let mut cap = key.len();
    if cmd {
        cap += 4;
    }
    if shift {
        cap += 6;
    }
    if opt {
        cap += 4;
    }
    if ctrl {
        cap += 5;
    }
    let mut out = String::with_capacity(cap);
    for (on, name) in [(cmd, "cmd"), (shift, "shift"), (opt, "opt"), (ctrl, "ctrl")] {
        if on {
            out.push_str(name);
            out.push('+');
        }
    }
    out.push_str(&key);
    Some(out)
}

fn key_name(token: &str) -> Option<Cow<'_, str>> {
    if token == "+" {
        return Some(Cow::Borrowed("plus"));
    }
    if token.is_ascii() {
        if let Some(&named) = NAMED_KEYS.iter().find(|&&k| k.eq_ignore_ascii_case(token)) {
            return Some(Cow::Borrowed(named));
        }
        if let Some(&(_, name)) =
            KEY_ALIASES.iter().find(|&&(alias, _)| alias.eq_ignore_ascii_case(token))
        {
            return Some(Cow::Borrowed(name));
        }
        if let Some(digits) = token.strip_prefix(['f', 'F'])
            && let Ok(number) = digits.parse::<u8>()
            && (1..=20).contains(&number)
        {
            return if token.starts_with('f') {
                Some(Cow::Borrowed(token))
            } else {
                Some(Cow::Owned(token.to_ascii_lowercase()))
            };
        }
        if token.len() == 1 {
            return if token.bytes().all(|b| !b.is_ascii_uppercase()) {
                Some(Cow::Borrowed(token))
            } else {
                Some(Cow::Owned(token.to_ascii_lowercase()))
            };
        }
        return None;
    }
    let lower = token.to_lowercase();
    if NAMED_KEYS.contains(&lower.as_str()) {
        return Some(Cow::Owned(lower));
    }
    if let Some((_, name)) = KEY_ALIASES.iter().find(|(alias, _)| *alias == lower) {
        return Some(Cow::Borrowed(name));
    }
    if let Some(number) = lower.strip_prefix('f').and_then(|digits| digits.parse::<u8>().ok())
        && (1..=20).contains(&number)
    {
        return Some(Cow::Owned(lower));
    }
    (lower.chars().count() == 1).then_some(Cow::Owned(lower))
}

/// Whether the stroke has Command or Control (only those start a binding).
pub fn has_command_or_control(stroke: &str) -> bool {
    stroke.split('+').any(|part| part == "cmd" || part == "ctrl") && stroke != "plus"
}
