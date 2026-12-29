//! One keystroke of a binding in keybindings.json syntax (`cmd+shift+p`,
//! `ctrl+k`, `f5`): modifiers joined by `+`, then one key token. The
//! normalized form puts modifiers in the order cmd, shift, opt, ctrl and
//! names keys like the app's parser (`Shortcut` in CmuxNextSettings), so
//! the app reads every stroke this module accepts.

/// Longest key or alias name in ASCII bytes (`"rightbracket"` / `"closebracket"`).
const MAX_NAMED_KEY_LEN: usize = 12;

/// Maps an already-lowercased ASCII key or alias token to its canonical key name.
#[inline]
fn lookup_lowered_named_key(lower: &[u8]) -> Option<&'static str> {
    match lower {
        b"left" | b"arrowleft" | b"leftarrow" => Some("left"),
        b"right" | b"arrowright" | b"rightarrow" => Some("right"),
        b"up" | b"arrowup" | b"uparrow" => Some("up"),
        b"down" | b"arrowdown" | b"downarrow" => Some("down"),
        b"tab" => Some("tab"),
        b"return" | b"enter" => Some("return"),
        b"escape" | b"esc" => Some("escape"),
        b"delete" | b"backspace" => Some("delete"),
        b"space" | b"spacebar" => Some("space"),
        b"home" => Some("home"),
        b"end" => Some("end"),
        b"pageup" => Some("pageup"),
        b"pagedown" => Some("pagedown"),
        b"plus" | b"equals" => Some("plus"),
        b"comma" => Some("comma"),
        b"period" | b"dot" => Some("period"),
        b"slash" => Some("slash"),
        b"backslash" => Some("backslash"),
        b"semicolon" => Some("semicolon"),
        b"quote" | b"apostrophe" => Some("quote"),
        b"backtick" | b"grave" => Some("backtick"),
        b"minus" | b"hyphen" => Some("minus"),
        b"leftbracket" | b"openbracket" => Some("leftbracket"),
        b"rightbracket" | b"closebracket" => Some("rightbracket"),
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
                match lower.get(..other.len()).unwrap_or_default() {
                    b"cmd" | b"command" | b"meta" => cmd = true,
                    b"shift" => shift = true,
                    b"opt" | b"option" | b"alt" => opt = true,
                    b"ctrl" | b"control" | b"ctl" => ctrl = true,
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
        if bytes.len() <= 3
            && let Some(digits) = token.strip_prefix(['f', 'F'])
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
        return lookup_lowered_named_key(slice).map(KeyName::Borrowed);
    }
    let lower = token.to_lowercase();
    if let Some(named) = lookup_lowered_named_key(lower.as_bytes()) {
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
