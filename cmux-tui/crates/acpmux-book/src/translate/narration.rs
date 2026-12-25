//! Whether a short reply is progress narration that folds into the work around it, or a brief
//! answer that stays in sight. The daemon's copy of the page's `isWorkNarration` (turns.ts), made
//! the source (motion model step 9, "The daemon owns shape"): only recognizable short progress
//! notes ("Let me check the cache.") belong to the work; unknown prose can be a brief answer (Leo,
//! 2026-11-13). Every sentence is checked, so "Let me check. The cache is stale." keeps its finding.
//!
//! Word boundaries and case folding are ASCII, as in the page's regular expressions.

/// Actions a narration opens with after "let me", "I'll" or "I will".
const ACTIONS: &[&str] =
    &["check", "read", "look", "inspect", "search", "run", "test", "review", "verify", "wait"];
/// The same actions as the gerunds a narration opens with, maybe after "I'm" or "I am".
const GERUNDS: &[&str] = &[
    "checking",
    "reading",
    "looking",
    "inspecting",
    "searching",
    "running",
    "testing",
    "reviewing",
    "verifying",
    "waiting",
];
/// Words after the action that make the clause say something: "Running two tasks is faster".
const SAYING: &[&str] = &[
    "am",
    "is",
    "are",
    "was",
    "were",
    "has",
    "have",
    "had",
    "can",
    "could",
    "should",
    "would",
    "will",
    "because",
    "but",
    "however",
    "therefore",
    "mean",
    "means",
    "show",
    "shows",
    "reveal",
    "reveals",
    "than",
];
/// Words before which an "-ed" word is an adjective ("the failed jobs"), not a verb.
const ED_ADJECTIVE_AFTER: &[&str] = &[
    "the", "a", "an", "its", "this", "that", "these", "those", "each", "every", "all", "any", "my",
    "your", "our", "their", "some", "both", "for", "of", "in", "on", "from", "with", "to", "at",
    "by", "and", "or", "newly", "recently",
];
/// Verbs a gerund subject takes: "Checking the cache found no errors." reports a result.
const FINDING_VERBS: &[&str] = &[
    "found", "took", "made", "gave", "got", "came", "went", "ran", "saw", "left", "broke", "said",
    "told", "kept", "held", "brought", "knew", "lost", "won", "beat", "fell", "grew", "stood",
    "meant", "cost", "finds", "takes", "makes", "gives", "gets", "works", "fails", "passes",
    "helps", "saves", "costs", "beats", "wins", "needs", "breaks", "returns", "stays", "matches",
    "fixes", "causes", "leads", "keeps", "hides", "drops", "skips", "hangs", "crashes", "seems",
    "looks", "turns", "proves", "confirms",
];

#[inline]
fn is_word(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || byte == b'_'
}

#[inline]
fn any_eq(words: &[&str], word: &str) -> bool {
    !word.is_empty() && words.iter().any(|w| w.eq_ignore_ascii_case(word))
}

#[inline]
fn strip_prefix_ascii_ci<'a>(s: &'a str, prefix: &str) -> Option<&'a str> {
    let head = s.get(..prefix.len())?;
    head.eq_ignore_ascii_case(prefix).then(|| s.get(prefix.len()..).unwrap_or_default())
}

#[inline]
fn strip_suffix_ascii_ci<'a>(s: &'a str, suffix: &str) -> Option<&'a str> {
    let start = s.len().checked_sub(suffix.len())?;
    let tail = s.get(start..)?;
    tail.eq_ignore_ascii_case(suffix).then(|| s.get(..start).unwrap_or_default())
}

/// Whether trimmed reply `text` is work narration: one or two sentences, each a progress note.
pub(super) fn is_work_narration(text: &str) -> bool {
    let bytes = text.as_bytes();
    let mut sentence_start = 0usize;
    let mut count = 0usize;
    let mut idx = 0usize;
    while idx < bytes.len() {
        let Some(rest) = text.get(idx..) else { break };
        let Some(ch) = rest.chars().next() else { break };
        let ch_len = ch.len_utf8();
        let stop_end = if ch == '…' {
            Some(idx + ch_len)
        } else if ch == '.' && rest.starts_with("...") {
            let mut end = idx + 3;
            while bytes.get(end) == Some(&b'.') {
                end += 1;
            }
            Some(end)
        } else if matches!(ch, '.' | '!' | '?') {
            Some(idx + ch_len)
        } else {
            None
        };
        let Some(end) = stop_end else {
            idx += ch_len;
            continue;
        };
        let after = text.get(end..).unwrap_or_default();
        if after.chars().next().is_none_or(char::is_whitespace) {
            let part = text.get(sentence_start..idx).unwrap_or_default().trim();
            if !part.is_empty() {
                count += 1;
                if count > 2 || !is_note(part) {
                    return false;
                }
            }
            let ws_len = after.len() - after.trim_start().len();
            idx = end + ws_len;
            sentence_start = idx;
        } else {
            idx = end;
        }
    }
    let tail = text.get(sentence_start..).unwrap_or_default().trim();
    if !tail.is_empty() {
        count += 1;
        if count > 2 || !is_note(tail) {
            return false;
        }
    }
    count >= 1
}

fn is_note(note: &str) -> bool {
    if is_still_running(note) {
        return true;
    }
    let Some(action) = action_len(note) else {
        return false;
    };
    // An action prefix alone does not make a progress note: "Let me check; the cache is stale"
    // contains an answer. Ambiguous clauses stay visible.
    let Some(rest) = note.get(action..) else {
        return false;
    };
    !rest.contains([',', ';', ':', '|'])
        && !rest.split(|c: char| !(c.is_ascii() && is_word(c as u8))).any(|w| any_eq(SAYING, w))
        && !has_finite_verb(rest)
}

/// "Both checks are still running", "The jobs still pending".
fn is_still_running(note: &str) -> bool {
    let Some(after) = ["both ", "the ", "all "].iter().find_map(|p| strip_prefix_ascii_ci(note, p))
    else {
        return false;
    };
    ["still running", "still pending", "are running", "are pending"].iter().any(|end| {
        strip_suffix_ascii_ci(after, end).is_some_and(|middle| {
            middle.as_bytes().last().is_some_and(|b| !is_word(*b))
                && !middle.contains([',', ';', ':', '|'])
        })
    })
}

/// The byte length of the action a note opens with, if it opens with one.
fn action_len(note: &str) -> Option<usize> {
    let bytes = note.as_bytes();
    let bounded = |len: usize| bytes.get(len).is_none_or(|b| !is_word(*b));
    for lead in ["let me ", "i'll ", "i’ll ", "i will "] {
        if let Some(after) = strip_prefix_ascii_ci(note, lead) {
            for action in ACTIONS {
                let len = lead.len() + action.len();
                if strip_prefix_ascii_ci(after, action).is_some() && bounded(len) {
                    return Some(len);
                }
            }
        }
    }
    for lead in ["i'm ", "i’m ", "i am ", ""] {
        if let Some(after) = strip_prefix_ascii_ci(note, lead) {
            for gerund in GERUNDS {
                let len = lead.len() + gerund.len();
                if strip_prefix_ascii_ci(after, gerund).is_some() && bounded(len) {
                    return Some(len);
                }
            }
        }
    }
    None
}

fn clean_word<'a>(raw: &str, buf: &'a mut [u8; 64], spill: &'a mut String) -> &'a str {
    if raw.len() <= buf.len() {
        let mut n = 0usize;
        let mut fit = true;
        for c in raw.chars() {
            if c.is_alphabetic() || matches!(c, '\'' | '’' | '-') {
                let len = c.len_utf8();
                if let Some(dst) = buf.get_mut(n..n + len) {
                    c.encode_utf8(dst);
                    n += len;
                } else {
                    fit = false;
                    break;
                }
            }
        }
        if fit
            && let Some(slice) = buf.get(..n)
            && let Ok(s) = std::str::from_utf8(slice)
        {
            return s;
        }
    }
    spill.clear();
    for c in raw.chars() {
        if c.is_alphabetic() || matches!(c, '\'' | '’' | '-') {
            spill.push(c);
        }
    }
    spill.as_str()
}

/// Whether the words after an action hold a finite verb: the action was a gerund subject and the
/// sentence says what it found. The first word is the action's object, never a verb.
fn has_finite_verb(rest: &str) -> bool {
    let mut cur_buf = [0u8; 64];
    let mut cur_spill = String::new();
    let mut has_prev = false;
    let mut prev_is_ed_adj = false;

    for raw in rest.split_whitespace() {
        let word = clean_word(raw, &mut cur_buf, &mut cur_spill);
        if has_prev {
            let is_finding = any_eq(FINDING_VERBS, word)
                || (word.ends_with("ed")
                    && word.chars().count() >= 4
                    && word.chars().all(char::is_alphabetic)
                    && strip_suffix_ascii_ci(word, "eed").is_none()
                    && !prev_is_ed_adj);
            if is_finding {
                return true;
            }
        }
        prev_is_ed_adj = any_eq(ED_ADJECTIVE_AFTER, word);
        has_prev = true;
    }
    false
}

#[cfg(test)]
#[path = "narration_tests.rs"]
mod tests;
