//! One keystroke of a binding in keybindings.json syntax (`cmd+shift+p`,
//! `ctrl+k`, `f5`): modifiers joined by `+`, then one key token. The
//! normalized form puts modifiers in the order cmd, shift, opt, ctrl and
//! names keys like the app's parser (`Shortcut` in CmuxNextSettings), so
//! the app reads every stroke this module accepts.

/// Longest key or alias name in ASCII bytes (`"rightbracket"` / `"closebracket"`).
const MAX_NAMED_KEY_LEN: usize = 12;

/// Maps an already-lowercased ASCII key or alias token to its canonical key name.
#[inline]
fn lookup_lowered_named_key(lower: &str) -> Option<&'static str> {
    match lower {
        "left" | "arrowleft" | "leftarrow" => Some("left"),
        "right" | "arrowright" | "rightarrow" => Some("right"),
        "up" | "arrowup" | "uparrow" => Some("up"),
        "down" | "arrowdown" | "downarrow" => Some("down"),
        "tab" => Some("tab"),
        "return" | "enter" => Some("return"),
        "escape" | "esc" => Some("escape"),
        "delete" | "backspace" => Some("delete"),
        "space" | "spacebar" => Some("space"),
        "home" => Some("home"),
        "end" => Some("end"),
        "pageup" => Some("pageup"),
        "pagedown" => Some("pagedown"),
        "plus" | "equals" => Some("plus"),
        "comma" => Some("comma"),
        "period" | "dot" => Some("period"),
        "slash" => Some("slash"),
        "backslash" => Some("backslash"),
        "semicolon" => Some("semicolon"),
        "quote" | "apostrophe" => Some("quote"),
        "backtick" | "grave" => Some("backtick"),
        "minus" | "hyphen" => Some("minus"),
        "leftbracket" | "openbracket" => Some("leftbracket"),
        "rightbracket" | "closebracket" => Some("rightbracket"),
        _ => None,
    }
}

enum KeyName<'a> {
    AsciiByte(u8),
    Borrowed(&'a str),
    AsciiLower(&'a str),
    Owned(String),
}

impl KeyName<'_> {
    #[inline]
    fn len(&self) -> usize {
        match self {
            Self::Borrowed(s) | Self::AsciiLower(s) => s.len(),
            Self::AsciiByte(_) => 1,
            Self::Owned(s) => s.len(),
        }
    }

    #[inline]
    fn push_into(self, out: &mut String) {
        match self {
            Self::Borrowed(s) => out.push_str(s),
            Self::AsciiByte(b) => out.push(char::from(b)),
            Self::AsciiLower(s) => {
                for b in s.bytes() {
                    out.push(char::from(b.to_ascii_lowercase()));
                }
            }
            Self::Owned(s) => out.push_str(&s),
        }
    }
}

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
        match token {
            "cmd" | "CMD" | "Cmd" | "command" | "meta" | "⌘" => cmd = true,
            "shift" | "SHIFT" | "Shift" | "⇧" => shift = true,
            "opt" | "OPT" | "Opt" | "option" | "alt" | "ALT" | "Alt" | "⌥" => opt = true,
            "ctrl" | "CTRL" | "Ctrl" | "control" | "ctl" | "⌃" => ctrl = true,
            other if other.is_ascii() && other.len() <= 7 => {
                let mut lower = [0u8; 7];
                for (dst, &src) in lower.iter_mut().zip(other.as_bytes()) {
                    *dst = src.to_ascii_lowercase();
                }
                let slice = lower.get(..other.len()).unwrap_or_default();
                match std::str::from_utf8(slice).unwrap_or_default() {
                    "cmd" | "command" | "meta" => cmd = true,
                    "shift" => shift = true,
                    "opt" | "option" | "alt" => opt = true,
                    "ctrl" | "control" | "ctl" => ctrl = true,
                    _ => return None,
                }
            }
            _ => return None,
        }
    }
    let key = key_name(key)?;
    let mut cap = key.len();
    if cmd {
        cap = cap.saturating_add(4);
    }
    if shift {
        cap = cap.saturating_add(6);
    }
    if opt {
        cap = cap.saturating_add(4);
    }
    if ctrl {
        cap = cap.saturating_add(5);
    }
    let mut out = String::with_capacity(cap);
    for (on, name) in [(cmd, "cmd"), (shift, "shift"), (opt, "opt"), (ctrl, "ctrl")] {
        if on {
            out.push_str(name);
            out.push('+');
        }
    }
    key.push_into(&mut out);
    Some(out)
}

#[inline]
fn key_name(token: &str) -> Option<KeyName<'_>> {
    if token.is_ascii() {
        let bytes = token.as_bytes();
        if let &[single] = bytes {
            return Some(if single == b'+' {
                KeyName::Borrowed("plus")
            } else {
                KeyName::AsciiByte(single.to_ascii_lowercase())
            });
        }
        if let Some(digits) = token.strip_prefix(['f', 'F'])
            && let Ok(number) = digits.parse::<u8>()
            && (1..=20).contains(&number)
        {
            return Some(if bytes.first() == Some(&b'f') {
                KeyName::Borrowed(token)
            } else {
                KeyName::AsciiLower(token)
            });
        }
        if bytes.len() > MAX_NAMED_KEY_LEN {
            return None;
        }
        let mut lower = [0u8; MAX_NAMED_KEY_LEN];
        for (dst, &src) in lower.iter_mut().zip(bytes) {
            *dst = src.to_ascii_lowercase();
        }
        let slice = lower.get(..bytes.len())?;
        let lowered = std::str::from_utf8(slice).ok()?;
        return lookup_lowered_named_key(lowered).map(KeyName::Borrowed);
    }
    let lower = token.to_lowercase();
    if let Some(named) = lookup_lowered_named_key(&lower) {
        return Some(KeyName::Borrowed(named));
    }
    if let Some(number) = lower.strip_prefix('f').and_then(|digits| digits.parse::<u8>().ok())
        && (1..=20).contains(&number)
    {
        return Some(KeyName::Owned(lower));
    }
    (lower.chars().count() == 1).then_some(KeyName::Owned(lower))
}

/// Whether the stroke has Command or Control (only those start a binding).
pub fn has_command_or_control(stroke: &str) -> bool {
    stroke.split('+').any(|part| part == "cmd" || part == "ctrl") && stroke != "plus"
}
