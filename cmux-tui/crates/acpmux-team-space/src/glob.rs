//! The small glob a person's areas are written in: `*` matches within one path segment, `**`
//! matches across segments, `?` matches one character. `dir/**` also matches `dir` itself.
//! Matching is case-insensitive, so `label:Forum` and `label:forum` are one area.

/// Whether `text` matches `pattern`.
pub fn matches(pattern: &str, text: &str) -> bool {
    if pattern.is_ascii() && text.is_ascii() {
        return matches_ascii(pattern.as_bytes(), text.as_bytes());
    }
    let pattern: Vec<char> = pattern.to_lowercase().chars().collect();
    let text: Vec<char> = text.to_lowercase().chars().collect();
    if let Some(prefix) = pattern.strip_suffix(&['/', '*', '*'])
        && prefix == text.as_slice()
    {
        return true;
    }
    matches_at(&pattern, &text)
}

fn matches_ascii(pattern: &[u8], text: &[u8]) -> bool {
    if let Some(prefix) = pattern.strip_suffix(b"/**")
        && prefix.eq_ignore_ascii_case(text)
    {
        return true;
    }
    // Iterative with one backtrack point per star kind keeps this linear-ish on long tokens.
    let (mut p, mut t) = (0usize, 0usize);
    let mut star: Option<(usize, usize, bool)> = None;
    while let Some(&tc) = text.get(t) {
        if pattern.get(p) == Some(&b'*') {
            let double = pattern.get(p.saturating_add(1)) == Some(&b'*');
            p = p.saturating_add(if double { 2 } else { 1 });
            star = Some((p, t, double));
            continue;
        }
        if let Some(&pc) = pattern.get(p)
            && (pc == b'?' || pc.eq_ignore_ascii_case(&tc))
        {
            p = p.saturating_add(1);
            t = t.saturating_add(1);
            continue;
        }
        match star {
            // A single star never swallows a '/'.
            Some((sp, st, double)) if double || text.get(st) != Some(&b'/') => {
                star = Some((sp, st.saturating_add(1), double));
                p = sp;
                t = st.saturating_add(1);
            }
            _ => return false,
        }
    }
    pattern.get(p..).is_some_and(|rest| rest.iter().all(|&b| b == b'*'))
}

fn matches_at(pattern: &[char], text: &[char]) -> bool {
    // Iterative with one backtrack point per star kind keeps this linear-ish on long tokens.
    let (mut p, mut t) = (0, 0);
    let mut star: Option<(usize, usize, bool)> = None;
    while t < text.len() {
        if pattern.get(p) == Some(&'*') {
            let double = pattern.get(p.saturating_add(1)) == Some(&'*');
            p = p.saturating_add(if double { 2 } else { 1 });
            star = Some((p, t, double));
            continue;
        }
        if let Some(c) = pattern.get(p)
            && (*c == '?' || text.get(t) == Some(c))
        {
            p = p.saturating_add(1);
            t = t.saturating_add(1);
            continue;
        }
        match star {
            // A single star never swallows a '/'.
            Some((sp, st, double)) if double || text.get(st) != Some(&'/') => {
                star = Some((sp, st.saturating_add(1), double));
                p = sp;
                t = st.saturating_add(1);
            }
            _ => return false,
        }
    }
    pattern.get(p..).is_some_and(|rest| rest.iter().all(|c| *c == '*'))
}

#[cfg(test)]
#[path = "glob_tests.rs"]
mod tests;
