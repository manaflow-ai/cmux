//! Zero-allocation raw-NDJSON pre-filter for Antigravity child-scoped bare tool updates.

use super::is_uuid;

/// Raw-JSONL fast path matching [`is_ignored_child_tool_record`] before `serde_json::Value`
/// parsing and `.zst` blob hydration (`hub/paging.rs` `events_page`).
///
/// Only returns `true` when the raw line is provably a canonical daemon-written Antigravity
/// child-scoped bare tool update (`dir: "in"`, `kind: "tool_call" | "tool_call_update"`,
/// `method: "session/update"`, `params._meta.acpmux.subagent` string present,
/// `params._meta.acpmux.subagents` absent or empty, and depth-1 `update.toolCallId` of the form
/// `"<child_uuid>:<call_id>"` with `child_uuid != sessionId`). Any non-canonical key order,
/// escape sequence, or unexpected shape returns `false` so the caller falls back safely to full
/// parsing and [`is_ignored_child_tool_record`].
pub(crate) fn is_ignored_child_tool_line(line: &[u8]) -> bool {
    let Some(rest) = line.strip_prefix(b"{\"seq\":") else { return false };
    let digits = rest.iter().take_while(|b| b.is_ascii_digit()).count();
    if digits == 0 {
        return false;
    }
    let Some(rest) = rest.get(digits..).and_then(|r| r.strip_prefix(b",\"at\":")) else {
        return false;
    };
    let digits = rest.iter().take_while(|b| b.is_ascii_digit()).count();
    if digits == 0 {
        return false;
    }
    let Some(rest) =
        rest.get(digits..).and_then(|r| r.strip_prefix(b",\"dir\":\"in\",\"kind\":\""))
    else {
        return false;
    };
    let rest = if let Some(r) = rest.strip_prefix(b"tool_call\",\"msg\":") {
        r
    } else if let Some(r) = rest.strip_prefix(b"tool_call_update\",\"msg\":") {
        r
    } else {
        return false;
    };
    let Some(mut rest) =
        rest.strip_prefix(b"{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"")
    else {
        return false;
    };
    // Canonical serde_json::Map (BTreeMap) puts `_meta` first inside `params`.
    let Some(meta_body) = rest.strip_prefix(b"_meta\":{") else { return false };
    let Some((has_subagent, has_lifecycle, after_meta)) = scan_meta_for_subagent(meta_body) else {
        return false;
    };
    if !has_subagent || has_lifecycle {
        return false;
    }
    rest = after_meta;
    // Next keys in `params` (alphabetical): optional `sessionId`, then `update`.
    let mut session_id: Option<&str> = None;
    loop {
        let Some(after_comma) = rest.strip_prefix(b",\"") else { return false };
        if let Some(after_sid) = after_comma.strip_prefix(b"sessionId\":\"") {
            let Some((sid_bytes, next)) = read_plain_json_str(after_sid) else { return false };
            let Ok(sid) = std::str::from_utf8(sid_bytes) else { return false };
            session_id = Some(sid);
            rest = next;
        } else if let Some(update_body) = after_comma.strip_prefix(b"update\":{") {
            let Some(call_id_bytes) = find_depth1_str_field(update_body, b"toolCallId") else {
                return false;
            };
            let Ok(call_id) = std::str::from_utf8(call_id_bytes) else { return false };
            let Some((prefix, tail)) = call_id.split_once(':') else { return false };
            return !tail.is_empty() && is_uuid(prefix) && session_id != Some(prefix);
        } else {
            return false;
        }
    }
}

/// Reads an unescaped JSON string body (after its opening `"`), returning `(content, rest_after_quote)`.
/// Returns `None` if an escape (`\`) or EOF is encountered so callers fall back to full parsing.
#[inline]
fn read_plain_json_str(bytes: &[u8]) -> Option<(&[u8], &[u8])> {
    let idx = memchr::memchr2(b'"', b'\\', bytes)?;
    if *bytes.get(idx)? == b'\\' {
        return None;
    }
    Some((bytes.get(..idx)?, bytes.get(idx + 1..)?))
}

/// Advances past a JSON string body (after its opening `"`), returning the slice after closing `"`.
#[inline]
fn skip_json_str(mut bytes: &[u8]) -> Option<&[u8]> {
    loop {
        let idx = memchr::memchr2(b'"', b'\\', bytes)?;
        if *bytes.get(idx)? == b'\\' {
            bytes = bytes.get(idx + 2..)?;
        } else {
            return bytes.get(idx + 1..);
        }
    }
}

/// Skips one compact JSON value starting at `bytes`, returning the slice immediately after it.
fn skip_json_value(bytes: &[u8]) -> Option<&[u8]> {
    let &first = bytes.first()?;
    match first {
        b'"' => skip_json_str(bytes.get(1..)?),
        b'{' | b'[' => {
            let mut depth = 1usize;
            let mut rest = bytes.get(1..)?;
            while depth > 0 {
                let b = *rest.first()?;
                match b {
                    b'"' => rest = skip_json_str(rest.get(1..)?)?,
                    b'{' | b'[' => {
                        depth += 1;
                        rest = rest.get(1..)?;
                    }
                    b'}' | b']' => {
                        depth -= 1;
                        rest = rest.get(1..)?;
                    }
                    _ => {
                        let mut i = 1usize;
                        while let Some(&c) = rest.get(i) {
                            if matches!(c, b'"' | b'{' | b'[' | b'}' | b']') {
                                break;
                            }
                            i += 1;
                        }
                        rest = rest.get(i..)?;
                    }
                }
            }
            Some(rest)
        }
        _ => {
            let mut i = 0usize;
            while let Some(&c) = bytes.get(i) {
                if matches!(c, b',' | b'}' | b']') {
                    break;
                }
                i += 1;
            }
            (i > 0).then(|| bytes.get(i..)).flatten()
        }
    }
}

/// Scans `params._meta` (after `{`) for `"acpmux":{...}` and returns
/// `(has_subagent, has_nonempty_subagents, rest_after_meta_close)`.
fn scan_meta_for_subagent(mut rest: &[u8]) -> Option<(bool, bool, &[u8])> {
    let mut has_subagent = false;
    let mut has_lifecycle = false;
    if let Some(after) = rest.strip_prefix(b"}") {
        return Some((false, false, after));
    }
    loop {
        let after_q = rest.strip_prefix(b"\"")?;
        let (key, after_key) = read_plain_json_str(after_q)?;
        let val = after_key.strip_prefix(b":")?;
        rest = if key == b"acpmux" {
            let acpmux_body = val.strip_prefix(b"{")?;
            let (sub, life, after_acpmux) = scan_acpmux_meta(acpmux_body)?;
            has_subagent = sub;
            has_lifecycle = life;
            after_acpmux
        } else {
            skip_json_value(val)?
        };
        if let Some(after) = rest.strip_prefix(b",") {
            rest = after;
        } else if let Some(after) = rest.strip_prefix(b"}") {
            return Some((has_subagent, has_lifecycle, after));
        } else {
            return None;
        }
    }
}

/// Scans `params._meta.acpmux` (after `{`), checking for string `subagent` and non-empty array `subagents`.
fn scan_acpmux_meta(mut rest: &[u8]) -> Option<(bool, bool, &[u8])> {
    let mut has_subagent = false;
    let mut has_lifecycle = false;
    if let Some(after) = rest.strip_prefix(b"}") {
        return Some((false, false, after));
    }
    loop {
        let after_q = rest.strip_prefix(b"\"")?;
        let (key, after_key) = read_plain_json_str(after_q)?;
        let val = after_key.strip_prefix(b":")?;
        rest = if key == b"subagent" {
            if let Some(str_body) = val.strip_prefix(b"\"") {
                has_subagent = true;
                skip_json_str(str_body)?
            } else {
                skip_json_value(val)?
            }
        } else if key == b"subagents" {
            if let Some(after_empty) = val.strip_prefix(b"[]") {
                after_empty
            } else {
                if val.starts_with(b"[") {
                    has_lifecycle = true;
                }
                skip_json_value(val)?
            }
        } else {
            skip_json_value(val)?
        };
        if let Some(after) = rest.strip_prefix(b",") {
            rest = after;
        } else if let Some(after) = rest.strip_prefix(b"}") {
            return Some((has_subagent, has_lifecycle, after));
        } else {
            return None;
        }
    }
}

/// Finds a depth-1 unescaped string field `target_key` inside a compact JSON object (after `{`).
fn find_depth1_str_field<'a>(mut rest: &'a [u8], target_key: &[u8]) -> Option<&'a [u8]> {
    if rest.starts_with(b"}") {
        return None;
    }
    loop {
        let after_q = rest.strip_prefix(b"\"")?;
        let (key, after_key) = read_plain_json_str(after_q)?;
        let val = after_key.strip_prefix(b":")?;
        if key == target_key {
            let str_body = val.strip_prefix(b"\"")?;
            let (content, _) = read_plain_json_str(str_body)?;
            return Some(content);
        }
        rest = skip_json_value(val)?;
        if let Some(after) = rest.strip_prefix(b",") {
            rest = after;
        } else {
            return None;
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::is_ignored_child_tool_line;
    use crate::store::EventRecord;
    use crate::subagents::antigravity::is_ignored_child_tool_record;
    use serde_json::json;

    fn rec(kind: &str, msg: serde_json::Value) -> EventRecord {
        EventRecord {
            seq: 42,
            at: 1798400162627,
            dir: "in".into(),
            kind: kind.into(),
            msg,
            host_seq: None,
        }
    }

    #[test]
    fn raw_line_filter_matches_record_predicate_without_false_positives() {
        let child = "1a34a1af-205a-4932-a8b1-a4259ef22832";
        let parent = "910df3d4-cf12-4b41-a3de-b85e8173541e";

        let ignored = rec(
            "tool_call_update",
            json!({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "_meta": {"acpmux": {"subagent": "call_17085597035585809955"}},
                    "sessionId": parent,
                    "update": {
                        "args": {"CommandLine": "echo \"toolCallId\":\"not-this\""},
                        "sessionUpdate": "tool_call_update",
                        "toolCallId": format!("{child}:call_1703595592080600260")
                    }
                }
            }),
        );
        let line = serde_json::to_vec(&ignored).unwrap();
        assert!(is_ignored_child_tool_record(&ignored));
        assert!(is_ignored_child_tool_line(&line));

        // Decoy toolCallId inside args string on a non-UUID (Claude/Codex) subagent must NOT match.
        let decoy = rec(
            "tool_call_update",
            json!({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "_meta": {"acpmux": {"subagent": "sub_1"}},
                    "sessionId": parent,
                    "update": {
                        "args": {"text": format!("{{\"toolCallId\":\"{child}:call_fake\"}}")},
                        "sessionUpdate": "tool_call_update",
                        "toolCallId": "call_plain_claude"
                    }
                }
            }),
        );
        let decoy_line = serde_json::to_vec(&decoy).unwrap();
        assert!(!is_ignored_child_tool_record(&decoy));
        assert!(!is_ignored_child_tool_line(&decoy_line));

        // Same UUID as parent sessionId must NOT be skipped.
        let same_sid = rec(
            "tool_call",
            json!({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "_meta": {"acpmux": {"subagent": "sub_1"}},
                    "sessionId": child,
                    "update": {"sessionUpdate": "tool_call", "toolCallId": format!("{child}:call_1")}
                }
            }),
        );
        assert!(!is_ignored_child_tool_record(&same_sid));
        assert!(!is_ignored_child_tool_line(&serde_json::to_vec(&same_sid).unwrap()));

        // Lifecycle change in `_meta.acpmux.subagents` must NOT be skipped.
        let lifecycle = rec(
            "tool_call",
            json!({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "_meta": {"acpmux": {"subagent": "sub_1", "subagents": [{"id": "sub_2"}]}},
                    "sessionId": parent,
                    "update": {"sessionUpdate": "tool_call", "toolCallId": format!("{child}:call_1")}
                }
            }),
        );
        assert!(!is_ignored_child_tool_record(&lifecycle));
        assert!(!is_ignored_child_tool_line(&serde_json::to_vec(&lifecycle).unwrap()));

        // Parent tool call without `_meta.acpmux.subagent` must NOT be skipped.
        let parent_tc = rec(
            "tool_call",
            json!({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": parent,
                    "update": {"sessionUpdate": "tool_call", "toolCallId": format!("{child}:call_1")}
                }
            }),
        );
        assert!(!is_ignored_child_tool_record(&parent_tc));
        assert!(!is_ignored_child_tool_line(&serde_json::to_vec(&parent_tc).unwrap()));
    }
}
