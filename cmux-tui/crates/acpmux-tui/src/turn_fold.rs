//! What a finished turn's "Worked for" fold hides and what it leaves in sight, as the GUI chat's
//! fold decides it (`webviews/.../conversation/turns.ts`). Leo, 2026-11-24: "in terminals and guis
//! alike perhaps terminal simply needs to also have the fixes and enhancements".
//!
//! - cmux#42279, #42466: a reply the agent wrote between tool runs stays in sight when it is a
//!   takeaway, not narration. Only up to two short progress sentences ("Let me check the logs.",
//!   "Running the tests.") fold with the work; a finding, a question, a list or a link never does.
//! - cmux#44475: a turn that died on an error reads "Failed after", not "Worked for".
//! - cmux#41774, #41537: the final reply is the last reply with words in it, and calls, plans,
//!   thoughts and notes the harness sent after it fold with the work instead of trailing under it.

use std::borrow::Cow;

use acpmux::transcript::{Item, Transcript};

/// An error card a later turn has gone past (cmux#48464): once the chat went on and a later turn
/// answered, a failed turn's "ran into a problem" card no longer draws. The live turn has not
/// completed yet, so it supersedes nothing while it runs.
pub(crate) fn superseded_error(t: &Transcript, i: usize) -> bool {
    let prompt = |x: &Item| matches!(x, Item::User { queued: false, steer: false, .. });
    let mut at = i.saturating_add(1);
    while let Some(off) = t.items.get(at..).and_then(|rest| rest.iter().position(prompt)) {
        let start = at.saturating_add(off).saturating_add(1);
        let rest = t.items.get(start..).unwrap_or_default();
        let end = rest.iter().position(prompt).map_or(t.items.len(), |p| start.saturating_add(p));
        let live = end == t.items.len() && t.status == "running";
        let turn = t.items.get(start..end).unwrap_or_default();
        if !live
            && !turn.iter().any(|x| matches!(x, Item::Error { .. }))
            && turn.iter().any(|x| matches!(x, Item::Assistant { text } if !text.trim().is_empty()))
        {
            return true;
        }
        at = end;
    }
    false
}

/// A reply this long stays in sight (`SHORT_NOTE_CHARS`).
const SHORT_NOTE_CHARS: usize = 160;
/// A reply over this many lines stays in sight (`TAKEAWAY_LINES`).
const TAKEAWAY_LINES: usize = 3;

/// A reply that reads as a takeaway, not narration of the work (`isTakeaway`).
pub(crate) fn is_takeaway(text: &str) -> bool {
    let text = text.trim();
    if text.is_empty() {
        return false;
    }
    let too_long = if text.is_ascii() {
        text.len() > SHORT_NOTE_CHARS
    } else {
        text.chars().count() > SHORT_NOTE_CHARS
    };
    if too_long {
        return true;
    }
    let mut line_count = 0_usize;
    let mut second_line_blank = false;
    for line in text.split('\n') {
        line_count = line_count.saturating_add(1);
        if line_count > TAKEAWAY_LINES {
            return true;
        }
        if line_count == 2 && line.trim().is_empty() {
            second_line_blank = true;
        }
        if is_list_line(line) {
            return true;
        }
    }
    // `\n\s*\n`: a second paragraph (with <= 3 lines, only line 2 can be an inner blank line).
    if line_count == 3 && second_line_blank {
        return true;
    }
    if text.contains('?')
        || text.contains("```")
        || text.contains("~~~")
        || text.contains("](")
        || text.contains("http://")
        || text.contains("https://")
    {
        return true;
    }
    !is_work_narration(text)
}

/// `^\s*(?:[-*+]|\d+[.)])\s`: a list item.
fn is_list_line(line: &str) -> bool {
    let l = line.trim_start();
    let rest = if let Some(r) = l.strip_prefix(['-', '*', '+']) {
        r
    } else {
        let digits = l.bytes().take_while(u8::is_ascii_digit).count();
        if digits == 0 {
            return false;
        }
        match l.get(digits..).and_then(|r| r.strip_prefix(['.', ')'])) {
            Some(r) => r,
            None => return false,
        }
    };
    rest.starts_with(char::is_whitespace)
}

/// Visits each non-empty sentence slice in `text` (where `…` has already been normalized to `.`).
/// Returns `false` if `visit` stops early.
fn visit_sentences(text: &str, mut visit: impl FnMut(&str) -> bool) -> bool {
    let bytes = text.as_bytes();
    let mut seg_start = 0_usize;
    let mut i = 0_usize;
    while i < bytes.len() {
        let Some(&b) = bytes.get(i) else { break };
        if matches!(b, b'.' | b'!' | b'?') {
            // An ellipsis ("...") is one stop.
            let mut j = i;
            while b == b'.' && bytes.get(j.saturating_add(1)) == Some(&b'.') {
                j = j.saturating_add(1);
            }
            let after_stop = j.saturating_add(1);
            let next_char = text.get(after_stop..).and_then(|r| r.chars().next());
            if next_char.is_none_or(char::is_whitespace) {
                let seg = text.get(seg_start..i).unwrap_or_default();
                if !seg.trim().is_empty() && !visit(seg) {
                    return false;
                }
                let mut skip = after_stop;
                while let Some(ws) = text.get(skip..).and_then(|r| r.chars().next()) {
                    if !ws.is_whitespace() {
                        break;
                    }
                    skip = skip.saturating_add(ws.len_utf8());
                }
                seg_start = skip;
                i = skip;
                continue;
            }
            i = after_stop;
            continue;
        }
        i = i.saturating_add(1);
    }
    let tail = text.get(seg_start..).unwrap_or_default();
    if !tail.trim().is_empty() && !visit(tail) {
        return false;
    }
    true
}

/// Sentences split at `.`, `!` or `?` followed by space or the end; an ellipsis counts as a stop.
#[cfg(test)]
fn sentences(text: &str) -> Vec<String> {
    let normalized: Cow<'_, str> = if text.contains('…') {
        Cow::Owned(text.replace('…', "."))
    } else {
        Cow::Borrowed(text)
    };
    let mut out = Vec::new();
    visit_sentences(&normalized, |seg| {
        out.push(seg.to_owned());
        true
    });
    out
}

const ACTIONS: &[&str] =
    &["check", "read", "look", "inspect", "search", "run", "test", "review", "verify", "wait"];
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

/// Words after the action that make the sentence say something (an answer, not narration).
fn is_clause_word(word: &str) -> bool {
    matches!(
        word,
        "am" | "is"
            | "are"
            | "was"
            | "were"
            | "has"
            | "have"
            | "had"
            | "can"
            | "could"
            | "should"
            | "would"
            | "will"
            | "because"
            | "but"
            | "however"
            | "therefore"
            | "mean"
            | "means"
            | "show"
            | "shows"
            | "reveal"
            | "reveals"
            | "than"
    )
}

/// Words before which an "-ed" word is an adjective ("the failed jobs"), not a verb.
fn is_ed_adjective_after(word: &str) -> bool {
    matches!(
        word,
        "the"
            | "a"
            | "an"
            | "its"
            | "this"
            | "that"
            | "these"
            | "those"
            | "each"
            | "every"
            | "all"
            | "any"
            | "my"
            | "your"
            | "our"
            | "their"
            | "some"
            | "both"
            | "for"
            | "of"
            | "in"
            | "on"
            | "from"
            | "with"
            | "to"
            | "at"
            | "by"
            | "and"
            | "or"
            | "newly"
            | "recently"
    )
}

/// Verbs a gerund subject takes: "Checking the cache found no errors." reports a result.
fn is_finding_verb(word: &str) -> bool {
    matches!(
        word,
        "found"
            | "took"
            | "made"
            | "gave"
            | "got"
            | "came"
            | "went"
            | "ran"
            | "saw"
            | "left"
            | "broke"
            | "said"
            | "told"
            | "kept"
            | "held"
            | "brought"
            | "knew"
            | "lost"
            | "won"
            | "beat"
            | "fell"
            | "grew"
            | "stood"
            | "meant"
            | "cost"
            | "finds"
            | "takes"
            | "makes"
            | "gives"
            | "gets"
            | "works"
            | "fails"
            | "passes"
            | "helps"
            | "saves"
            | "costs"
            | "beats"
            | "wins"
            | "needs"
            | "breaks"
            | "returns"
            | "stays"
            | "matches"
            | "fixes"
            | "causes"
            | "leads"
            | "keeps"
            | "hides"
            | "drops"
            | "skips"
            | "hangs"
            | "crashes"
            | "seems"
            | "looks"
            | "turns"
            | "proves"
            | "confirms"
    )
}

/// The action that opens a narration sentence, as its byte length, or None.
fn action_len(lower: &str) -> Option<usize> {
    let word_end = |s: &str, at: usize| {
        s.get(at..).and_then(|r| r.chars().next()).is_none_or(|c| !c.is_alphanumeric())
    };
    for lead in ["let me ", "i'll ", "i’ll ", "i will "] {
        if let Some(rest) = lower.strip_prefix(lead) {
            for a in ACTIONS {
                if rest.starts_with(a) && word_end(rest, a.len()) {
                    return Some(lead.len().saturating_add(a.len()));
                }
            }
        }
    }
    for lead in ["i'm ", "i’m ", "i am ", ""] {
        if let Some(rest) = lower.strip_prefix(lead) {
            for g in GERUNDS {
                if rest.starts_with(g) && word_end(rest, g.len()) {
                    return Some(lead.len().saturating_add(g.len()));
                }
            }
        }
    }
    None
}

/// "Both … still running": a progress note about background work.
fn is_still_running(lower: &str) -> bool {
    let Some(rest) = ["both ", "the ", "all "].iter().find_map(|p| lower.strip_prefix(p)) else {
        return false;
    };
    ["still running", "still pending", "are running", "are pending"].iter().any(|tail| {
        rest.strip_suffix(tail).is_some_and(|mid| {
            !mid.trim().is_empty() && mid.ends_with(' ') && !mid.contains([',', ';', ':', '|'])
        })
    })
}

/// Single-pass check of `rest` (already lowercased) for any clause word or finite verb.
fn rest_is_plain_narration(rest: &str) -> bool {
    if rest.bytes().any(|b| matches!(b, b',' | b';' | b':' | b'|')) {
        return false;
    }
    let mut stack = [0_u8; 64];
    let mut heap = String::new();
    let mut prev_was_ed_adj = false;
    for (at, raw) in rest.split_whitespace().enumerate() {
        let word: &str = if raw.is_ascii() && raw.len() <= stack.len() {
            let mut n = 0_usize;
            for &b in raw.as_bytes() {
                if b.is_ascii_alphabetic() || matches!(b, b'\'' | b'-') {
                    if let Some(slot) = stack.get_mut(n) {
                        *slot = b;
                    }
                    n = n.saturating_add(1);
                }
            }
            std::str::from_utf8(stack.get(..n).unwrap_or_default()).unwrap_or_default()
        } else {
            heap.clear();
            for c in raw.chars() {
                if c.is_alphabetic() || matches!(c, '\'' | '’' | '-') {
                    heap.push(c);
                }
            }
            heap.as_str()
        };
        if is_clause_word(word) {
            return false;
        }
        if at > 0 {
            if is_finding_verb(word) {
                return false;
            }
            let is_ed_verb = if word.is_ascii() {
                word.len() >= 4
                    && word.bytes().all(|b| b.is_ascii_alphabetic())
                    && word.ends_with("ed")
                    && !word.ends_with("eed")
            } else {
                word.chars().count() >= 4
                    && word.chars().all(char::is_alphabetic)
                    && word.ends_with("ed")
                    && !word.ends_with("eed")
            };
            if is_ed_verb && !prev_was_ed_adj {
                return false;
            }
        }
        prev_was_ed_adj = is_ed_adjective_after(word);
    }
    true
}

fn is_narration_sentence(part: &str) -> bool {
    let note = part.trim();
    let mut stack = [0_u8; 256];
    let owned;
    let lower: &str = if note.is_ascii() && note.len() <= stack.len() {
        for (dst, &b) in stack.iter_mut().zip(note.as_bytes()) {
            *dst = b.to_ascii_lowercase();
        }
        std::str::from_utf8(stack.get(..note.len()).unwrap_or_default()).unwrap_or_default()
    } else {
        owned = note.to_lowercase();
        owned.as_str()
    };
    if is_still_running(lower) {
        return true;
    }
    let Some(len) = action_len(lower) else { return false };
    let Some(rest) = lower.get(len..) else { return false };
    rest_is_plain_narration(rest)
}

/// Only recognizable short progress narration belongs to the work (`isWorkNarration`).
fn is_work_narration(text: &str) -> bool {
    let normalized: Cow<'_, str> = if text.contains('…') {
        Cow::Owned(text.replace('…', "."))
    } else {
        Cow::Borrowed(text)
    };
    let mut count = 0_usize;
    let ok = visit_sentences(&normalized, |part| {
        count = count.saturating_add(1);
        count <= 2 && is_narration_sentence(part)
    });
    ok && count > 0
}

#[cfg(test)]
#[path = "turn_fold_tests.rs"]
mod tests;
