//! What a tool can do, and the policy it starts with (threat model T11).

use serde_json::Value;

/// What a tool does to the world.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum ToolKind {
    /// Only reads (`readOnlyHint: true`, or a read-like name and no hint
    /// saying otherwise).
    Read,
    /// Changes data.
    Write,
    /// Deletes or cannot be undone (`destructiveHint: true`, or a
    /// delete-like name).
    Destructive,
}

/// Whether a call runs without asking.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Policy {
    Always,
    Ask,
    Never,
}

#[inline]
fn is_read_verb(word: &[u8]) -> bool {
    let first = word.first().copied().unwrap_or(0) | 0x20;
    match word.len() {
        3 => word.eq_ignore_ascii_case(b"get"),
        4 => match first {
            b'l' => word.eq_ignore_ascii_case(b"list"),
            b'r' => word.eq_ignore_ascii_case(b"read"),
            b'f' => word.eq_ignore_ascii_case(b"find"),
            b'v' => word.eq_ignore_ascii_case(b"view"),
            b's' => word.eq_ignore_ascii_case(b"show"),
            _ => false,
        },
        5 => match first {
            b'f' => word.eq_ignore_ascii_case(b"fetch"),
            b'q' => word.eq_ignore_ascii_case(b"query"),
            _ => false,
        },
        6 => word.eq_ignore_ascii_case(b"search"),
        8 => word.eq_ignore_ascii_case(b"describe"),
        _ => false,
    }
}

#[inline]
fn is_destructive_verb(word: &[u8]) -> bool {
    let first = word.first().copied().unwrap_or(0) | 0x20;
    match word.len() {
        4 => word.eq_ignore_ascii_case(b"drop"),
        5 => word.eq_ignore_ascii_case(b"purge"),
        6 => match first {
            b'd' => word.eq_ignore_ascii_case(b"delete"),
            b'r' => word.eq_ignore_ascii_case(b"remove") || word.eq_ignore_ascii_case(b"revoke"),
            b'c' => word.eq_ignore_ascii_case(b"cancel"),
            _ => false,
        },
        7 => match first {
            b'd' => word.eq_ignore_ascii_case(b"destroy"),
            b'a' => word.eq_ignore_ascii_case(b"archive"),
            _ => false,
        },
        _ => false,
    }
}

/// Scans words of a tool name (`create_issue`, `createIssue`, `issues.create`)
/// without allocating, returning `(has_destructive_verb, first_word_is_read_verb)`.
fn scan_verbs(name: &str) -> (bool, bool) {
    let mut first_seen = false;
    let mut first_is_read = false;

    if name.is_ascii() {
        let bytes = name.as_bytes();
        let mut start = 0usize;
        let mut in_word = false;
        for (i, &b) in bytes.iter().enumerate() {
            let is_sep = matches!(b, b'_' | b'-' | b'.' | b'/');
            let is_upper = b.is_ascii_uppercase();
            if is_sep || is_upper {
                if in_word {
                    if let Some(word) = bytes.get(start..i) {
                        if !first_seen {
                            first_seen = true;
                            first_is_read = is_read_verb(word);
                        }
                        if is_destructive_verb(word) {
                            return (true, first_is_read);
                        }
                    }
                    in_word = false;
                }
                if is_upper {
                    start = i;
                    in_word = true;
                }
            } else if !in_word {
                start = i;
                in_word = true;
            }
        }
        if in_word && let Some(word) = bytes.get(start..) {
            if !first_seen {
                first_is_read = is_read_verb(word);
            }
            if is_destructive_verb(word) {
                return (true, first_is_read);
            }
        }
        return (false, first_is_read);
    }

    // Unicode fallback using a fixed stack buffer (all verbs are <= 8 ASCII bytes).
    let mut buf = [0u8; 16];
    let mut len = 0usize;
    let mut has_chars = false;
    let mut overflow = false;

    let mut finish_word =
        |buf: &[u8; 16], len: &mut usize, has_chars: &mut bool, overflow: &mut bool| -> bool {
            if !*has_chars {
                return false;
            }
            let word = if *overflow { None } else { buf.get(..*len) };
            *len = 0;
            *has_chars = false;
            *overflow = false;
            if !first_seen {
                first_seen = true;
                first_is_read = word.is_some_and(is_read_verb);
            }
            word.is_some_and(is_destructive_verb)
        };

    for c in name.chars() {
        let is_sep = matches!(c, '_' | '-' | '.' | '/');
        let is_upper = c.is_uppercase();
        if is_sep || is_upper {
            if finish_word(&buf, &mut len, &mut has_chars, &mut overflow) {
                return (true, first_is_read);
            }
            if is_upper {
                has_chars = true;
                for lc in c.to_lowercase() {
                    let mut tmp = [0u8; 4];
                    let encoded = lc.encode_utf8(&mut tmp).as_bytes();
                    let end = len.saturating_add(encoded.len());
                    if let Some(dst) = buf.get_mut(len..end) {
                        dst.copy_from_slice(encoded);
                        len = end;
                    } else {
                        overflow = true;
                    }
                }
            }
        } else {
            has_chars = true;
            let mut tmp = [0u8; 4];
            let encoded = c.encode_utf8(&mut tmp).as_bytes();
            let end = len.saturating_add(encoded.len());
            if let Some(dst) = buf.get_mut(len..end) {
                dst.copy_from_slice(encoded);
                len = end;
            } else {
                overflow = true;
            }
        }
    }
    if finish_word(&buf, &mut len, &mut has_chars, &mut overflow) {
        return (true, first_is_read);
    }
    (false, first_is_read)
}

/// The kind of a tool from its MCP annotations, then its name. A server's
/// annotations are hints from the server, so a read-only hint never
/// outranks a destructive name (`delete_x` with `readOnlyHint: true` is
/// still destructive).
pub fn classify(tool: &Value) -> ToolKind {
    let name = tool.get("name").and_then(Value::as_str).unwrap_or("");
    let (has_destructive, first_is_read) = scan_verbs(name);
    if has_destructive {
        return ToolKind::Destructive;
    }
    let annotations = tool.get("annotations");
    let read_only_hint = annotations.and_then(|a| a.get("readOnlyHint")).and_then(Value::as_bool);
    if read_only_hint == Some(true) {
        return ToolKind::Read;
    }
    if annotations.and_then(|a| a.get("destructiveHint")).and_then(Value::as_bool) == Some(true) {
        return ToolKind::Destructive;
    }
    if first_is_read && read_only_hint != Some(false) { ToolKind::Read } else { ToolKind::Write }
}

/// The policy a tool starts with: reads run, writes and destructive calls
/// ask, and a tool the screen flagged never runs until the person says so.
pub fn default_policy(kind: ToolKind, flagged: bool) -> Policy {
    match (flagged, kind) {
        (true, _) => Policy::Never,
        (false, ToolKind::Read) => Policy::Always,
        (false, ToolKind::Write | ToolKind::Destructive) => Policy::Ask,
    }
}
