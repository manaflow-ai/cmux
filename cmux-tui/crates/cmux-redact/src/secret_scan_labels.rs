//! Label-adjacent secret detection (`"token": <value>`, `"password is <value>"`)
//! extracted from `secret_scan.rs` — zero-regex single-pass Teddy + byte matcher.

use std::cell::RefCell;
use std::ops::Range;
use std::sync::LazyLock;

use memchr::{memchr, memchr3, memrchr, memrchr3};

use super::dfa::CompactDfa;
use super::fast::{LABEL_EDGE_CHAR, LABEL_RUN_CHAR, merge_closed_spans_in_place, point_in_merged};
use super::matchers::{is_ascii_word, is_regex_space, is_word_boundary};
use super::{LABEL_TRIGGERS, entropy, is_placeholder, line_of};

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

#[inline]
const fn is_label_word_byte(b: u8) -> bool {
    is_ascii_word(b) || b == b'-'
}

/// Zero-regex check for `^(?:gh[pousr]_|github_pat_|sk-|xox[abprs]-|AKIA|eyJ)`.
#[inline]
fn has_token_prefix(slice: &[u8]) -> bool {
    if slice.starts_with(b"sk-")
        || slice.starts_with(b"AKIA")
        || slice.starts_with(b"eyJ")
        || slice.starts_with(b"github_pat_")
    {
        return true;
    }
    if slice.starts_with(b"gh")
        && slice.get(2).is_some_and(|&b| matches!(b, b'p' | b'o' | b'u' | b's' | b'r'))
        && slice.get(3) == Some(&b'_')
    {
        return true;
    }
    slice.starts_with(b"xox")
        && slice.get(3).is_some_and(|&b| matches!(b, b'a' | b'b' | b'p' | b'r' | b's'))
        && slice.get(4) == Some(&b'-')
}

/// Zero-regex check for `CODE_VALUE`:
/// ```text
/// ^(?:(?:[A-Za-z_]\w*\.)*[A-Za-z_]\w*[(\[].*
///   |(?:[A-Za-z_]+\.)+[A-Za-z_]+[)\],;:]*
///   |[a-z]+(?:_[a-z]+)+[)\],;:]*
///   |f["'](?:\{[^{}]*\})+(?:["'].*)?)$
/// ```
fn is_code_value(slice: &[u8]) -> bool {
    // Branch 1: `(?:[A-Za-z_]\w*\.)*[A-Za-z_]\w*[(\[].*` (no `\n` in `.*`).
    if let Some(&first) = slice.first()
        && (first.is_ascii_alphabetic() || first == b'_')
    {
        let mut i = 0usize;
        loop {
            if !slice.get(i).is_some_and(|&b| b.is_ascii_alphabetic() || b == b'_') {
                break;
            }
            i = i.wrapping_add(1);
            while slice.get(i).is_some_and(|&b| is_ascii_word(b)) {
                i = i.wrapping_add(1);
            }
            match slice.get(i).copied() {
                Some(b'.') => i = i.wrapping_add(1),
                Some(b'(' | b'[') => {
                    if !slice.get(i.wrapping_add(1)..).is_some_and(|r| r.contains(&b'\n')) {
                        return true;
                    }
                    break;
                }
                _ => break,
            }
        }
    }

    // Strip trailing `[)\],;:]*` shared by branches 2 and 3.
    let mut trimmed_end = slice.len();
    while trimmed_end > 0
        && slice
            .get(trimmed_end.wrapping_sub(1))
            .is_some_and(|&b| matches!(b, b')' | b']' | b',' | b';' | b':'))
    {
        trimmed_end = trimmed_end.wrapping_sub(1);
    }
    let trimmed = slice.get(..trimmed_end).unwrap_or_default();

    // Branch 2: `(?:[A-Za-z_]+\.)+[A-Za-z_]+`
    if memchr(b'.', trimmed).is_some() {
        let mut parts = 0usize;
        let mut valid = true;
        for part in trimmed.split(|&b| b == b'.') {
            if part.is_empty() || !part.iter().all(|&b| b.is_ascii_alphabetic() || b == b'_') {
                valid = false;
                break;
            }
            parts = parts.wrapping_add(1);
        }
        if valid && parts >= 2 {
            return true;
        }
    }

    // Branch 3: `[a-z]+(?:_[a-z]+)+`
    if memchr(b'_', trimmed).is_some() {
        let mut parts = 0usize;
        let mut valid = true;
        for part in trimmed.split(|&b| b == b'_') {
            if part.is_empty() || !part.iter().all(u8::is_ascii_lowercase) {
                valid = false;
                break;
            }
            parts = parts.wrapping_add(1);
        }
        if valid && parts >= 2 {
            return true;
        }
    }

    // Branch 4: `f["'](?:\{[^{}]*\})+(?:["'].*)?`
    if slice.first() == Some(&b'f') && slice.get(1).is_some_and(|&b| matches!(b, b'"' | b'\'')) {
        let mut i = 2usize;
        let mut groups = 0usize;
        while slice.get(i) == Some(&b'{') {
            i = i.wrapping_add(1);
            while slice.get(i).is_some_and(|&b| b != b'{' && b != b'}') {
                i = i.wrapping_add(1);
            }
            if slice.get(i) != Some(&b'}') {
                return false;
            }
            i = i.wrapping_add(1);
            groups = groups.wrapping_add(1);
        }
        if groups >= 1
            && (i == slice.len()
                || (slice.get(i).is_some_and(|&b| matches!(b, b'"' | b'\''))
                    && !slice.get(i.wrapping_add(1)..).is_some_and(|r| r.contains(&b'\n'))))
        {
            return true;
        }
    }

    false
}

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

/// Tiny 1.2 KiB L1-resident `CompactDfa` over the 7 root words of `LABEL` (runs directly on raw
/// `bytes`, zero lowercasing copy).
static LABEL_TRIGGER_DFA: LazyLock<Option<CompactDfa>> =
    LazyLock::new(|| CompactDfa::build(LABEL_TRIGGERS));

/// Prefixes allowed before `secret` (with optional `[ _-]`).
const SECRET_PREFIXES: &[&[u8]] =
    &[b"client", b"app", b"consumer", b"api", b"signing", b"webhook", b"shared"];
/// Prefixes allowed before `key` (with optional `[ _-]`).
const KEY_PREFIXES: &[&[u8]] = &[b"secret", b"api", b"access", b"private"];
/// Single-word prefixes allowed before `token` (with optional `[ _-]`).
const TOKEN_PREFIXES: &[&[u8]] = &[b"access", b"refresh", b"auth", b"bearer", b"api"];

#[inline]
fn prefix_start_before(bytes: &[u8], word_start: usize, prefix: &[u8]) -> Option<usize> {
    // Check optional `[ _-]` immediately before `word_start`.
    for sep in [0usize, 1usize] {
        if sep == 1
            && !word_start
                .checked_sub(1)
                .and_then(|i| bytes.get(i))
                .is_some_and(|&b| matches!(b, b' ' | b'_' | b'-'))
        {
            continue;
        }
        let end = word_start.checked_sub(sep)?;
        let start = end.checked_sub(prefix.len())?;
        if bytes.get(start..end).is_some_and(|s| s.eq_ignore_ascii_case(prefix)) {
            return Some(start);
        }
    }
    None
}

/// Checks for `personal[ _-]access[ _-]?` immediately before `word_start`.
fn personal_access_prefix_before(bytes: &[u8], word_start: usize) -> Option<usize> {
    let access_start = prefix_start_before(bytes, word_start, b"access")?;
    let sep_pos = access_start.checked_sub(1)?;
    if !bytes.get(sep_pos).is_some_and(|&b| matches!(b, b' ' | b'_' | b'-')) {
        return None;
    }
    let start = sep_pos.checked_sub(8)?;
    bytes.get(start..sep_pos).is_some_and(|s| s.eq_ignore_ascii_case(b"personal")).then_some(start)
}

// Reusable thread-local scratch buffers so `labelled_values` allocates zero heap memory on
// keyword-bearing lines that produce no labelled secrets.
thread_local! {
    static LABEL_CANDS_SCRATCH: RefCell<Vec<(usize, u8, usize)>> = const { RefCell::new(Vec::new()) };
    static LABEL_SPANS_SCRATCH: RefCell<Vec<Range<usize>>> = const { RefCell::new(Vec::new()) };
}

/// Collects candidate `(label_start, branch_rank, label_end)` spans for every `LABEL` occurrence
/// in `bytes` using ONE 2-way ILP L1-resident `CompactDfa` pass directly on raw `bytes`.
fn collect_label_candidates_into(bytes: &[u8], cands: &mut Vec<(usize, u8, usize)>) {
    cands.clear();
    let Some(dfa) = LABEL_TRIGGER_DFA.as_ref() else { return };
    dfa.scan_with_positions_unordered(bytes, |pid, t_start, t_end| match pid {
        // 0: "secret"
        0 => {
            if t_start >= 3 {
                // Fast last-byte check before looping over all 7 `SECRET_PREFIXES`
                // (`client`, `app`, `consumer`, `api`, `signing`, `webhook`, `shared`).
                let before_sep = match bytes.get(t_start.wrapping_sub(1)).copied() {
                    Some(b' ' | b'_' | b'-') => {
                        t_start.checked_sub(2).and_then(|i| bytes.get(i).copied())
                    }
                    b => b,
                };
                if before_sep.is_some_and(|b| {
                    matches!(b | 0x20, b't' | b'p' | b'r' | b'i' | b'g' | b'k' | b'd')
                }) {
                    for &pfx in SECRET_PREFIXES {
                        if let Some(s) = prefix_start_before(bytes, t_start, pfx) {
                            cands.push((s, 0, t_end));
                        }
                    }
                }
            }
            for sep in [0usize, 1usize] {
                if sep == 1 && !bytes.get(t_end).is_some_and(|&b| matches!(b, b' ' | b'_' | b'-')) {
                    continue;
                }
                let k_start = t_end.wrapping_add(sep);
                if bytes
                    .get(k_start..k_start.wrapping_add(3))
                    .is_some_and(|s| s.eq_ignore_ascii_case(b"key"))
                {
                    cands.push((t_start, 1, k_start.wrapping_add(3)));
                }
            }
            cands.push((t_start, 2, t_end));
        }
        // 1: "key" (never standalone; only with secret/api/access/private prefix)
        1 if t_start >= 3 => {
            let before_sep = match bytes.get(t_start.wrapping_sub(1)).copied() {
                Some(b' ' | b'_' | b'-') => {
                    t_start.checked_sub(2).and_then(|i| bytes.get(i).copied())
                }
                b => b,
            };
            if before_sep.is_some_and(|b| matches!(b | 0x20, b'i' | b's' | b'e')) {
                for (idx, &pfx) in KEY_PREFIXES.iter().enumerate() {
                    if idx == 0 {
                        continue;
                    }
                    if let Some(s) = prefix_start_before(bytes, t_start, pfx) {
                        cands.push((s, 3, t_end));
                    }
                }
            }
        }
        // 2: "token"
        2 => {
            if t_start >= 3 {
                let before_sep = match bytes.get(t_start.wrapping_sub(1)).copied() {
                    Some(b' ' | b'_' | b'-') => {
                        t_start.checked_sub(2).and_then(|i| bytes.get(i).copied())
                    }
                    b => b,
                };
                if before_sep.is_some_and(|b| matches!(b | 0x20, b's' | b'h' | b'r' | b'i')) {
                    if let Some(s) = personal_access_prefix_before(bytes, t_start) {
                        cands.push((s, 4, t_end));
                    }
                    for &pfx in TOKEN_PREFIXES {
                        if let Some(s) = prefix_start_before(bytes, t_start, pfx) {
                            cands.push((s, 4, t_end));
                        }
                    }
                }
            }
            cands.push((t_start, 5, t_end));
        }
        // 3: "password", 4: "passwd", 5: "passphrase", 6: "bearer"
        3 => cands.push((t_start, 6, t_end)),
        4 => cands.push((t_start, 7, t_end)),
        5 => cands.push((t_start, 8, t_end)),
        6 => cands.push((t_start, 9, t_end)),
        _ => {}
    });
    cands.sort_unstable();
    cands.dedup();
}

/// Checks `LABEL_LINE` at a candidate `(label_start, label_end)`:
/// `(?im)^[ \t]*(?:[-*>#]+[ \t]*)?(?:LABEL)[ \t]*[:=]?[ \t]*\n(?:[ \t]*\n){0,2}[ \t]*([^\s]{6,512})[ \t]*$`
/// Returns `Some((whole_start, whole_end, value_start, value_end))`.
fn try_label_line(
    bytes: &[u8],
    label_start: usize,
    label_end: usize,
    min_pos: usize,
) -> Option<(usize, usize, usize, usize)> {
    let line_start =
        bytes.get(..label_start).and_then(|p| memrchr(b'\n', p)).map_or(0, |i| i.wrapping_add(1));
    if line_start < min_pos {
        return None;
    }
    // Verify `line_start..label_start` matches `[ \t]*(?:[-*>#]+[ \t]*)?`.
    let mut i = line_start;
    while i < label_start && bytes.get(i).is_some_and(|&b| matches!(b, b' ' | b'\t')) {
        i = i.wrapping_add(1);
    }
    if i < label_start {
        let mark_start = i;
        while i < label_start
            && bytes.get(i).is_some_and(|&b| matches!(b, b'-' | b'*' | b'>' | b'#'))
        {
            i = i.wrapping_add(1);
        }
        if i == mark_start {
            return None;
        }
        while i < label_start && bytes.get(i).is_some_and(|&b| matches!(b, b' ' | b'\t')) {
            i = i.wrapping_add(1);
        }
        if i != label_start {
            return None;
        }
    }
    // Verify `[ \t]*[:=]?[ \t]*\n` after `label_end`.
    let mut j = label_end;
    while bytes.get(j).is_some_and(|&b| matches!(b, b' ' | b'\t')) {
        j = j.wrapping_add(1);
    }
    if bytes.get(j).is_some_and(|&b| matches!(b, b':' | b'=')) {
        j = j.wrapping_add(1);
    }
    while bytes.get(j).is_some_and(|&b| matches!(b, b' ' | b'\t')) {
        j = j.wrapping_add(1);
    }
    if bytes.get(j) != Some(&b'\n') {
        return None;
    }
    j = j.wrapping_add(1);
    // Skip up to 2 blank lines `[ \t]*\n`.
    for _ in 0..2 {
        let mut k = j;
        while bytes.get(k).is_some_and(|&b| matches!(b, b' ' | b'\t')) {
            k = k.wrapping_add(1);
        }
        if bytes.get(k) == Some(&b'\n') {
            j = k.wrapping_add(1);
        } else {
            break;
        }
    }
    while bytes.get(j).is_some_and(|&b| matches!(b, b' ' | b'\t')) {
        j = j.wrapping_add(1);
    }
    let val_start = j;
    while bytes.get(j).is_some_and(|&b| !is_regex_space(b)) && j.wrapping_sub(val_start) < 512 {
        j = j.wrapping_add(1);
    }
    let val_end = j;
    if val_end.wrapping_sub(val_start) < 6 {
        return None;
    }
    // Ensure remaining non-whitespace didn't exceed 512 chars (must be followed by `[ \t]*` + `\n`/EOF).
    while bytes.get(j).is_some_and(|&b| matches!(b, b' ' | b'\t')) {
        j = j.wrapping_add(1);
    }
    if j == bytes.len() || bytes.get(j) == Some(&b'\n') {
        Some((line_start, j, val_start, val_end))
    } else {
        None
    }
}

/// Checks `LABEL_INLINE` at a candidate `(label_start, label_end)`:
/// `(?i)(?:^|[^\w-])(?:LABEL)\b["']?[ \t]*(?:[:=][ \t]*|[ \t]+(?:is|was)[ \t]+)[(\[<"'`]?([^\s)\]>"'`]{8,512})`
/// Returns `Some((whole_end, val_start, val_end))`.
fn try_label_inline(
    bytes: &[u8],
    label_start: usize,
    label_end: usize,
    min_pos: usize,
) -> Option<(usize, usize, usize)> {
    // Left boundary `(?:^|[^\w-])` starting at or after `min_pos`.
    if label_start == 0 {
        if min_pos > 0 {
            return None;
        }
    } else if label_start <= min_pos
        || bytes.get(label_start.wrapping_sub(1)).is_some_and(|&b| is_label_word_byte(b))
    {
        return None;
    }
    if !is_word_boundary(bytes, label_end) {
        return None;
    }
    let mut i = label_end;
    if bytes.get(i).is_some_and(|&b| matches!(b, b'"' | b'\'')) {
        i = i.wrapping_add(1);
    }
    let ws1_start = i;
    while bytes.get(i).is_some_and(|&b| matches!(b, b' ' | b'\t')) {
        i = i.wrapping_add(1);
    }
    if bytes.get(i).is_some_and(|&b| matches!(b, b':' | b'=')) {
        i = i.wrapping_add(1);
        while bytes.get(i).is_some_and(|&b| matches!(b, b' ' | b'\t')) {
            i = i.wrapping_add(1);
        }
    } else if i > ws1_start {
        let kw_len = if bytes
            .get(i..i.wrapping_add(2))
            .is_some_and(|s| s.eq_ignore_ascii_case(b"is"))
        {
            2
        } else if bytes.get(i..i.wrapping_add(3)).is_some_and(|s| s.eq_ignore_ascii_case(b"was")) {
            3
        } else {
            return None;
        };
        i = i.wrapping_add(kw_len);
        let ws2_start = i;
        while bytes.get(i).is_some_and(|&b| matches!(b, b' ' | b'\t')) {
            i = i.wrapping_add(1);
        }
        if i == ws2_start {
            return None;
        }
    } else {
        return None;
    }
    if bytes.get(i).is_some_and(|&b| matches!(b, b'(' | b'[' | b'<' | b'"' | b'\'' | b'`')) {
        i = i.wrapping_add(1);
    }
    let val_start = i;
    while bytes.get(i).is_some_and(|&b| {
        !is_regex_space(b) && !matches!(b, b')' | b']' | b'>' | b'"' | b'\'' | b'`')
    }) && i.wrapping_sub(val_start) < 512
    {
        i = i.wrapping_add(1);
    }
    if i.wrapping_sub(val_start) >= 8 { Some((i, val_start, i)) } else { None }
}

/// A value after a credential label in words, and a high-entropy run near one on its line.
pub(super) fn labelled_values(text: &str) -> Vec<Range<usize>> {
    LABEL_CANDS_SCRATCH.with(|cands_cell| {
        LABEL_SPANS_SCRATCH.with(|spans_cell| {
            let mut cands = cands_cell.borrow_mut();
            let mut spans = spans_cell.borrow_mut();
            labelled_values_with_scratch(text, &mut cands, &mut spans)
        })
    })
}

#[allow(
    clippy::indexing_slicing,
    reason = "run indices are bounded by bytes.len() and LUTs are 256-entry byte tables"
)]
fn labelled_values_with_scratch(
    text: &str,
    cands: &mut Vec<(usize, u8, usize)>,
    spans: &mut Vec<Range<usize>>,
) -> Vec<Range<usize>> {
    let bytes = text.as_bytes();
    collect_label_candidates_into(bytes, cands);
    if cands.is_empty() {
        return Vec::new();
    }
    let mut out = Vec::new();
    let check_value = |start: usize, end: usize, alone: bool, out: &mut Vec<Range<usize>>| {
        let slice = &bytes[start..end];
        let Ok(value) = std::str::from_utf8(slice) else { return };
        let quoted =
            start.checked_sub(1).and_then(|i| bytes.get(i)).is_some_and(|b| b"\"'`".contains(b));
        let code = !quoted && !has_token_prefix(slice) && is_code_value(slice);
        if labelled(value, alone) && !code {
            let core = value.trim_end_matches(['.', ',', ';', ':', '!', '?', ')']);
            out.push(start..start.wrapping_add(core.len()));
        }
    };

    let has_newline = memchr(b'\n', bytes).is_some();
    if has_newline {
        let mut line_min = 0usize;
        for &(start, _, end) in cands.iter() {
            if let Some((_ws, we, vs, ve)) = try_label_line(bytes, start, end, line_min) {
                check_value(vs, ve, true, &mut out);
                line_min = if we > line_min { we } else { line_min.wrapping_add(1) };
            }
        }
    }

    let mut inline_min = 0usize;
    for &(start, _, end) in cands.iter() {
        if let Some((we, vs, ve)) = try_label_inline(bytes, start, end, inline_min) {
            check_value(vs, ve, false, &mut out);
            inline_min = if we > inline_min { we } else { inline_min.wrapping_add(1) };
        }
    }

    spans.clear();
    let has_bracket = memchr(b'[', bytes).is_some();
    let mut word_min = 0usize;
    for &(start, _, end) in cands.iter() {
        let left_ok = if start == 0 {
            word_min == 0
        } else {
            start > word_min
                && !bytes.get(start.wrapping_sub(1)).is_some_and(|&b| is_label_word_byte(b))
        };
        let right_ok =
            end == bytes.len() || !bytes.get(end).is_some_and(|&b| is_label_word_byte(b));
        if !left_ok || !right_ok {
            continue;
        }
        let r = start..end;
        if !has_bracket || !in_mask(bytes, &r) {
            let line = if has_newline { line_of(bytes, &r) } else { 0..bytes.len() };
            spans.push(
                start.saturating_sub(NEAR_LABEL).max(line.start)
                    ..(end.wrapping_add(NEAR_LABEL)).min(line.end),
            );
        }
        let whole_end = if end < bytes.len() { end.wrapping_add(1) } else { end };
        word_min = if whole_end > word_min { whole_end } else { word_min.wrapping_add(1) };
    }

    if spans.is_empty() {
        return out;
    }
    merge_closed_spans_in_place(spans);
    let mut scanned_end = 0usize;
    for span_idx in 0..spans.len() {
        let span = spans[span_idx].clone();
        if span.end < scanned_end {
            continue;
        }
        let mut pos = span.start.max(scanned_end);
        if pos == span.start && pos > 0 && LABEL_RUN_CHAR[bytes[pos.wrapping_sub(1)] as usize] {
            let mut back = pos;
            while back > 0 && LABEL_RUN_CHAR[bytes[back.wrapping_sub(1)] as usize] {
                back = back.wrapping_sub(1);
            }
            if back < scanned_end {
                pos = scanned_end;
            } else {
                pos = back;
            }
        }
        // Stride-24 scan for maximal `LABEL_RUN_CHAR` runs of length >= 24.
        let len = bytes.len();
        while pos <= span.end && pos.wrapping_add(24) <= len {
            if !LABEL_RUN_CHAR[bytes[pos.wrapping_add(23)] as usize] {
                pos = pos.wrapping_add(24);
                continue;
            }
            let mut run_start = pos.wrapping_add(23);
            while run_start > pos && LABEL_RUN_CHAR[bytes[run_start.wrapping_sub(1)] as usize] {
                run_start = run_start.wrapping_sub(1);
            }
            let mut run_end = pos.wrapping_add(24);
            while run_end < len && LABEL_RUN_CHAR[bytes[run_end] as usize] {
                run_end = run_end.wrapping_add(1);
            }
            pos = run_end.wrapping_add(1);
            if run_end.wrapping_sub(run_start) < 24 {
                continue;
            }
            let mut has_digit = false;
            let mut has_alpha = false;
            for &b in &bytes[run_start..run_end] {
                has_digit |= b.is_ascii_digit();
                has_alpha |= b.is_ascii_alphabetic();
                if has_digit && has_alpha {
                    break;
                }
            }
            if !has_digit || !has_alpha {
                continue;
            }
            if !(point_in_merged(spans, run_start) || point_in_merged(spans, run_end)) {
                continue;
            }
            let before_edge =
                run_start > 0 && LABEL_EDGE_CHAR[bytes[run_start.wrapping_sub(1)] as usize];
            let after_edge = run_end < len && LABEL_EDGE_CHAR[bytes[run_end] as usize];
            if before_edge || after_edge {
                continue;
            }
            let w = &bytes[run_start..run_end];
            let Ok(word) = std::str::from_utf8(w) else { continue };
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
