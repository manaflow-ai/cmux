//! Text from the hub or a viewer, made safe to print to a terminal or the journal.

/// Bidi formatting characters: they reorder what a terminal shows (U+202E turns a name
/// around) though `char::is_control` does not count them.
pub fn is_bidi_control(c: char) -> bool {
    matches!(
        c,
        '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'
    )
}

#[inline]
fn is_printable_ascii(b: u8) -> bool {
    (0x20..=0x7e).contains(&b)
}

/// Text from the hub or a viewer, safe to print to a terminal or the journal: C0 and C1
/// controls, whole ANSI escape sequences (CSI, OSC and the like) and bidi controls removed.
pub fn printable(text: &str) -> String {
    let bytes = text.as_bytes();
    if bytes.iter().all(|&b| is_printable_ascii(b)) {
        return text.to_owned();
    }
    let mut out = String::with_capacity(text.len());
    let mut pos = 0usize;
    while pos < bytes.len() {
        let start = pos;
        while bytes.get(pos).is_some_and(|&b| is_printable_ascii(b)) {
            pos = pos.saturating_add(1);
        }
        if pos > start
            && let Some(run) = text.get(start..pos)
        {
            out.push_str(run);
        }
        let Some(rest) = text.get(pos..) else { break };
        let mut chars = rest.chars();
        let Some(c) = chars.next() else { break };
        match c {
            '\u{1b}' => match chars.next() {
                // CSI: parameters and intermediates, then one final character in @..~.
                Some('[') => {
                    for ch in chars.by_ref() {
                        if ('@'..='~').contains(&ch) {
                            break;
                        }
                    }
                }
                // OSC, DCS, SOS, PM, APC: a string ended by BEL or ESC \.
                Some(']' | 'P' | 'X' | '^' | '_') => {
                    while let Some(ch) = chars.next() {
                        if ch == '\u{7}' {
                            break;
                        }
                        if ch == '\u{1b}' {
                            if chars.as_str().starts_with('\\') {
                                chars.next();
                            }
                            break;
                        }
                    }
                }
                // A two-character escape (ESC c, ESC 7, ...).
                _ => {}
            },
            c if c.is_control() || is_bidi_control(c) => {}
            c => out.push(c),
        }
        let consumed = rest.len().saturating_sub(chars.as_str().len());
        if consumed == 0 {
            break;
        }
        pos = pos.saturating_add(consumed);
    }
    out
}

#[cfg(test)]
#[path = "text_tests.rs"]
mod tests;
