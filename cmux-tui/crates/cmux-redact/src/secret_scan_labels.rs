//! Label-adjacent secret detection (`"token": <value>`, `"password is <value>"`)
//! extracted from `secret_scan.rs`.

use std::ops::Range;
use std::sync::LazyLock;

use aho_corasick::{AhoCorasick, AhoCorasickBuilder};
use memchr::{memchr, memchr3, memrchr3};
use regex::bytes::Regex;

use super::fast::{
    LABEL_EDGE_CHAR, LABEL_RUN_CHAR, for_each_cap1, line_windows, merge_closed_spans,
    point_in_merged,
};
use super::{LABEL_TRIGGERS, compile, entropy, is_placeholder, line_of};

/// A credential label in words, any case, a space, `_` or `-` inside it ("Client secret", "API
/// key", "access token"). The label shapes: a credential label followed by its value, or alone
/// on its line with the value below, so a value a person gives after one in prose is masked
/// (card d-08bd4815d1: a "Client secret" label alone on its line with the value below it, and an
/// "API key: ..." line, reached the chat index in clear; the assignment rule reads only
/// `client_secret=` / `api_key:` spellings).
const LABEL: &str = r"(?:client|app|consumer|api|signing|webhook|shared)[ _-]?secret|secret(?:[ _-]?key)?|api[ _-]?key|access[ _-]?key|private[ _-]?key|(?:access|refresh|auth|bearer|api|personal[ _-]access)[ _-]?token|token|password|passwd|passphrase|bearer";
// The label rule's patterns are constants the `labelled` tests compile: one that did not would
// only leave the rule finding nothing (`CODE_VALUE` none: nothing is taken as code).

/// The label alone on its line (a `:` or `=` after it allowed), up to two blank lines, then one
/// word alone on its line: the word.
static LABEL_LINE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile(&format!(
        r"(?im)^[ \t]*(?:[-*>#]+[ \t]*)?(?:{LABEL})[ \t]*[:=]?[ \t]*\n(?:[ \t]*\n){{0,2}}[ \t]*([^\s]{{6,512}})[ \t]*$"
    ))
});
/// The label, then `:` or `=` (or "is"/"was"), then the value, maybe in brackets or quotes.
static LABEL_INLINE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile(&format!(
        r#"(?i)(?:^|[^\w-])(?:{LABEL})\b["']?[ \t]*(?:[:=][ \t]*|[ \t]+(?:is|was)[ \t]+)[(\[<"'`]?([^\s)\]>"'`]{{8,512}})"#
    ))
});
/// The label as a word, for the high-entropy runs near it.
static LABEL_WORD: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile(&format!(r"(?i)(?:^|[^\w-])((?:{LABEL}))(?:[^\w-]|$)")));
/// A code expression after a label (`secret = compute_secret(input)`, `token = self.config.token`),
/// not its value, matched whole; a known token prefix is never code.
static CODE_VALUE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile(concat!(
        r"^(?:(?:[A-Za-z_]\w*\.)*[A-Za-z_]\w*[(\[].*",
        r"|(?:[A-Za-z_]+\.)+[A-Za-z_]+[)\],;:]*",
        r"|[a-z]+(?:_[a-z]+)+[)\],;:]*",
        r#"|f["'](?:\{[^{}]*\})+(?:["'].*)?)$"#,
    ))
});
static TOKEN_PREFIX: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile(r"^(?:gh[pousr]_|github_pat_|sk-|xox[abprs]-|AKIA|eyJ)"));
/// How far from a label, on its line, a high-entropy run is taken as its value.
const NEAR_LABEL: usize = 40;
/// Words that follow a label in prose ("the api key is missing"), not its value.
const NOT_A_VALUE: &[&str] = &[
    "required",
    "optional",
    "missing",
    "expired",
    "changed",
    "invalid",
    "rotated",
    "revoked",
    "redacted",
    "unchanged",
    "unknown",
    "needed",
    "elsewhere",
    "attached",
    "included",
];

/// A path or ref (`/usr/bin`, `~/x`, `./a`, `a/b/c`, `docs/x.md`, `@scope/pkg`), not a value
/// with a slash in it.
fn path_like(word: &str) -> bool {
    if !word.contains('/') {
        return false;
    }
    if word.starts_with(['/', '~', '.', '@']) || word.matches('/').count() >= 2 {
        return true;
    }
    word.split('/').any(|seg| {
        seg.rsplit_once('.').is_some_and(|(_, ext)| {
            (1..=6).contains(&ext.len()) && ext.bytes().all(|b| b.is_ascii_alphabetic())
        })
    })
}

/// A file name or `file:line` (`DevTestPassword.swift:12`), an email, or an env var's name.
fn names_a_thing(word: &str) -> bool {
    let file = {
        let base = word.split(':').next().unwrap_or(word);
        let rest = word.get(base.len()..).unwrap_or_default();
        base.contains('.')
            && base
                .split('.')
                .skip(1)
                .all(|e| (1..=6).contains(&e.len()) && e.bytes().all(|b| b.is_ascii_alphabetic()))
            && base.split('.').next().is_some_and(|n| {
                !n.is_empty()
                    && n.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
            })
            && rest
                .split(':')
                .skip(1)
                .all(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
    };
    let email = word
        .split_once('@')
        .is_some_and(|(u, d)| !u.is_empty() && d.contains('.') && !d.contains('@'));
    let bare = word.trim_start_matches('$').trim_start_matches('{').trim_end_matches('}');
    let env = bare.contains('_')
        && bare.starts_with(|c: char| c.is_ascii_uppercase())
        && bare.bytes().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_');
    file || email || env
}

/// Whether `value`, given right after a credential label, is the credential: anything with a
/// letter and a digit, a URL (a share link), or a long random-looking run. `alone`: it sits on
/// its own line under the label, where a long run of digits is one too.
fn labelled(value: &str, alone: bool) -> bool {
    let core = value.trim_end_matches(['.', ',', ';', ':', '!', '?', ')']);
    if core.is_empty()
        || NOT_A_VALUE.iter().any(|w| core.eq_ignore_ascii_case(w))
        || is_placeholder(core)
    {
        return false;
    }
    if core.contains("://") {
        return true;
    }
    if path_like(core) || names_a_thing(core) {
        return false;
    }
    let b = core.as_bytes();
    if b.iter().any(u8::is_ascii_digit) && b.iter().any(u8::is_ascii_alphabetic) {
        return true;
    }
    (core.len() >= 16 && entropy(b) >= 3.0)
        || (alone && core.len() >= 6 && b.iter().all(u8::is_ascii_digit))
}

/// Whether `range` sits inside a `[...]` on one line, the shape `mask` writes.
#[allow(clippy::indexing_slicing, reason = "memchr/memrchr returns an in-bounds index into t")]
pub(super) fn in_mask(text: &[u8], range: &Range<usize>) -> bool {
    let open = text.get(..range.start).and_then(|t| memrchr3(b'[', b']', b'\n', t).map(|i| t[i]));
    let close = text.get(range.end..).and_then(|t| memchr3(b'[', b']', b'\n', t).map(|i| t[i]));
    open == Some(b'[') && close == Some(b']')
}

static LABEL_TRIGGER_AC: LazyLock<Option<AhoCorasick>> = LazyLock::new(|| {
    AhoCorasickBuilder::new().ascii_case_insensitive(true).build(LABEL_TRIGGERS).ok()
});

/// A value after a credential label in words, and a high-entropy run near one on its line.
#[allow(
    clippy::indexing_slicing,
    reason = "window/run indices are bounded by bytes.len() and LUTs are 256-entry byte tables"
)]
pub(super) fn labelled_values(text: &str) -> Vec<Range<usize>> {
    let bytes = text.as_bytes();
    let mut out = Vec::new();
    let check_value = |start: usize, end: usize, alone: bool, out: &mut Vec<Range<usize>>| {
        let slice = &bytes[start..end];
        let Ok(value) = std::str::from_utf8(slice) else { return };
        // An unquoted code expression is not a value; a quoted one is a literal.
        let quoted =
            start.checked_sub(1).and_then(|i| bytes.get(i)).is_some_and(|b| b"\"'`".contains(b));
        let code = !quoted
            && !TOKEN_PREFIX.as_ref().is_some_and(|re| re.is_match(slice))
            && CODE_VALUE.as_ref().is_some_and(|re| re.is_match(slice));
        if labelled(value, alone) && !code {
            // Trailing punctuation stays: it is the sentence's, not the value's.
            let core = value.trim_end_matches(['.', ',', ';', ':', '!', '?', ')']);
            out.push(start..start + core.len());
        }
    };
    if memchr(b'\n', bytes).is_some()
        && let Some(re) = &*LABEL_LINE
    {
        let mut locs = re.capture_locations();
        for_each_cap1(re, &mut locs, bytes, 0, |s, e| check_value(s, e, true, &mut out));
    }
    // Only build line windows when the buffer is large enough to amortize windowing.
    let windows = (bytes.len() >= 512)
        .then(|| LABEL_TRIGGER_AC.as_ref().map(|ac| line_windows(ac, bytes)))
        .flatten();
    if let Some(re) = &*LABEL_INLINE {
        let mut locs = re.capture_locations();
        match &windows {
            Some(ws) => {
                for w in ws {
                    for_each_cap1(re, &mut locs, &bytes[w.clone()], w.start, |s, e| {
                        check_value(s, e, false, &mut out);
                    });
                }
            }
            None => {
                for_each_cap1(re, &mut locs, bytes, 0, |s, e| check_value(s, e, false, &mut out));
            }
        }
    }
    let Some(label_word) = &*LABEL_WORD else { return out };
    let mut spans: Vec<Range<usize>> = Vec::new();
    let mut push_span = |s: usize, e: usize| {
        let r = s..e;
        if !in_mask(bytes, &r) {
            let line = line_of(bytes, &r);
            spans
                .push(s.saturating_sub(NEAR_LABEL).max(line.start)..(e + NEAR_LABEL).min(line.end));
        }
    };
    let mut word_locs = label_word.capture_locations();
    match &windows {
        Some(ws) => {
            for w in ws {
                for_each_cap1(
                    label_word,
                    &mut word_locs,
                    &bytes[w.clone()],
                    w.start,
                    &mut push_span,
                );
            }
        }
        None => for_each_cap1(label_word, &mut word_locs, bytes, 0, &mut push_span),
    }
    if spans.is_empty() {
        return out;
    }
    let merged = merge_closed_spans(spans);
    let mut scanned_end = 0usize;
    for span in &merged {
        if span.end < scanned_end {
            continue;
        }
        let mut pos = span.start.max(scanned_end);
        // A maximal run ending inside (or at the start of) `span` may begin before `span.start`.
        if pos == span.start && pos > 0 && LABEL_RUN_CHAR[bytes[pos - 1] as usize] {
            let mut back = pos;
            while back > 0 && LABEL_RUN_CHAR[bytes[back - 1] as usize] {
                back -= 1;
            }
            if back < scanned_end {
                pos = scanned_end;
            } else {
                pos = back;
            }
        }
        while pos <= span.end && pos < bytes.len() {
            if !LABEL_RUN_CHAR[bytes[pos] as usize] {
                pos += 1;
                continue;
            }
            let run_start = pos;
            let mut has_digit = false;
            let mut has_alpha = false;
            while pos < bytes.len() && LABEL_RUN_CHAR[bytes[pos] as usize] {
                let b = bytes[pos];
                has_digit |= b.is_ascii_digit();
                has_alpha |= b.is_ascii_alphabetic();
                pos += 1;
            }
            let run_end = pos;
            if run_end - run_start < 24 || !has_digit || !has_alpha {
                continue;
            }
            if !(point_in_merged(&merged, run_start) || point_in_merged(&merged, run_end)) {
                continue;
            }
            let before_edge = run_start > 0 && LABEL_EDGE_CHAR[bytes[run_start - 1] as usize];
            let after_edge = run_end < bytes.len() && LABEL_EDGE_CHAR[bytes[run_end] as usize];
            if before_edge || after_edge {
                continue;
            }
            let w = &bytes[run_start..run_end];
            let Ok(word) = std::str::from_utf8(w) else { continue };
            // A name built of short parts (CMUX_E2E_ANTHROPIC_API_KEY) is not a credential.
            let part = word.split(['-', '_', '/', '.']).map(str::len).max().unwrap_or(0);
            if part >= 16 && !path_like(word) && entropy(w) >= 3.5 {
                out.push(run_start..run_end);
            }
        }
        if pos > scanned_end {
            scanned_end = pos;
        }
    }
    out
}
