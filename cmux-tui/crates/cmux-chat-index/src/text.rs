use std::sync::LazyLock;

use memchr::memmem;
use serde_json::Value;

const TITLE_MAX: usize = 120;
/// Prefix window large enough to hold > TITLE_MAX 4-byte UTF-8 chars plus `<cmux-` guard margin.
const PREFIX_PROBE_BYTES: usize = 512;

static CMUX_CTX_FINDER: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(b"<cmux-"));

/// `text` up to the first client context element (`<cmux-…-context>`, such as the hidden
/// workspace context of a Cmd-I chat, cx-ihyx2): a harness may store it right after the
/// person's text with no break (Codex), and it is never the person's words.
pub fn without_client_context(text: &str) -> &str {
    let bytes = text.as_bytes();
    let mut from = 0usize;
    while let Some(rel) = CMUX_CTX_FINDER.find(bytes.get(from..).unwrap_or_default()) {
        let at = from.saturating_add(rel);
        let name_start = at.saturating_add(1);
        let Some(end) = memchr::memchr(b'>', bytes.get(name_start..).unwrap_or_default()) else {
            // No closing `>` anywhere after `at`, so no later `<cmux-` tag can close either.
            break;
        };
        if let Some(tag) = text.get(name_start..name_start.saturating_add(end))
            && tag.ends_with("-context")
            && !tag.contains(char::is_whitespace)
        {
            return text.get(..at).unwrap_or(text);
        }
        from = name_start;
    }
    text
}

#[inline]
fn cap_title_line(line: &str) -> String {
    if line.len() <= TITLE_MAX {
        return line.to_owned();
    }
    if line.as_bytes().get(..TITLE_MAX).is_some_and(|head| head.is_ascii()) {
        let prefix = line.get(..TITLE_MAX - 1).unwrap_or_default();
        let mut cut = String::with_capacity(prefix.len().saturating_add('…'.len_utf8()));
        cut.push_str(prefix);
        cut.push('…');
        return cut;
    }
    let mut indices = line.char_indices();
    if let Some((cut_at, ch)) = indices.nth(TITLE_MAX - 1)
        && cut_at.saturating_add(ch.len_utf8()) < line.len()
    {
        let prefix = line.get(..cut_at).unwrap_or_default();
        let mut cut = String::with_capacity(prefix.len().saturating_add('…'.len_utf8()));
        cut.push_str(prefix);
        cut.push('…');
        return cut;
    }
    line.to_owned()
}

/// Floor a byte offset to a valid UTF-8 char boundary in `s`.
#[inline]
fn floor_char_boundary(s: &str, mut idx: usize) -> usize {
    if idx >= s.len() {
        return s.len();
    }
    while idx > 0 && !s.is_char_boundary(idx) {
        idx = idx.saturating_sub(1);
    }
    idx
}

/// Fast O(120) prefix path for long texts: inspects at most the first 512 bytes of
/// the first non-empty line, avoiding full-string scans for `<cmux-` and `\n` when
/// the title is already completely determined by that prefix.
fn title_line_long_fast(text: &str) -> Option<Option<String>> {
    // Advance past leading whitespace (including empty lines). Since `<` is non-whitespace,
    // no `<cmux-` tag can occur before `start`.
    let trimmed_start = text.trim_start();
    if trimmed_start.is_empty() {
        return Some(None);
    }
    let probe_end = floor_char_boundary(trimmed_start, PREFIX_PROBE_BYTES);
    let probe = trimmed_start.get(..probe_end)?;
    if let Some(nl) = memchr::memchr(b'\n', probe.as_bytes()) {
        // Entire first non-empty line fits inside `probe`.
        let raw_line = probe.get(..nl)?;
        let line = raw_line.strip_suffix('\r').unwrap_or(raw_line);
        if CMUX_CTX_FINDER.find(line.as_bytes()).is_some() {
            return None;
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            return None;
        }
        return Some(Some(cap_title_line(trimmed)));
    }
    // No `\n` in the first 512 bytes. Keep a 5-byte guard so `<cmux-` cannot start
    // across the end of `safe_probe`.
    if CMUX_CTX_FINDER.find(probe.as_bytes()).is_some() {
        return None;
    }
    let safe_end = floor_char_boundary(probe, probe.len().saturating_sub(5));
    let safe_probe = probe.get(..safe_end)?.trim_end();
    if safe_probe.len() <= TITLE_MAX {
        return None;
    }
    // Fast ASCII check: >= TITLE_MAX + 1 ASCII bytes -> guaranteed > TITLE_MAX chars.
    if safe_probe.as_bytes().get(..=TITLE_MAX).is_some_and(|head| head.is_ascii()) {
        let prefix = safe_probe.get(..TITLE_MAX - 1).unwrap_or_default();
        let mut cut = String::with_capacity(prefix.len().saturating_add('…'.len_utf8()));
        cut.push_str(prefix);
        cut.push('…');
        return Some(Some(cut));
    }
    let mut indices = safe_probe.char_indices();
    if let Some((cut_at, ch)) = indices.nth(TITLE_MAX - 1)
        && cut_at.saturating_add(ch.len_utf8()) < safe_probe.len()
    {
        let prefix = safe_probe.get(..cut_at).unwrap_or_default();
        let mut cut = String::with_capacity(prefix.len().saturating_add('…'.len_utf8()));
        cut.push_str(prefix);
        cut.push('…');
        return Some(Some(cut));
    }
    None
}

/// The first non-empty line of `text` without its client context, trimmed, at most 120
/// characters.
pub fn title_line(text: &str) -> Option<String> {
    if text.len() > PREFIX_PROBE_BYTES
        && let Some(fast) = title_line_long_fast(text)
    {
        return fast;
    }
    let line = without_client_context(text).lines().map(str::trim).find(|line| !line.is_empty())?;
    Some(cap_title_line(line))
}

/// A non-empty string field as a title line.
pub(crate) fn title_field(value: Option<&Value>) -> Option<String> {
    value.and_then(Value::as_str).and_then(title_line)
}

/// The typed text of a prompt from a borrowed string slice, without allocating a clone.
pub(crate) fn prompt_str(text: &str) -> Option<String> {
    let trimmed = text.trim();
    if trimmed.is_empty() || trimmed.starts_with('<') {
        return None;
    }
    title_line(trimmed)
}

/// The typed text of a prompt: a string, or the text parts of a content list.
/// None for tool results and for context a harness injects in `<tags>`.
pub(crate) fn prompt_text(content: &Value) -> Option<String> {
    match content {
        Value::String(text) => prompt_str(text),
        Value::Array(parts) => {
            if parts
                .iter()
                .any(|part| part.get("type").and_then(Value::as_str) == Some("tool_result"))
            {
                return None;
            }
            for part in parts {
                if matches!(
                    part.get("type").and_then(Value::as_str),
                    Some("text" | "input_text") | None
                ) && let Some(text) = part.get("text").and_then(Value::as_str)
                    && !text.trim().is_empty()
                {
                    return prompt_str(text);
                }
            }
            None
        }
        _ => None,
    }
}
