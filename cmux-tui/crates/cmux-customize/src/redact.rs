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

const TOKEN_PREFIXES: &[(&str, usize, &str)] = &[
    ("sk-", 24, "an API key"),
    ("ghp_", 30, "a GitHub token"),
    ("gho_", 30, "a GitHub token"),
    ("ghs_", 30, "a GitHub token"),
    ("github_pat_", 30, "a GitHub token"),
    ("xoxb-", 20, "a chat token"),
    ("xoxp-", 20, "a chat token"),
    ("AKIA", 16, "a cloud access key"),
];

/// Shortest possible matched token length across [`TOKEN_PREFIXES`] (`"AKIA"` + 16).
const MIN_TOKEN_LEN: usize = 20;

fn token_run(body: &str) -> usize {
    body.bytes().take_while(|&b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-').count()
}

fn first_token(line: &str) -> Option<&'static str> {
    if line.len() < MIN_TOKEN_LEN {
        return None;
    }
    let mut best: Option<(usize, &'static str)> = None;
    for &(prefix, least, what) in TOKEN_PREFIXES {
        if line.len() < prefix.len() + least {
            continue;
        }
        for (start, _) in line.match_indices(prefix) {
            if best.is_some_and(|(best_start, _)| start >= best_start) {
                break;
            }
            if line
                .as_bytes()
                .get(..start)
                .and_then(|b| b.last())
                .is_some_and(u8::is_ascii_alphanumeric)
            {
                continue;
            }
            let body = line.get(start + prefix.len()..).unwrap_or_default();
            if token_run(body) >= least {
                best = Some((start, what));
                break;
            }
        }
    }
    best.map(|(_, what)| what)
}

fn collect_token_ranges(line: &str, out: &mut Vec<(usize, usize)>) {
    if line.len() < MIN_TOKEN_LEN {
        return;
    }
    let base = out.len();
    for &(prefix, least, _) in TOKEN_PREFIXES {
        if line.len() < prefix.len() + least {
            continue;
        }
        for (start, _) in line.match_indices(prefix) {
            if line
                .as_bytes()
                .get(..start)
                .and_then(|b| b.last())
                .is_some_and(u8::is_ascii_alphanumeric)
            {
                continue;
            }
            let body = line.get(start + prefix.len()..).unwrap_or_default();
            let run = token_run(body);
            let end = start + prefix.len() + run;
            let inside = out
                .get(base..)
                .is_some_and(|added| added.iter().any(|(from, to)| start >= *from && start < *to));
            if run >= least && !inside {
                out.push((start, end));
            }
        }
    }
}

/// Tokens by their well-known prefix in one line: `(start, end, what)`.
/// Deliberately narrow, because a profile save stops on one.
pub fn tokens(line: &str) -> Vec<(usize, usize, &'static str)> {
    if line.len() < MIN_TOKEN_LEN {
        return Vec::new();
    }
    let mut found: Vec<(usize, usize, &'static str)> = Vec::new();
    for &(prefix, least, what) in TOKEN_PREFIXES {
        if line.len() < prefix.len() + least {
            continue;
        }
        for (start, _) in line.match_indices(prefix) {
            if line
                .as_bytes()
                .get(..start)
                .and_then(|b| b.last())
                .is_some_and(u8::is_ascii_alphanumeric)
            {
                continue;
            }
            let body = line.get(start + prefix.len()..).unwrap_or_default();
            let run = token_run(body);
            let end = start + prefix.len() + run;
            let inside = found.iter().any(|(from, to, _)| start >= *from && start < *to);
            if run >= least && !inside {
                found.push((start, end, what));
            }
        }
    }
    found.sort_by_key(|(start, ..)| *start);
    found
}

/// The first credential in a text meant for sharing: `(line, what)`, the
/// line 1-based.
pub fn find_secret(text: &str) -> Option<(u32, &'static str)> {
    let mut carry = Carry::default();
    let mut scratch = Vec::new();
    for (index, line) in text.lines().enumerate() {
        let number = index as u32 + 1;
        scratch.clear();
        collect_named_values(line, &mut carry, &mut scratch);
        let named = !scratch.is_empty();
        if line.contains("-----BEGIN ") && line.contains("PRIVATE KEY") {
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

fn has_userinfo(line: &str) -> bool {
    if !line.contains('@') {
        return false;
    }
    for (at, _) in line.match_indices("://") {
        let start = at + 3;
        let rest = line.get(start..).unwrap_or_default();
        let run: usize = rest
            .chars()
            .take_while(|c| !c.is_whitespace() && !"/?#\"'`<>()[]{}\\,;".contains(*c))
            .map(char::len_utf8)
            .sum();
        let authority = rest.get(..run).unwrap_or_default();
        if authority.rfind('@').is_some_and(|sign| sign > 0) {
            return true;
        }
    }
    false
}

/// The `user:password` of each URL in a line, as byte ranges.
fn collect_userinfo(line: &str, out: &mut Vec<(usize, usize)>) {
    if !line.contains('@') {
        return;
    }
    for (at, _) in line.match_indices("://") {
        let start = at + 3;
        let rest = line.get(start..).unwrap_or_default();
        let run: usize = rest
            .chars()
            .take_while(|c| !c.is_whitespace() && !"/?#\"'`<>()[]{}\\,;".contains(*c))
            .map(char::len_utf8)
            .sum();
        let authority = rest.get(..run).unwrap_or_default();
        if let Some(sign) = authority.rfind('@')
            && sign > 0
        {
            out.push((start, start + sign));
        }
    }
}

/// JavaScript's three quotes.
const QUOTES: [char; 3] = ['"', '\'', '`'];

/// The name a value is given to, read backwards from where the value
/// starts: `"apiKey":`, `'apiKey' :`, `apiKey:`, `config.apiKey =`. `None`
/// when what stands before is not a name and a `:` or `=`.
fn name_before(before: &str) -> Option<&str> {
    let before = before.trim_end();
    let named = before.strip_suffix(':').or_else(|| before.strip_suffix('='))?.trim_end();
    if let Some(quote) = named.chars().next_back().filter(|c| QUOTES.contains(c)) {
        // A quoted name: back to the quote that opens it.
        let inner = named.get(..named.len() - 1)?;
        return inner.get(inner.rfind(quote)? + 1..);
    }
    let name = |c: char| c.is_ascii_alphanumeric() || c == '_' || c == '$';
    let start = named.rfind(|c: char| !name(c)).map_or(0, |at| at + 1);
    named.get(start..).filter(|word| !word.is_empty())
}

/// Where the string whose text starts at byte `start` ends, and whether
/// this line closes it. One it does not close reaches the end of the line.
fn string_end(line: &str, start: usize, quote: char) -> (usize, bool) {
    let mut escaped = false;
    for (at, c) in line.get(start..).unwrap_or_default().char_indices() {
        match c {
            _ if escaped => escaped = false,
            '\\' => escaped = true,
            c if c == quote => return (start + at, true),
            _ => {}
        }
    }
    (line.len(), false)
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
    // One string's text from `start`: its range, and where reading goes on.
    // `None` when a template literal runs past the line.
    let mut take = |start: usize, quote: char, carry: &mut Carry| {
        let (end, closed) = string_end(line, start, quote);
        if end > start {
            found.push((start, end));
        }
        carry.open = !closed && quote == '`';
        (!carry.open).then_some(end + 1)
    };
    let mut from = 0;
    let trimmed = line.trim();
    if carry.open {
        match take(0, '`', carry) {
            Some(after) => from = after,
            None => return,
        }
    } else if carry.awaited && !trimmed.is_empty() && !trimmed.starts_with("//") {
        carry.awaited = false;
        if let Some(quote) = trimmed.chars().next().filter(|c| QUOTES.contains(c)) {
            let start = line.len() - line.trim_start().len() + quote.len_utf8();
            match take(start, quote, carry) {
                Some(after) => from = after,
                None => return,
            }
        }
    }
    for (at, c) in line.char_indices() {
        if at < from || !QUOTES.contains(&c) {
            continue;
        }
        if !name_before(line.get(..at).unwrap_or_default()).is_some_and(credential_key) {
            continue;
        }
        match take(at + c.len_utf8(), c, carry) {
            Some(after) => from = after,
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
        let begins = body.contains("-----BEGIN ") && body.contains("PRIVATE KEY");
        let ends = body.contains("-----END ") && body.contains("PRIVATE KEY");
        if begins || in_key {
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
