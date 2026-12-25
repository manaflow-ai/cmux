use std::borrow::Cow;
use std::sync::LazyLock;

use regex::Regex;

/// The narration patterns, compiled once. A pattern that fails to compile leaves this `None`, and
/// every reply then draws as a normal answer instead of crashing the viewport.
struct Narration {
    all_pending: Regex,
    action: Regex,
    clause: Regex,
    ed_adjective_after: Regex,
    finding_verbs: Regex,
    eed: Regex,
}

static NARRATION: LazyLock<Option<Narration>> = LazyLock::new(|| {
    Some(Narration {
        all_pending: Regex::new(
            r"(?i)^(?:both|the|all) [^,;:|]+\b(?:still running|still pending|are running|are pending)$",
        )
        .ok()?,
        action: Regex::new(
            r"(?i)^(?:(?:let me|i['’]ll|i will) (?:check|read|look|inspect|search|run|test|review|verify|wait)|(?:i['’]m |i am )?(?:checking|reading|looking|inspecting|searching|running|testing|reviewing|verifying|waiting))\b",
        )
        .ok()?,
        clause: Regex::new(
            r"(?i)[,;:|]|\b(?:am|is|are|was|were|has|have|had|can|could|should|would|will|because|but|however|therefore|means?|shows?|reveals?|than)\b",
        )
        .ok()?,
        ed_adjective_after: Regex::new(
            r"(?i)^(?:the|a|an|its|this|that|these|those|each|every|all|any|my|your|our|their|some|both|for|of|in|on|from|with|to|at|by|and|or|newly|recently)$",
        )
        .ok()?,
        finding_verbs: Regex::new(
            r"(?i)^(?:found|took|made|gave|got|came|went|ran|saw|left|broke|said|told|kept|held|brought|knew|lost|won|beat|fell|grew|stood|meant|cost|finds|takes|makes|gives|gets|works|fails|passes|helps|saves|costs|beats|wins|needs|breaks|returns|stays|matches|fixes|causes|leads|keeps|hides|drops|skips|hangs|crashes|seems|looks|turns|proves|confirms)$",
        )
        .ok()?,
        eed: Regex::new(
            r"(?i)(?:eed|need)$",
        )
        .ok()?,
    })
});

/// Whether a reply is only short progress narration ("Let me check the logs."), which draws quiet.
/// The port of webviews turns.ts `isWorkNarration` (Leo, 2026-11-13: unknown prose can be a brief
/// answer, so every sentence must be a recognizable action with no finding in it).
pub fn is_work_narration(text: &str) -> bool {
    let text = text.trim();
    if text.is_empty() {
        return false;
    }
    if text.is_ascii() {
        return is_work_narration_ascii(text);
    }
    is_work_narration_unicode(text)
}

#[inline]
fn could_start_narration_ascii(b: u8) -> bool {
    matches!(
        b.to_ascii_lowercase(),
        b'b' | b't' | b'a' | b'l' | b'i' | b'c' | b'r' | b's' | b'v' | b'w'
    )
}

fn is_work_narration_ascii(text: &str) -> bool {
    // Every valid narration sentence starts with one of the 10 action/pending leading letters
    // (after trimming leading punctuation like "." / "!").
    let first = text.as_bytes().first().copied().unwrap_or(0);
    if !matches!(first, b'.' | b'!' | b'?') && !could_start_narration_ascii(first) {
        return false;
    }
    let normalized = normalize_ellipsis_ascii(text);
    let bytes = normalized.as_bytes();
    let mut sentences = [""; 2];
    let mut count = 0usize;
    let mut seg_start = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        let Some(&b) = bytes.get(i) else { break };
        if matches!(b, b'.' | b'!' | b'?') {
            let next_idx = i + 1;
            let next_b = bytes.get(next_idx).copied();
            if next_b.is_none_or(|nb| nb.is_ascii_whitespace()) {
                let seg = normalized.get(seg_start..i).unwrap_or("").trim();
                if !seg.is_empty() {
                    if let Some(slot) = sentences.get_mut(count) {
                        *slot = seg;
                        count += 1;
                    } else {
                        return false;
                    }
                }
                i = next_idx;
                while bytes.get(i).is_some_and(u8::is_ascii_whitespace) {
                    i += 1;
                }
                seg_start = i;
                continue;
            }
        }
        i += 1;
    }
    let tail_seg = normalized.get(seg_start..).unwrap_or("").trim();
    if !tail_seg.is_empty() {
        if let Some(slot) = sentences.get_mut(count) {
            *slot = tail_seg;
            count += 1;
        } else {
            return false;
        }
    }
    if count == 0 {
        return false;
    }
    let Some(slice) = sentences.get(..count) else {
        return false;
    };
    slice.iter().all(|&note| is_narration_sentence_ascii(note))
}

fn normalize_ellipsis_ascii(text: &str) -> Cow<'_, str> {
    if !text.contains("...") {
        return Cow::Borrowed(text);
    }
    let bytes = text.as_bytes();
    let mut out = String::with_capacity(bytes.len());
    let mut i = 0usize;
    while i < bytes.len() {
        let Some(&b) = bytes.get(i) else { break };
        if b == b'.' {
            let start = i;
            while bytes.get(i) == Some(&b'.') {
                i += 1;
            }
            if i - start >= 3 {
                out.push('.');
            } else {
                for _ in start..i {
                    out.push('.');
                }
            }
        } else {
            out.push(char::from(b));
            i += 1;
        }
    }
    Cow::Owned(out)
}

fn is_work_narration_unicode(text: &str) -> bool {
    let normalized = normalize_ellipsis_unicode(text);
    let mut sentences = [""; 2];
    let mut count = 0usize;
    let mut seg_start = 0usize;
    let bytes = normalized.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        let Some(&b) = bytes.get(i) else { break };
        if matches!(b, b'.' | b'!' | b'?') {
            let after_punct = i + 1;
            let rest = normalized.get(after_punct..).unwrap_or("");
            let is_end = rest.is_empty() || rest.chars().next().is_some_and(char::is_whitespace);
            if is_end {
                let seg = normalized.get(seg_start..i).unwrap_or("").trim();
                if !seg.is_empty() {
                    if let Some(slot) = sentences.get_mut(count) {
                        *slot = seg;
                        count += 1;
                    } else {
                        return false;
                    }
                }
                let ws_len = rest.len().saturating_sub(rest.trim_start().len());
                i = after_punct.saturating_add(ws_len);
                seg_start = i;
                continue;
            }
        }
        i += 1;
    }
    let tail_seg = normalized.get(seg_start..).unwrap_or("").trim();
    if !tail_seg.is_empty() {
        if let Some(slot) = sentences.get_mut(count) {
            *slot = tail_seg;
            count += 1;
        } else {
            return false;
        }
    }
    if count == 0 {
        return false;
    }
    let Some(slice) = sentences.get(..count) else {
        return false;
    };
    slice.iter().all(|&note| {
        if note.is_ascii() {
            is_narration_sentence_ascii(note)
        } else {
            let Some(p) = NARRATION.as_ref() else {
                return false;
            };
            if p.all_pending.is_match(note) {
                return true;
            }
            let Some(action) = p.action.find(note) else {
                return false;
            };
            let rest = note.get(action.end()..).unwrap_or("");
            !p.clause.is_match(rest) && !has_finite_verb_unicode(p, rest)
        }
    })
}

fn normalize_ellipsis_unicode(text: &str) -> Cow<'_, str> {
    if !text.contains("...") && !text.contains('\u{2026}') {
        return Cow::Borrowed(text);
    }
    let mut out = String::with_capacity(text.len());
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\u{2026}' {
            out.push('.');
        } else if c == '.' {
            let mut dots = 1usize;
            while chars.peek() == Some(&'.') {
                chars.next();
                dots += 1;
            }
            if dots >= 3 {
                out.push('.');
            } else {
                for _ in 0..dots {
                    out.push('.');
                }
            }
        } else {
            out.push(c);
        }
    }
    Cow::Owned(out)
}

#[inline]
fn is_ascii_word(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

#[inline]
fn starts_with_ignore_ascii_case(haystack: &str, prefix: &str) -> bool {
    haystack.get(..prefix.len()).is_some_and(|head| head.eq_ignore_ascii_case(prefix))
}

#[inline]
fn ends_with_ignore_ascii_case(haystack: &str, suffix: &str) -> bool {
    haystack
        .len()
        .checked_sub(suffix.len())
        .and_then(|start| haystack.get(start..))
        .is_some_and(|tail| tail.eq_ignore_ascii_case(suffix))
}

fn is_narration_sentence_ascii(note: &str) -> bool {
    if is_all_pending_ascii(note) {
        return true;
    }
    let Some(action_end) = match_action_ascii(note) else {
        return false;
    };
    let rest = note.get(action_end..).unwrap_or("");
    !has_clause_ascii(rest) && !has_finite_verb_ascii(rest)
}

fn is_all_pending_ascii(note: &str) -> bool {
    let prefix_len = if starts_with_ignore_ascii_case(note, "both ") {
        5
    } else if starts_with_ignore_ascii_case(note, "the ")
        || starts_with_ignore_ascii_case(note, "all ")
    {
        4
    } else {
        return false;
    };
    let suffix_len = if ends_with_ignore_ascii_case(note, "still running")
        || ends_with_ignore_ascii_case(note, "still pending")
    {
        13
    } else if ends_with_ignore_ascii_case(note, "are running")
        || ends_with_ignore_ascii_case(note, "are pending")
    {
        11
    } else {
        return false;
    };
    let Some(mid_end) = note.len().checked_sub(suffix_len) else {
        return false;
    };
    if mid_end <= prefix_len {
        return false;
    }
    let Some(mid) = note.get(prefix_len..mid_end) else {
        return false;
    };
    if mid.bytes().any(|b| matches!(b, b',' | b';' | b':' | b'|')) {
        return false;
    }
    mid.as_bytes().last().is_some_and(|&b| !is_ascii_word(b))
}

fn match_action_ascii(note: &str) -> Option<usize> {
    const BASE_VERBS: [&str; 10] =
        ["check", "read", "look", "inspect", "search", "run", "test", "review", "verify", "wait"];
    const ING_VERBS: [&str; 10] = [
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
    let first = note.as_bytes().first()?.to_ascii_lowercase();
    let (prefix_len, verbs): (usize, &[&str; 10]) = match first {
        b'l' => {
            if starts_with_ignore_ascii_case(note, "let me ") {
                (7, &BASE_VERBS)
            } else {
                (0, &ING_VERBS)
            }
        }
        b'i' => {
            if starts_with_ignore_ascii_case(note, "i'll ") {
                (5, &BASE_VERBS)
            } else if starts_with_ignore_ascii_case(note, "i will ") {
                (7, &BASE_VERBS)
            } else if starts_with_ignore_ascii_case(note, "i'm ") {
                (4, &ING_VERBS)
            } else if starts_with_ignore_ascii_case(note, "i am ") {
                (5, &ING_VERBS)
            } else {
                (0, &ING_VERBS)
            }
        }
        b'c' | b'r' | b's' | b't' | b'v' | b'w' => (0, &ING_VERBS),
        _ => return None,
    };
    let tail = note.get(prefix_len..)?;
    for &verb in verbs {
        if starts_with_ignore_ascii_case(tail, verb) {
            let end = prefix_len + verb.len();
            if note.as_bytes().get(end).is_none_or(|&b| !is_ascii_word(b)) {
                return Some(end);
            }
        }
    }
    None
}

#[inline]
fn lower_ascii_9(word: &str) -> Option<([u8; 9], usize)> {
    let len = word.len();
    if len == 0 || len > 9 {
        return None;
    }
    let mut buf = [0u8; 9];
    for (dst, &b) in buf.iter_mut().zip(word.as_bytes()) {
        *dst = b.to_ascii_lowercase();
    }
    Some((buf, len))
}

#[inline]
fn is_clause_word(word: &str) -> bool {
    let Some((buf, len)) = lower_ascii_9(word) else {
        return false;
    };
    matches!(
        buf.get(..len),
        Some(
            b"am"
                | b"is"
                | b"are"
                | b"was"
                | b"were"
                | b"has"
                | b"have"
                | b"had"
                | b"can"
                | b"could"
                | b"should"
                | b"would"
                | b"will"
                | b"because"
                | b"but"
                | b"however"
                | b"therefore"
                | b"mean"
                | b"means"
                | b"show"
                | b"shows"
                | b"reveal"
                | b"reveals"
                | b"than"
        )
    )
}

fn has_clause_ascii(rest: &str) -> bool {
    let bytes = rest.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        let Some(&b) = bytes.get(i) else { break };
        if matches!(b, b',' | b';' | b':' | b'|') {
            return true;
        }
        if is_ascii_word(b) {
            let start = i;
            i += 1;
            while bytes.get(i).is_some_and(|&c| is_ascii_word(c)) {
                i += 1;
            }
            if let Some(word) = rest.get(start..i)
                && is_clause_word(word)
            {
                return true;
            }
            continue;
        }
        i += 1;
    }
    false
}

#[inline]
fn is_finding_verb(word: &str) -> bool {
    let Some((buf, len)) = lower_ascii_9(word) else {
        return false;
    };
    matches!(
        buf.get(..len),
        Some(
            b"found"
                | b"took"
                | b"made"
                | b"gave"
                | b"got"
                | b"came"
                | b"went"
                | b"ran"
                | b"saw"
                | b"left"
                | b"broke"
                | b"said"
                | b"told"
                | b"kept"
                | b"held"
                | b"brought"
                | b"knew"
                | b"lost"
                | b"won"
                | b"beat"
                | b"fell"
                | b"grew"
                | b"stood"
                | b"meant"
                | b"cost"
                | b"finds"
                | b"takes"
                | b"makes"
                | b"gives"
                | b"gets"
                | b"works"
                | b"fails"
                | b"passes"
                | b"helps"
                | b"saves"
                | b"costs"
                | b"beats"
                | b"wins"
                | b"needs"
                | b"breaks"
                | b"returns"
                | b"stays"
                | b"matches"
                | b"fixes"
                | b"causes"
                | b"leads"
                | b"keeps"
                | b"hides"
                | b"drops"
                | b"skips"
                | b"hangs"
                | b"crashes"
                | b"seems"
                | b"looks"
                | b"turns"
                | b"proves"
                | b"confirms"
        )
    )
}

#[inline]
fn is_ed_adjective_after(word: &str) -> bool {
    let Some((buf, len)) = lower_ascii_9(word) else {
        return false;
    };
    matches!(
        buf.get(..len),
        Some(
            b"the"
                | b"a"
                | b"an"
                | b"its"
                | b"this"
                | b"that"
                | b"these"
                | b"those"
                | b"each"
                | b"every"
                | b"all"
                | b"any"
                | b"my"
                | b"your"
                | b"our"
                | b"their"
                | b"some"
                | b"both"
                | b"for"
                | b"of"
                | b"in"
                | b"on"
                | b"from"
                | b"with"
                | b"to"
                | b"at"
                | b"by"
                | b"and"
                | b"or"
                | b"newly"
                | b"recently"
        )
    )
}

fn clean_ascii_word<'a>(raw: &'a str, scratch: &'a mut String) -> (&'a str, bool) {
    if raw.bytes().all(|b| b.is_ascii_alphabetic() || matches!(b, b'\'' | b'-')) {
        return (raw, false);
    }
    scratch.clear();
    for &b in raw.as_bytes() {
        if b.is_ascii_alphabetic() || matches!(b, b'\'' | b'-') {
            scratch.push(char::from(b));
        }
    }
    (scratch.as_str(), true)
}

fn has_finite_verb_ascii(rest: &str) -> bool {
    let mut prev_buf = String::new();
    let mut curr_buf = String::new();
    let mut prev_raw: Option<&str> = None;
    let mut prev_in_buf = false;
    for raw in rest.split_whitespace() {
        let (word, in_buf) = clean_ascii_word(raw, &mut curr_buf);
        if prev_raw.is_some() || prev_in_buf {
            let before = if prev_in_buf { prev_buf.as_str() } else { prev_raw.unwrap_or("") };
            if is_finding_verb(word)
                || (is_ed_word_ascii(word)
                    && !ends_with_ignore_ascii_case(word, "eed")
                    && !is_ed_adjective_after(before))
            {
                return true;
            }
        }
        if in_buf {
            std::mem::swap(&mut prev_buf, &mut curr_buf);
            prev_raw = None;
            prev_in_buf = true;
        } else {
            prev_raw = Some(raw);
            prev_in_buf = false;
        }
    }
    false
}

fn is_ed_word_ascii(word: &str) -> bool {
    word.len() >= 4
        && word.as_bytes().ends_with(b"ed")
        && word
            .get(..word.len() - 2)
            .is_some_and(|stem| stem.bytes().all(|b| b.is_ascii_alphabetic()))
}

fn has_finite_verb_unicode(p: &Narration, rest: &str) -> bool {
    let words: Vec<String> = rest
        .split_whitespace()
        .map(|word| {
            word.chars().filter(|c| c.is_alphabetic() || matches!(c, '\'' | '’' | '-')).collect()
        })
        .collect();
    words.iter().zip(words.iter().skip(1)).any(|(before, word)| {
        p.finding_verbs.is_match(word)
            || (is_ed_word(word) && !p.eed.is_match(word) && !p.ed_adjective_after.is_match(before))
    })
}

/// A word of two or more letters and then "ed" (turns.ts `/^[\p{L}]{2,}ed$/u`).
fn is_ed_word(word: &str) -> bool {
    word.strip_suffix("ed")
        .is_some_and(|stem| stem.chars().count() >= 2 && stem.chars().all(char::is_alphabetic))
}
