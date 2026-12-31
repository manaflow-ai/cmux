//! Credentials stay where they are: a diff shows `[redacted]` in their
//! place and a profile leaves them out.
//!
//! The settings file is the one place a person keeps cmux's secrets (a
//! token in an action's command, a page URL with a password in it), and a
//! generation is a whole copy of it. So nothing reads a generation back out
//! as text except through here.
//!
//! Three things count as a credential, the same three the settings MCP
//! tools refuse to return: the value of a member named like one
//! (`token`, `password`, `apiKey`, ...), a token by its well-known prefix
//! or a private key block, and the user and password in a URL. A value a
//! setting's own row marks as the person's alone goes too when the reader
//! is an agent.

use cmux_config::schema::Kind;
use cmux_config::{Schema, jsonc};
use serde_json::{Value, json};

/// What stands where a credential was.
pub const MARK: &str = "[redacted]";

/// Who reads the text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reader {
    /// The person, at their own terminal: credentials are hidden.
    Person,
    /// An agent over MCP: the settings only the person may change are
    /// hidden too, as the settings tools hide them.
    Agent,
}

#[inline]
fn swar_has_byte(word: u64, byte: u8) -> u64 {
    let x = word ^ u64::from_ne_bytes([byte; 8]);
    x.wrapping_sub(0x0101_0101_0101_0101) & !x & 0x8080_8080_8080_8080
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
unsafe fn next_any3_avx2(bytes: &[u8], start: usize, a: u8, b: u8, c: u8) -> Option<usize> {
    use std::arch::x86_64::{
        _mm256_cmpeq_epi8, _mm256_loadu_si256, _mm256_movemask_epi8, _mm256_or_si256,
        _mm256_set1_epi8,
    };
    let va = _mm256_set1_epi8(a.cast_signed());
    let vb = _mm256_set1_epi8(b.cast_signed());
    let vc = _mm256_set1_epi8(c.cast_signed());
    let mut i = start;
    let len = bytes.len();
    while i.saturating_add(32) <= len {
        // SAFETY: `i + 32 <= bytes.len()`.
        let chunk = unsafe { _mm256_loadu_si256(bytes.as_ptr().add(i).cast()) };
        let m = _mm256_or_si256(
            _mm256_or_si256(_mm256_cmpeq_epi8(chunk, va), _mm256_cmpeq_epi8(chunk, vb)),
            _mm256_cmpeq_epi8(chunk, vc),
        );
        let mask = _mm256_movemask_epi8(m).cast_unsigned();
        if mask != 0 {
            return Some(i.saturating_add(mask.trailing_zeros() as usize));
        }
        i = i.saturating_add(32);
    }
    next_any3_swar(bytes, i, a, b, c)
}

#[cfg(target_arch = "aarch64")]
#[target_feature(enable = "neon")]
unsafe fn next_any3_neon(bytes: &[u8], start: usize, a: u8, b: u8, c: u8) -> Option<usize> {
    use std::arch::aarch64::{vceqq_u8, vdupq_n_u8, vld1q_u8, vmaxvq_u8, vorrq_u8};
    let va = vdupq_n_u8(a);
    let vb = vdupq_n_u8(b);
    let vc = vdupq_n_u8(c);
    let mut i = start;
    let len = bytes.len();
    while i.saturating_add(16) <= len {
        // SAFETY: `i + 16 <= bytes.len()`.
        let chunk = unsafe { vld1q_u8(bytes.as_ptr().add(i)) };
        let m = vorrq_u8(vorrq_u8(vceqq_u8(chunk, va), vceqq_u8(chunk, vb)), vceqq_u8(chunk, vc));
        if vmaxvq_u8(m) != 0 {
            for off in 0..16 {
                let idx = i.saturating_add(off);
                if let Some(&byte) = bytes.get(idx)
                    && (byte == a || byte == b || byte == c)
                {
                    return Some(idx);
                }
            }
        }
        i = i.saturating_add(16);
    }
    next_any3_swar(bytes, i, a, b, c)
}

fn next_any3_swar(bytes: &[u8], start: usize, a: u8, b: u8, c: u8) -> Option<usize> {
    let mut i = start;
    while let Some(chunk) = bytes.get(i..i.saturating_add(8)) {
        if let Ok(arr) = <[u8; 8]>::try_from(chunk) {
            let word = u64::from_ne_bytes(arr);
            if (swar_has_byte(word, a) | swar_has_byte(word, b) | swar_has_byte(word, c)) != 0 {
                for (off, &byte) in arr.iter().enumerate() {
                    if byte == a || byte == b || byte == c {
                        return Some(i.saturating_add(off));
                    }
                }
            }
            i = i.saturating_add(8);
        } else {
            break;
        }
    }
    let tail = bytes.get(i..)?;
    tail.iter()
        .position(|&byte| byte == a || byte == b || byte == c)
        .map(|off| i.saturating_add(off))
}

#[inline]
fn next_any3(bytes: &[u8], start: usize, a: u8, b: u8, c: u8) -> Option<usize> {
    #[cfg(target_arch = "x86_64")]
    {
        if bytes.len().saturating_sub(start) >= 32 && std::arch::is_x86_feature_detected!("avx2") {
            // SAFETY: AVX2 support verified at runtime above.
            return unsafe { next_any3_avx2(bytes, start, a, b, c) };
        }
    }
    #[cfg(target_arch = "aarch64")]
    {
        if bytes.len().saturating_sub(start) >= 16 {
            // SAFETY: NEON is mandatory on aarch64.
            return unsafe { next_any3_neon(bytes, start, a, b, c) };
        }
    }
    next_any3_swar(bytes, start, a, b, c)
}

#[inline]
fn next_any2(bytes: &[u8], start: usize, a: u8, b: u8) -> Option<usize> {
    next_any3(bytes, start, a, b, a)
}

fn ends_with_alnum_ignore_ascii_case(key: &str, suffix: &str) -> bool {
    let mut iter = key.bytes().rev().filter(u8::is_ascii_alphanumeric);
    for expected in suffix.bytes().rev() {
        let Some(actual) = iter.next() else {
            return false;
        };
        if !actual.eq_ignore_ascii_case(&expected) {
            return false;
        }
    }
    true
}

/// A member name whose value is a credential.
pub fn credential_key(key: &str) -> bool {
    const NAMES: &[&str] = &[
        "password",
        "passwd",
        "passphrase",
        "token",
        "apikey",
        "authorization",
        "secret",
        "privatekey",
        "credential",
        "credentials",
    ];
    let Some(last) = key.bytes().rev().find(u8::is_ascii_alphanumeric) else {
        return false;
    };
    if !matches!(last.to_ascii_lowercase(), b'd' | b'e' | b'n' | b'y' | b't' | b'l' | b's') {
        return false;
    }
    NAMES.iter().any(|name| ends_with_alnum_ignore_ascii_case(key, name))
}

/// A URL that carries a user, a password, a query or a fragment: any of
/// them can hold a bearer token under any name. `bare` reads a text with
/// no scheme as a URL too (a URL setting takes `example.com/page`).
pub fn sensitive_url(text: &str, bare: bool) -> bool {
    let text = text.trim();
    let after = match text.split_once("://") {
        Some((scheme, after))
            if !scheme.is_empty()
                && scheme.chars().all(|c| c.is_ascii_alphanumeric() || "+.-".contains(c)) =>
        {
            after
        }
        _ if bare && !text.is_empty() && !text.contains(char::is_whitespace) => text,
        _ => return false,
    };
    let (authority, rest) = match after.find(['/', '?', '#']) {
        Some(end) => after.split_at_checked(end).unwrap_or((after, "")),
        None => (after, ""),
    };
    authority.contains('@') || rest.contains('?') || rest.contains('#')
}

/// A settings value that must not leave: a URL as above, or anything with a
/// member named like a credential.
pub fn sensitive_value(value: &Value, url_setting: bool) -> bool {
    match value {
        Value::String(text) => sensitive_url(text, url_setting) || first_token(text).is_some(),
        Value::Array(values) => values.iter().any(|value| sensitive_value(value, false)),
        Value::Object(members) => {
            members.iter().any(|(key, value)| credential_key(key) || sensitive_value(value, false))
        }
        _ => false,
    }
}

/// Shortest possible matched token length across all prefixes (`"AKIA"` + 16).
const MIN_TOKEN_LEN: usize = 20;

#[inline]
fn token_run_bytes(body: &[u8]) -> usize {
    body.iter().take_while(|&&b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-').count()
}

/// Match any well-known token prefix anchored on its unique first trigger byte
/// (`b'-'`, `b'_'`, or `b'K'`). Returns `(start, prefix_len, least_body_len, description)`.
#[inline]
fn match_prefix_at_trigger(
    bytes: &[u8],
    pos: usize,
) -> Option<(usize, usize, usize, &'static str)> {
    match *bytes.get(pos)? {
        b'-' => {
            let prev = *bytes.get(pos.checked_sub(1)?)?;
            match prev {
                b'k' => {
                    let start = pos.checked_sub(2)?;
                    (*bytes.get(start)? == b's').then_some((start, 3, 24, "an API key"))
                }
                b'b' | b'p' => {
                    let start = pos.checked_sub(4)?;
                    (bytes.get(start..pos.saturating_sub(1)) == Some(b"xox")).then_some((
                        start,
                        5,
                        20,
                        "a chat token",
                    ))
                }
                _ => None,
            }
        }
        b'_' => {
            let prev = *bytes.get(pos.checked_sub(1)?)?;
            match prev {
                b'p' | b'o' | b's' => {
                    let start = pos.checked_sub(3)?;
                    (bytes.get(start..pos.saturating_sub(1)) == Some(b"gh")).then_some((
                        start,
                        4,
                        30,
                        "a GitHub token",
                    ))
                }
                b'b' => {
                    let start = pos.checked_sub(6)?;
                    (bytes.get(start..start.saturating_add(11)) == Some(b"github_pat_"))
                        .then_some((start, 11, 30, "a GitHub token"))
                }
                _ => None,
            }
        }
        b'K' => {
            let start = pos.checked_sub(1)?;
            (bytes.get(start..start.saturating_add(4)) == Some(b"AKIA")).then_some((
                start,
                4,
                16,
                "a cloud access key",
            ))
        }
        _ => None,
    }
}

/// Single-pass left-to-right token scanner backed by the vectorized `{b'-', b'_', b'K'}`
/// trigger prefilter. Because no prefix contains a trigger byte before its anchor, matches
/// arrive strictly in ascending `start` order with zero overlapping duplicates.
#[inline]
fn scan_tokens(line: &str, mut on_match: impl FnMut(usize, usize, &'static str) -> bool) {
    let bytes = line.as_bytes();
    if bytes.len() < MIN_TOKEN_LEN {
        return;
    }
    let mut cursor = 0usize;
    while let Some(pos) = next_any3(bytes, cursor, b'-', b'_', b'K') {
        if let Some((start, prefix_len, least, what)) = match_prefix_at_trigger(bytes, pos) {
            let glued = start
                .checked_sub(1)
                .and_then(|i| bytes.get(i))
                .is_some_and(u8::is_ascii_alphanumeric);
            let body_start = start.saturating_add(prefix_len);
            if !glued && bytes.len().saturating_sub(body_start) >= least {
                let run = token_run_bytes(bytes.get(body_start..).unwrap_or_default());
                if run >= least {
                    let end = body_start.saturating_add(run);
                    if !on_match(start, end, what) {
                        return;
                    }
                    cursor = end;
                    continue;
                }
            }
        }
        cursor = pos.saturating_add(1);
    }
}

fn first_token(line: &str) -> Option<&'static str> {
    let mut found = None;
    scan_tokens(line, |_, _, what| {
        found = Some(what);
        false
    });
    found
}

fn collect_token_ranges(line: &str, out: &mut Vec<(usize, usize)>) {
    scan_tokens(line, |start, end, _| {
        out.push((start, end));
        true
    });
}

/// Tokens by their well-known prefix in one line: `(start, end, what)`.
/// Deliberately narrow, because a profile save stops on one.
pub fn tokens(line: &str) -> Vec<(usize, usize, &'static str)> {
    let mut found: Vec<(usize, usize, &'static str)> = Vec::new();
    scan_tokens(line, |start, end, what| {
        found.push((start, end, what));
        true
    });
    found
}

/// The first credential in a text meant for sharing: `(line, what)`, the
/// line 1-based.
pub fn find_secret(text: &str) -> Option<(u32, &'static str)> {
    let mut carry = Carry::default();
    let mut scratch = Vec::new();
    for (index, line) in text.lines().enumerate() {
        let number = u32::try_from(index).unwrap_or(u32::MAX).saturating_add(1);
        scratch.clear();
        collect_named_values(line, &mut carry, &mut scratch);
        let named = !scratch.is_empty();
        if line.len() >= 22 && line.contains("-----BEGIN ") && line.contains("PRIVATE KEY") {
            return Some((number, "a private key"));
        }
        if let Some(what) = first_token(line) {
            return Some((number, what));
        }
        if has_userinfo(line) {
            return Some((number, "a user and password in a URL"));
        }
        if named {
            return Some((number, "a value named like a password or token"));
        }
    }
    None
}

#[inline]
fn is_authority_stop_byte(b: u8) -> bool {
    b.is_ascii_whitespace()
        || matches!(
            b,
            b'/' | b'?'
                | b'#'
                | b'"'
                | b'\''
                | b'`'
                | b'<'
                | b'>'
                | b'('
                | b')'
                | b'['
                | b']'
                | b'{'
                | b'}'
                | b'\\'
                | b','
                | b';'
        )
}

#[inline]
fn authority_len(rest: &str) -> usize {
    let bytes = rest.as_bytes();
    for (i, &b) in bytes.iter().enumerate() {
        if b < 0x80 {
            if is_authority_stop_byte(b) {
                return i;
            }
        } else if let Some(ch) = rest.get(i..).and_then(|s| s.chars().next())
            && ch.is_whitespace()
        {
            return i;
        }
    }
    bytes.len()
}

fn has_userinfo(line: &str) -> bool {
    if !line.as_bytes().contains(&b'@') {
        return false;
    }
    for (at, _) in line.match_indices("://") {
        let start = at.saturating_add(3);
        let rest = line.get(start..).unwrap_or_default();
        let authority = rest.get(..authority_len(rest)).unwrap_or_default();
        if authority.rfind('@').is_some_and(|sign| sign > 0) {
            return true;
        }
    }
    false
}

/// The `user:password` of each URL in a line, as byte ranges.
fn collect_userinfo(line: &str, out: &mut Vec<(usize, usize)>) {
    if !line.as_bytes().contains(&b'@') {
        return;
    }
    for (at, _) in line.match_indices("://") {
        let start = at.saturating_add(3);
        let rest = line.get(start..).unwrap_or_default();
        let authority = rest.get(..authority_len(rest)).unwrap_or_default();
        if let Some(sign) = authority.rfind('@')
            && sign > 0
        {
            out.push((start, start.saturating_add(sign)));
        }
    }
}

/// JavaScript's three quotes as ASCII bytes.
#[inline]
fn is_quote_byte(b: u8) -> bool {
    matches!(b, b'"' | b'\'' | b'`')
}

/// The name a value is given to, read backwards from where the value
/// starts: `"apiKey":`, `'apiKey' :`, `apiKey:`, `config.apiKey =`. `None`
/// when what stands before is not a name and a `:` or `=`.
fn name_before(before: &str) -> Option<&str> {
    let before = before.trim_end();
    let named = before.strip_suffix(':').or_else(|| before.strip_suffix('='))?.trim_end();
    if let Some(&quote) = named.as_bytes().last().filter(|&&b| is_quote_byte(b)) {
        // A quoted name: back to the quote that opens it.
        let inner = named.get(..named.len().checked_sub(1)?)?;
        let open = inner.as_bytes().iter().rposition(|&b| b == quote)?;
        return inner.get(open.saturating_add(1)..);
    }
    let name = |c: char| c.is_ascii_alphanumeric() || c == '_' || c == '$';
    let start = named.rfind(|c: char| !name(c)).map_or(0, |at| at.saturating_add(1));
    named.get(start..).filter(|word| !word.is_empty())
}

/// Where the string whose text starts at byte `start` ends, and whether
/// this line closes it. One it does not close reaches the end of the line.
fn string_end(line: &str, start: usize, quote: u8) -> (usize, bool) {
    let bytes = line.as_bytes();
    let mut cursor = start;
    while let Some(hit) = next_any2(bytes, cursor, b'\\', quote) {
        if bytes.get(hit) == Some(&b'\\') {
            // Skipping `hit + 2` skips any ASCII escaped byte and lands inside any
            // multi-byte UTF-8 char whose continuation bytes (`0x80..=0xBF`) can never
            // match ASCII `b'\\'` or `quote`.
            cursor = hit.saturating_add(2);
            if cursor >= bytes.len() {
                break;
            }
        } else {
            return (hit, true);
        }
    }
    (bytes.len(), false)
}

/// What a credential leaves for the line after it.
#[derive(Default)]
struct Carry {
    /// The last thing read was a credential's name and its `:` or `=`: a
    /// formatter may put `"apiKey":` (or a script's `apiKey:`, `token =`)
    /// on one line and the string on the next. Blank and comment lines keep
    /// waiting.
    awaited: bool,
    /// A credential's template literal is still open: every line is its
    /// value until the backtick that closes it.
    open: bool,
}

/// The text of each string whose name is a credential's, as byte ranges
/// inside the quotes. JSON's `"token": "…"`, and what a script writes:
/// `{apiKey: 'x'}`, `{ 'api-key': "x" }`, `const password = \`x\``, with
/// the name and the value on one line or two, and a template literal over
/// as many lines as it runs.
///
/// Every quote is tried as the start of a value, by what stands before it,
/// so no other quote on the line (the apostrophe in a comment's "don't")
/// can hide one. That may mask a little prose; it never shows a value.
fn collect_named_values(line: &str, carry: &mut Carry, found: &mut Vec<(usize, usize)>) {
    let bytes = line.as_bytes();
    // Fast skip: when no multi-line state is active, a line without `:` or `=`
    // can neither have a named value nor open a deferred value for the next line.
    if !carry.open && !carry.awaited && next_any2(bytes, 0, b':', b'=').is_none() {
        return;
    }
    // One string's text from `start`: its range, and where reading goes on.
    // `None` when a template literal runs past the line.
    let mut take = |start: usize, quote: u8, carry: &mut Carry| {
        let (end, closed) = string_end(line, start, quote);
        if end > start {
            found.push((start, end));
        }
        carry.open = !closed && quote == b'`';
        (!carry.open).then_some(end.saturating_add(1))
    };
    let mut from = 0usize;
    let trimmed = line.trim();
    if carry.open {
        match take(0, b'`', carry) {
            Some(after) => from = after,
            None => return,
        }
    } else if carry.awaited && !trimmed.is_empty() && !trimmed.starts_with("//") {
        carry.awaited = false;
        if let Some(&quote) = trimmed.as_bytes().first().filter(|&&b| is_quote_byte(b)) {
            let start = line.len().saturating_sub(line.trim_start().len()).saturating_add(1);
            match take(start, quote, carry) {
                Some(after) => from = after,
                None => return,
            }
        }
    }
    let mut cursor = from;
    while let Some(at) = next_any3(bytes, cursor, b'"', b'\'', b'`') {
        let quote = bytes.get(at).copied().unwrap_or(b'"');
        // Fast reject quotes that cannot follow a `:` or `=`: an ASCII non-whitespace
        // byte other than `:` or `=` right before `at` guarantees `name_before` is `None`.
        let possible_sep = match at.checked_sub(1).and_then(|i| bytes.get(i)) {
            None => false,
            Some(&prev) if prev < 0x80 && !prev.is_ascii_whitespace() => {
                prev == b':' || prev == b'='
            }
            Some(_) => true,
        };
        if !possible_sep
            || !name_before(line.get(..at).unwrap_or_default()).is_some_and(credential_key)
        {
            cursor = at.saturating_add(1);
            continue;
        }
        match take(at.saturating_add(1), quote, carry) {
            Some(after) => cursor = after,
            None => return,
        }
    }
    // A name and its `:` or `=` at the end of this line, with no value yet.
    if trimmed.ends_with([':', '=']) {
        carry.awaited = name_before(line).is_some_and(credential_key);
    }
}

/// Appends one line with each range replaced by the mark directly into `out`.
fn mask_into(out: &mut String, line: &str, ranges: &mut [(usize, usize)]) {
    ranges.sort_unstable();
    let mut at = 0;
    for &(start, end) in ranges.iter() {
        if start < at {
            continue;
        }
        out.push_str(line.get(at..start).unwrap_or_default());
        out.push_str(MARK);
        at = end;
    }
    out.push_str(line.get(at..).unwrap_or_default());
}

/// Any text with its credentials replaced by the mark. Line by line, so a
/// diff of two redacted texts still lines up with the files.
pub fn text(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut in_key = false;
    let mut carry = Carry::default();
    let mut ranges: Vec<(usize, usize)> = Vec::new();
    for line in input.split_inclusive('\n') {
        let (body, ending) = match line.strip_suffix('\n') {
            Some(body) => (body, "\n"),
            None => (line, ""),
        };
        let begins =
            body.len() >= 22 && body.contains("-----BEGIN ") && body.contains("PRIVATE KEY");
        if begins || in_key {
            let ends =
                body.len() >= 20 && body.contains("-----END ") && body.contains("PRIVATE KEY");
            in_key = !ends;
            out.push_str(MARK);
            out.push_str(ending);
            continue;
        }
        ranges.clear();
        collect_named_values(body, &mut carry, &mut ranges);
        collect_userinfo(body, &mut ranges);
        collect_token_ranges(body, &mut ranges);
        if ranges.is_empty() {
            out.push_str(body);
        } else {
            mask_into(&mut out, body, &mut ranges);
        }
        out.push_str(ending);
    }
    out
}

/// The settings file's text for `reader`: each setting whose value is a
/// credential (and, for an agent, each setting only the person may change)
/// reads as the mark, in place, so the file keeps its lines; then the rest
/// goes through [`text`], which covers what no setting's row describes.
pub fn settings(input: &str, reader: Reader) -> String {
    let mut out = input.to_owned();
    if let Ok(file) = jsonc::parse(input) {
        for row in &Schema::embedded().rows {
            let Some(value) = cmux_config::value::value_at(&file, &row.path) else { continue };
            let private = reader == Reader::Agent && !row.agent_settable;
            if (private || sensitive_value(value, matches!(row.kind, Kind::Url)))
                && let Ok(masked) = jsonc::set(&out, &row.path, &json!(MARK))
            {
                out = masked;
            }
        }
    }
    text(&out)
}

#[cfg(test)]
#[path = "redact_tests.rs"]
mod tests;
