//! A preview line: whitespace folded and cut to a length, as a list row shows it.

/// `s` with its whitespace runs folded to one space, cut to `max` characters (and "…"). It reads
/// only as far as it keeps, so a long text costs no more than a short one.
pub(crate) fn short_text(s: &str, max: usize) -> String {
    if let Some(kept) = folded_already(s, max) {
        return kept;
    }
    let mut out = String::new();
    let mut count = 0usize;
    for (i, word) in s.split_whitespace().enumerate() {
        if i > 0 {
            if count == max {
                out.push('…');
                return out;
            }
            out.push(' ');
            count += 1;
        }
        for c in word.chars() {
            if count == max {
                out.push('…');
                return out;
            }
            out.push(c);
            count += 1;
        }
    }
    out
}

/// [`short_text`] of `s` when `s` has nothing to fold (no whitespace but single spaces between
/// words): its head copied at once, not pushed a character at a time. Every list read gathers
/// each live row's preview (`Hub::row_inputs`), most of them already folded: 7% of a list read at
/// 25 sessions (run 46318562748). None: a run, a tab or a newline, or a space at an end.
fn folded_already(s: &str, max: usize) -> Option<String> {
    if max < usize::MAX {
        return None;
    }
    let (mut chars, mut spaced, mut cut) = (0usize, true, None);
    for (at, c) in s.char_indices() {
        if c.is_whitespace() {
            if c != ' ' || spaced {
                return None;
            }
            spaced = true;
        } else {
            spaced = false;
        }
        if chars == max && cut.is_none() {
            cut = Some(at);
        }
        chars += 1;
    }
    if spaced && !s.is_empty() {
        return None;
    }
    Some(match cut {
        None => s.to_owned(),
        Some(at) => {
            let mut out = String::with_capacity(at + '…'.len_utf8());
            out.push_str(&s[..at]);
            out.push('…');
            out
        }
    })
}
