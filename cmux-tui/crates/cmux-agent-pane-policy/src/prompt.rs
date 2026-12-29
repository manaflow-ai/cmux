//! The presentation and answer rules for an acpmux permission prompt.
//!
//! These are deliberately kept beside the pane policy so every host shows and
//! answers the same request. The input is untrusted JSON from a daemon; a
//! malformed or missing value returns `None` and the FFI caller reports an
//! invalid request rather than widening what can be answered.

use regex::Regex;
use serde_json::{Map, Value, json};
use std::borrow::Cow;
use std::sync::LazyLock;
use unicode_segmentation::UnicodeSegmentation;

pub const REDACTED: &str = "[redacted]";
const SCRUB_WINDOW: usize = 16 * 1024;

static WHOLE: LazyLock<Result<Vec<Regex>, regex::Error>> = LazyLock::new(|| {
    [
        r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z0-9 ]*PRIVATE KEY-----|$)",
        r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}",
        r"\b(sk|pk|rk)-[A-Za-z0-9_-]{16,}",
        r"\b(ghp|gho|ghs|ghu|ghr)_[A-Za-z0-9]{20,}",
        r"\bgithub_pat_[A-Za-z0-9_]{20,}",
        r"\bglpat-[A-Za-z0-9_-]{16,}",
        r"\bxox[abposr]-[A-Za-z0-9-]{10,}",
        r"\b(AKIA|ASIA)[0-9A-Z]{16}\b",
        r"\bAIza[0-9A-Za-z_-]{30,}",
        r"\bnpm_[A-Za-z0-9]{30,}",
        r"(?i)\b[a-z][a-z0-9+.-]*://[^\s/:@]+:[^\s/@]+@",
    ]
    .into_iter()
    .map(Regex::new)
    .collect()
});

static BEARER: LazyLock<Result<Regex, regex::Error>> =
    LazyLock::new(|| Regex::new(r#"(?i)(\b(?:bearer|basic)\s+)([^\s"',;]{4,})"#));
static VALUED: LazyLock<Result<Regex, regex::Error>> = LazyLock::new(|| {
    Regex::new(
        r##"(?i)(\b[a-z0-9_.-]*(?:api[_-]?key|token|secret|passw(?:or)?d|pwd|credential|auth(?:orization)?)[a-z0-9_.-]*["']?\s*[:=]\s*["']?)([^\s"',;]{4,})"##,
    )
});

#[inline]
fn apply_replace<'a>(current: Cow<'a, str>, rule: &Regex, replacement: &str) -> Cow<'a, str> {
    match current {
        Cow::Borrowed(s) => rule.replace_all(s, replacement),
        Cow::Owned(s) => match rule.replace_all(&s, replacement) {
            Cow::Borrowed(_) => Cow::Owned(s),
            Cow::Owned(replaced) => Cow::Owned(replaced),
        },
    }
}

#[inline]
fn apply_no_expand<'a>(current: Cow<'a, str>, rule: &Regex, replacement: &str) -> Cow<'a, str> {
    match current {
        Cow::Borrowed(s) => rule.replace_all(s, regex::NoExpand(replacement)),
        Cow::Owned(s) => match rule.replace_all(&s, regex::NoExpand(replacement)) {
            Cow::Borrowed(_) => Cow::Owned(s),
            Cow::Owned(replaced) => Cow::Owned(replaced),
        },
    }
}

#[inline]
fn whole_pattern_may_match(index: usize, text: &str) -> bool {
    let bytes = text.as_bytes();
    match index {
        0 => text.contains("-----BEGIN "),
        1 => text.contains("eyJ"),
        2 => bytes.len() >= 19 && bytes.windows(3).any(|w| matches!(w, b"sk-" | b"pk-" | b"rk-")),
        3 => {
            bytes.len() >= 24
                && bytes
                    .windows(4)
                    .any(|w| matches!(w, b"ghp_" | b"gho_" | b"ghs_" | b"ghu_" | b"ghr_"))
        }
        4 => text.contains("github_pat_"),
        5 => text.contains("glpat-"),
        6 => text.contains("xox"),
        7 => bytes.len() >= 20 && bytes.windows(4).any(|w| matches!(w, b"AKIA" | b"ASIA")),
        8 => text.contains("AIza"),
        9 => text.contains("npm_"),
        10 => bytes.contains(&b'@') && text.contains("://"),
        _ => true,
    }
}

#[inline]
fn has_bearer_or_basic_hint(bytes: &[u8]) -> bool {
    bytes.windows(5).any(|w| w.eq_ignore_ascii_case(b"basic") || w.eq_ignore_ascii_case(b"beare"))
}

pub fn scrub(text: &str, prefix: bool) -> String {
    if text.is_empty() {
        return String::new();
    }
    let slice = if !prefix || text.len() <= SCRUB_WINDOW {
        text
    } else if text.is_ascii() && !text.as_bytes().contains(&b'\r') {
        text.get(..SCRUB_WINDOW).unwrap_or(text)
    } else {
        match text.grapheme_indices(true).nth(SCRUB_WINDOW) {
            Some((end, _)) => text.get(..end).unwrap_or(text),
            None => text,
        }
    };
    let (Ok(whole), Ok(bearer), Ok(valued)) = (&*WHOLE, &*BEARER, &*VALUED) else {
        // A malformed pattern must never disclose the text it failed to scrub.
        return REDACTED.to_owned();
    };
    let mut out = Cow::Borrowed(slice);
    for (index, pattern) in whole.iter().enumerate() {
        if whole_pattern_may_match(index, out.as_ref()) {
            out = apply_no_expand(out, pattern, REDACTED);
        }
    }
    if has_bearer_or_basic_hint(out.as_bytes()) {
        out = apply_replace(out, bearer, "${1}[redacted]");
    }
    if out.as_bytes().iter().any(|&b| b == b':' || b == b'=') {
        out = apply_replace(out, valued, "${1}[redacted]");
    }
    out.into_owned()
}

#[inline]
fn is_invisible_scalar(n: u32) -> bool {
    matches!(
        n,
        0x061c
            | 0x180e
            | 0x200b..=0x200f
            | 0x202a..=0x202e
            | 0x2060..=0x2064
            | 0x2066..=0x2069
            | 0xfeff
    )
}

pub fn visible(text: &str) -> String {
    const HEX: [u8; 16] = *b"0123456789ABCDEF";
    if text.is_ascii() {
        return text.to_owned();
    }
    let mut out: Option<String> = None;
    let mut start = 0usize;
    for (idx, c) in text.char_indices() {
        let n = u32::from(c);
        if !is_invisible_scalar(n) {
            continue;
        }
        let buf = out.get_or_insert_with(|| String::with_capacity(text.len() + 16));
        if start < idx
            && let Some(clean) = text.get(start..idx)
        {
            buf.push_str(clean);
        }
        let tag = [
            b'<',
            b'U',
            b'+',
            HEX.get(((n >> 12) & 0xf) as usize).copied().unwrap_or(b'0'),
            HEX.get(((n >> 8) & 0xf) as usize).copied().unwrap_or(b'0'),
            HEX.get(((n >> 4) & 0xf) as usize).copied().unwrap_or(b'0'),
            HEX.get((n & 0xf) as usize).copied().unwrap_or(b'0'),
            b'>',
        ];
        if let Ok(s) = std::str::from_utf8(&tag) {
            buf.push_str(s);
        }
        start = idx + c.len_utf8();
    }
    match out {
        None => text.to_owned(),
        Some(mut buf) => {
            if start < text.len()
                && let Some(tail) = text.get(start..)
            {
                buf.push_str(tail);
            }
            buf
        }
    }
}

fn compact_json(value: &Value) -> String {
    // serde_json's default map representation is ordered in this crate, as is
    // Foundation's `.sortedKeys` serialization used by the Swift host.
    serde_json::to_string(value).unwrap_or_default()
}

fn push_shell_quoted(out: &mut String, word: &str) {
    let plain = !word.is_empty()
        && word.bytes().all(|b| {
            b.is_ascii_alphanumeric()
                || matches!(b, b'-' | b'_' | b'.' | b'/' | b'=' | b':' | b',' | b'+' | b'@' | b'%')
        });
    if plain {
        out.push_str(word);
        return;
    }
    out.push('\'');
    let mut start = 0usize;
    for (idx, &b) in word.as_bytes().iter().enumerate() {
        if b == b'\'' {
            if let Some(chunk) = word.get(start..idx) {
                out.push_str(chunk);
            }
            out.push_str("'\\''");
            start = idx + 1;
        }
    }
    if let Some(tail) = word.get(start..) {
        out.push_str(tail);
    }
    out.push('\'');
}

pub fn shown_command(value: Option<&Value>) -> Option<String> {
    let value = value?;
    match value {
        Value::String(text) => Some(text.clone()),
        Value::Array(parts) if parts.iter().all(Value::is_string) => {
            let cap: usize = parts.iter().map(|p| p.as_str().map_or(0, str::len) + 1).sum();
            let mut out = String::with_capacity(cap);
            for (i, part) in parts.iter().enumerate() {
                if i > 0 {
                    out.push(' ');
                }
                push_shell_quoted(&mut out, part.as_str().unwrap_or_default());
            }
            Some(out)
        }
        _ => Some(compact_json(value)),
    }
}

pub fn cut(text: &str, limit: usize) -> String {
    if text.len() <= limit {
        return text.to_owned();
    }
    if limit == 0 {
        return String::new();
    }
    let keep = limit.saturating_sub(1);
    if text.is_ascii() && !text.as_bytes().contains(&b'\r') {
        let head = text.get(..keep).unwrap_or(text);
        let mut out = String::with_capacity(head.len().saturating_add('…'.len_utf8()));
        out.push_str(head);
        out.push('…');
        return out;
    }
    let mut indices = text.grapheme_indices(true);
    let cut_at = indices.nth(keep).map(|(idx, _)| idx);
    // If there is a cluster past `limit` (i.e. at least `limit + 1` clusters), truncate.
    if cut_at.is_some() && indices.next().is_some() {
        let head = cut_at.and_then(|end| text.get(..end)).unwrap_or(text);
        let mut out = String::with_capacity(head.len().saturating_add('…'.len_utf8()));
        out.push_str(head);
        out.push('…');
        out
    } else {
        text.to_owned()
    }
}

pub fn input_summary(input: &Map<String, Value>) -> Option<Value> {
    let env = input.iter().find(|(key, _)| key.eq_ignore_ascii_case("env"));
    // Swift treats every env value except an empty object as hidden input.
    let mut truncated = env.is_some_and(|(_, value)| !value.as_object().is_some_and(Map::is_empty));
    let mut shown: Vec<(&String, &Value)> = input
        .iter()
        .filter(|(key, _)| !key.eq_ignore_ascii_case("env") && key.as_str() != "command")
        .collect();
    shown.sort_by(|(a, _), (b, _)| {
        (a.as_str() != "cwd", a.as_str()).cmp(&(b.as_str() != "cwd", b.as_str()))
    });
    if shown.len() > 8 {
        truncated = true;
    }

    let mut fields = Map::new();
    for (key, value) in shown.iter().take(8) {
        let raw = value.as_str().map(str::to_owned).unwrap_or_else(|| compact_json(value));
        let scrubbed = scrub(&raw, false);
        if scrubbed != raw {
            truncated = true;
        }
        let text = visible(&scrubbed);
        if crate::page_request::graphemes(key) > 40 || crate::page_request::graphemes(&text) > 200 {
            truncated = true;
        }
        fields.insert(cut(&visible(key), 40), Value::String(cut(&text, 200)));
    }
    if fields.len() < shown.len().min(8) {
        truncated = true;
    }
    if fields.is_empty() && !truncated {
        None
    } else {
        Some(json!({"fields": fields, "truncated": truncated}))
    }
}

fn option_id(offered: &[Value], kinds: &[&str]) -> Option<String> {
    // Swift's [[String: Any]] cast rejects the entire list when any entry
    // is not an object. Never recover an allow from a malformed list.
    if !offered.iter().all(Value::is_object) {
        return None;
    }
    for &kind in kinds {
        let mut unique: Option<&Map<String, Value>> = None;
        let mut multiple = false;
        for option in offered.iter().filter_map(Value::as_object) {
            if option.get("kind").and_then(Value::as_str) == Some(kind) {
                if unique.is_some() {
                    multiple = true;
                    break;
                }
                unique = Some(option);
            }
        }
        if !multiple
            && let Some(matched) = unique
            && let Some(id) = matched.get("optionId").and_then(Value::as_str)
        {
            return Some(id.to_owned());
        }
    }
    None
}

pub fn once_option(allow: bool, offered: &[Value]) -> Option<String> {
    option_id(offered, &[if allow { "allow_once" } else { "reject_once" }])
}

pub fn always_option(offered: &[Value]) -> Option<String> {
    option_id(offered, &["allow_always"])
}

pub fn option(allow: bool, offered: &[Value]) -> Option<String> {
    if allow {
        option_id(offered, &["allow_once"])
    } else {
        option_id(offered, &["reject_once", "reject_always"])
    }
}

fn request_tool(request: &Map<String, Value>) -> Option<&Map<String, Value>> {
    request.get("toolCall").and_then(Value::as_object)
}

pub fn question(request: &Map<String, Value>) -> Option<&Map<String, Value>> {
    request_tool(request)
        .and_then(|tool| tool.get("_meta"))
        .and_then(Value::as_object)
        .and_then(|meta| meta.get("acpmux"))
        .and_then(Value::as_object)
        .and_then(|acpmux| acpmux.get("question"))
        .and_then(Value::as_object)
}

pub fn is_question(request: &Map<String, Value>) -> bool {
    let Some(tool) = request_tool(request) else { return false };
    let Some(meta) = tool.get("_meta").and_then(Value::as_object) else { return false };
    meta.get("acpmux")
        .and_then(Value::as_object)
        .and_then(|acpmux| acpmux.get("question"))
        .is_some()
        || meta
            .get("claude")
            .and_then(Value::as_object)
            .and_then(|claude| claude.get("tool"))
            .and_then(Value::as_str)
            == Some("AskUserQuestion")
}

pub fn is_tool_permission(request: &Map<String, Value>) -> bool {
    let offered =
        request.get("options").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
    !is_question(request) && option(true, offered).is_some() && option(false, offered).is_some()
}

pub fn summary(request: &Map<String, Value>) -> String {
    let Some(call) = request_tool(request) else { return String::new() };
    let input = call.get("rawInput").and_then(Value::as_object);
    let title_line = call.get("title").and_then(Value::as_str).and_then(|title| {
        let s = visible(&scrub(title, false));
        let t = s.trim();
        if t.is_empty() {
            None
        } else if t.len() == s.len() {
            Some(s)
        } else {
            Some(t.to_owned())
        }
    });
    let cmd_line = input.and_then(|input| shown_command(input.get("command"))).and_then(|cmd| {
        let s = visible(&scrub(&cmd, false));
        let t = s.trim();
        if t.is_empty() {
            None
        } else if t.len() == s.len() {
            Some(s)
        } else {
            Some(t.to_owned())
        }
    });
    match (title_line, cmd_line) {
        (None, None) => String::new(),
        (Some(a), None) | (None, Some(a)) => cut(&a, 300),
        (Some(a), Some(b)) if a == b => cut(&a, 300),
        (Some(mut a), Some(b)) => {
            a.reserve(1 + b.len());
            a.push('\n');
            a.push_str(&b);
            cut(&a, 300)
        }
    }
}

pub fn read(request: &Value) -> Option<Value> {
    let request = request.as_object()?;
    let question = question(request).cloned().map(Value::Object);
    Some(json!({
        "question": question,
        "is_question": is_question(request),
        "is_tool_permission": is_tool_permission(request),
        "summary": summary(request),
    }))
}

#[cfg(test)]
#[path = "prompt_tests.rs"]
mod tests;
