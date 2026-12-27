//! The shape checks of the page's frames: what a login, setting, page, side chat or prompt frame
//! asks for, and nothing else (a field of the wrong type is a refused frame, never a guess).

use crate::json_fast::{self, JsonKind};
use serde_json::{Map, Value};
use std::borrow::Cow;
use std::collections::BTreeMap;

/// A non-empty string field.
pub fn text<'a>(params: &'a Map<String, Value>, key: &str) -> Option<&'a str> {
    params.get(key).and_then(Value::as_str).filter(|s| !s.is_empty())
}

/// A whole non-negative number (a bool is not one).
pub fn uint(value: &Value) -> Option<u64> {
    if let Some(n) = value.as_u64() {
        return Some(n);
    }
    let f = value.as_f64()?;
    if f >= 0.0 && f.fract() == 0.0 && f < 1.8e19 {
        // A whole, in-range float: the exact conversion.
        Some(f as u64)
    } else {
        None
    }
}

/// Legacy text-only prompt: every block is exactly `{type: "text", text}`.
pub fn text_blocks(blocks: &[Value]) -> Option<String> {
    if blocks.is_empty() {
        return None;
    }
    let mut total_len = blocks.len().saturating_sub(1).saturating_mul(2);
    for block in blocks {
        let object = block.as_object()?;
        if object.len() != 2 || object.get("type").and_then(Value::as_str) != Some("text") {
            return None;
        }
        let chunk = object.get("text").and_then(Value::as_str)?;
        total_len = total_len.saturating_add(chunk.len());
    }
    let mut out = String::with_capacity(total_len);
    for (idx, block) in blocks.iter().enumerate() {
        if idx > 0 {
            out.push_str("\n\n");
        }
        if let Some(chunk) = block.as_object().and_then(|o| o.get("text")).and_then(Value::as_str) {
            out.push_str(chunk);
        }
    }
    Some(out)
}

/// A login frame as the daemon's `agent-session-login` step: its `op` and fields; `None` when a
/// field is missing or not text, or the frame's `sessionId` is refused by `names`.
pub fn login(
    method: &str,
    params: &Map<String, Value>,
    names: impl Fn(Option<&Value>) -> bool,
) -> Option<(&'static str, BTreeMap<String, String>)> {
    if !names(params.get("sessionId")) {
        return None;
    }
    let mut fields = BTreeMap::new();
    let mut put = |key: &str, value: &str| {
        fields.insert(key.to_owned(), value.to_owned());
    };
    let op = match method {
        "_acpmux/agent_login/start" => {
            put("agent", text(params, "agent")?);
            "start"
        }
        "_acpmux/agent_login/finish" => {
            put("login_id", text(params, "loginId")?);
            if params.contains_key("code") {
                put("code", text(params, "code")?);
            }
            "finish"
        }
        "_acpmux/agent_login/api_key" => {
            put("agent", text(params, "agent")?);
            put("key", text(params, "key")?);
            "api_key"
        }
        "_acpmux/agent_login/cancel" => {
            put("login_id", text(params, "loginId")?);
            "cancel"
        }
        _ => return None,
    };
    Some((op, fields))
}

/// What a setting frame asks for, as the daemon verb and its arguments.
pub fn setting(method: &str, params: &Map<String, Value>) -> Option<(&'static str, Value)> {
    match method {
        "session/set_model" => {
            let mut m = Map::new();
            m.insert("model_id".to_owned(), Value::String(text(params, "modelId")?.to_owned()));
            Some(("set_model", Value::Object(m)))
        }
        "session/set_mode" => {
            let mut m = Map::new();
            m.insert("mode_id".to_owned(), Value::String(text(params, "modeId")?.to_owned()));
            Some(("set_mode", Value::Object(m)))
        }
        "session/set_config_option" => {
            let mut m = Map::new();
            m.insert("id".to_owned(), Value::String(text(params, "configId")?.to_owned()));
            m.insert("value".to_owned(), Value::String(text(params, "value")?.to_owned()));
            Some(("set_config", Value::Object(m)))
        }
        _ => None,
    }
}

/// The boundary and first prompt of a `_acpmux/side_chat` frame: `throughSeq` a whole positive
/// number, or `live: true` (no `throughSeq`), never both; `None` for any other shape.
pub fn side_request(params: &Map<String, Value>) -> Option<(Option<i64>, Option<String>)> {
    let prompt = match params.get("prompt") {
        None => None,
        Some(Value::String(s)) if s.trim().is_empty() => None,
        Some(Value::String(s)) => Some(s.clone()),
        Some(_) => return None,
    };
    let live = params.get("live").and_then(Value::as_bool) == Some(true);
    match (live, params.get("throughSeq")) {
        (true, None) => Some((None, prompt)),
        (false, Some(number @ Value::Number(_))) => {
            let seq = number.as_i64().or_else(|| {
                let f = number.as_f64()?;
                (f.fract() == 0.0 && f.abs() < 9.0e15).then_some(f as i64)
            })?;
            (seq > 0).then_some((Some(seq), prompt))
        }
        _ => None,
    }
}

/// The boundary of an `acp.session.fork` frame: the side chat's rule with no prompt; `None` for
/// any other shape and for a fork onto another harness or model, a subagent's or a before-prompt
/// fork, which that machine's daemon does not take from here.
pub fn fork_boundary(params: &Map<String, Value>) -> Option<Option<i64>> {
    let foreign = ["harness", "model", "subagentId", "beforePromptId", "prompt"];
    if foreign.iter().any(|key| params.contains_key(*key)) {
        return None;
    }
    side_request(params).map(|(seq, _)| seq)
}

/// A page request: forward from `afterSeq`, or the newest `limit` before `beforeSeq`.
pub fn page(params: &Map<String, Value>, watch: bool) -> Value {
    if watch {
        return watch_page_value();
    }
    let mut page = Map::new();
    for (key, name) in [
        ("afterSeq", "after_seq"),
        ("beforeSeq", "before_seq"),
        ("limit", "limit"),
        ("maxBytes", "max_bytes"),
    ] {
        if let Some(n) = params.get(key).and_then(uint) {
            page.insert(name.to_owned(), n.into());
        }
    }
    if let Some(kinds) = params.get("kinds").and_then(Value::as_array) {
        let kinds: Vec<Value> = kinds.iter().filter(|k| k.is_string()).cloned().collect();
        page.insert("kinds".to_owned(), Value::Array(kinds));
    }
    Value::Object(page)
}

#[inline]
pub(crate) fn watch_page_value() -> Value {
    let mut page = Map::new();
    page.insert("kinds".to_owned(), Value::Array(vec![Value::String("transcript".to_owned())]));
    page.insert("limit".to_owned(), Value::from(1));
    page.insert("listing".to_owned(), Value::Bool(true));
    Value::Object(page)
}

/// Zero-DOM extraction of `page` args plus `sessionId` from a raw `params` JSON object slice.
pub(crate) fn page_and_session_from_raw<'a>(
    params_raw: Option<&'a str>,
    watch: bool,
) -> (Option<Cow<'a, str>>, Value) {
    if watch {
        return (None, watch_page_value());
    }
    let Some(raw) = params_raw else {
        return (None, Value::Object(Map::new()));
    };
    let mut sid: Option<Cow<'a, str>> = None;
    let mut after_seq: Option<u64> = None;
    let mut before_seq: Option<u64> = None;
    let mut limit: Option<u64> = None;
    let mut max_bytes: Option<u64> = None;
    let mut kinds_raw: Option<&'a str> = None;
    let _ = json_fast::visit_top_level_object(raw, |key, field| match key.as_ref() {
        "sessionId" => {
            sid = json_fast::decode_field_string(field);
        }
        "afterSeq" => {
            after_seq = (field.kind == JsonKind::Number)
                .then(|| json_fast::parse_uint_raw(field.raw))
                .flatten();
        }
        "beforeSeq" => {
            before_seq = (field.kind == JsonKind::Number)
                .then(|| json_fast::parse_uint_raw(field.raw))
                .flatten();
        }
        "limit" => {
            limit = (field.kind == JsonKind::Number)
                .then(|| json_fast::parse_uint_raw(field.raw))
                .flatten();
        }
        "maxBytes" => {
            max_bytes = (field.kind == JsonKind::Number)
                .then(|| json_fast::parse_uint_raw(field.raw))
                .flatten();
        }
        "kinds" => {
            kinds_raw = (field.kind == JsonKind::Array).then_some(field.raw);
        }
        _ => {}
    });
    let mut page = Map::new();
    if let Some(n) = after_seq {
        page.insert("after_seq".to_owned(), n.into());
    }
    if let Some(n) = before_seq {
        page.insert("before_seq".to_owned(), n.into());
    }
    if let Some(n) = limit {
        page.insert("limit".to_owned(), n.into());
    }
    if let Some(n) = max_bytes {
        page.insert("max_bytes".to_owned(), n.into());
    }
    if let Some(kraw) = kinds_raw
        && let Some(items) = json_fast::filter_string_array(kraw)
    {
        let kinds: Vec<Value> = items.into_iter().map(|s| Value::String(s.into_owned())).collect();
        page.insert("kinds".to_owned(), Value::Array(kinds));
    }
    (sid, Value::Object(page))
}

/// True for a path whose last component has an image extension (a leading dot alone is no extension).
#[inline]
fn is_image_name(path: &str) -> bool {
    let trimmed = path.trim_end_matches('/');
    let name = trimmed.rsplit('/').next().unwrap_or("");
    match name.rfind('.') {
        Some(dot) if dot > 0 => {
            let ext = name.get(dot.saturating_add(1)..).unwrap_or("");
            ext.eq_ignore_ascii_case("png")
                || ext.eq_ignore_ascii_case("jpg")
                || ext.eq_ignore_ascii_case("jpeg")
                || ext.eq_ignore_ascii_case("gif")
                || ext.eq_ignore_ascii_case("webp")
        }
        _ => false,
    }
}

#[inline]
fn hex_byte(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b.wrapping_sub(b'0')),
        b'a'..=b'f' => Some(b.wrapping_sub(b'a').wrapping_add(10)),
        b'A'..=b'F' => Some(b.wrapping_sub(b'A').wrapping_add(10)),
        _ => None,
    }
}

fn percent_decode_cow(text: &str) -> Option<Cow<'_, str>> {
    let bytes = text.as_bytes();
    let Some(first_pct) = bytes.iter().position(|&b| b == b'%') else {
        return Some(Cow::Borrowed(text));
    };
    let mut out = Vec::with_capacity(bytes.len());
    if let Some(prefix) = bytes.get(..first_pct) {
        out.extend_from_slice(prefix);
    }
    let mut i = first_pct;
    while let Some(&b) = bytes.get(i) {
        if b == b'%' {
            let hi = hex_byte(*bytes.get(i.checked_add(1)?)?)?;
            let lo = hex_byte(*bytes.get(i.checked_add(2)?)?)?;
            out.push((hi << 4) | lo);
            i = i.checked_add(3)?;
        } else {
            out.push(b);
            i = i.checked_add(1)?;
        }
    }
    String::from_utf8(out).ok().map(Cow::Owned)
}

#[inline]
fn has_forbidden_file_url_char(rest: &str) -> bool {
    for &b in rest.as_bytes() {
        if b >= 0x80 {
            return rest
                .chars()
                .any(|c| c.is_control() || c.is_whitespace() || "<>\"\\^`{|}".contains(c));
        }
        if b <= 0x20
            || b == 0x7f
            || matches!(b, b'<' | b'>' | b'"' | b'\\' | b'^' | b'`' | b'{' | b'|' | b'}')
        {
            return true;
        }
    }
    false
}

/// Zero-allocation classifier matching `remote_image_path(text).is_some()`.
pub(crate) fn is_remote_image_path(text: &str) -> bool {
    let is_file_url = text.get(..7).is_some_and(|p| p.eq_ignore_ascii_case("file://"));
    if is_file_url {
        let Some(rest) = text.get(7..) else { return false };
        if has_forbidden_file_url_char(rest) {
            return false;
        }
        let rest = rest.split(['?', '#']).next().unwrap_or("");
        let (host, path) = match rest.find('/') {
            Some(at) => match (rest.get(..at), rest.get(at..)) {
                (Some(h), Some(p)) => (h, p),
                _ => return false,
            },
            None => (rest, ""),
        };
        let Some(host) = percent_decode_cow(host) else { return false };
        if !(host.is_empty() || host.as_ref() == "localhost") {
            return false;
        }
        let Some(path) = percent_decode_cow(path) else { return false };
        return is_image_name(&path);
    }
    let path = text.trim_start_matches(['?', '#']).split(['?', '#']).next().unwrap_or("");
    !path.is_empty() && is_image_name(path)
}

/// The path of an image token the remote media reader may read: a plain path with its query or
/// fragment cut, or a local `file://` URL's path; `None` for a non-image or a non-local URL.
pub fn remote_image_path(text: &str) -> Option<String> {
    let is_file_url = text.get(..7).is_some_and(|p| p.eq_ignore_ascii_case("file://"));
    if is_file_url {
        let rest = text.get(7..)?;
        if has_forbidden_file_url_char(rest) {
            return None;
        }
        let rest = rest.split(['?', '#']).next().unwrap_or("");
        let (host, path) = match rest.find('/') {
            Some(at) => (rest.get(..at)?, rest.get(at..)?),
            None => (rest, ""),
        };
        let host = percent_decode_cow(host)?;
        if !(host.is_empty() || host.as_ref() == "localhost") {
            return None;
        }
        let path = percent_decode_cow(path)?;
        return is_image_name(&path).then(|| path.into_owned());
    }
    let path = text.trim_start_matches(['?', '#']).split(['?', '#']).next().unwrap_or("");
    (!path.is_empty() && is_image_name(path)).then(|| path.to_owned())
}

/// Fast byte scan for `"\"session/update\""` anchored on the rare `'/'` byte (offset 8).
#[inline]
fn contains_session_update(bytes: &[u8]) -> bool {
    const NEEDLE: &[u8] = b"\"session/update\"";
    if bytes.len() < NEEDLE.len() {
        return false;
    }
    let mut pos = 8usize;
    let limit = bytes.len().saturating_sub(7);
    while pos < limit {
        let Some(window) = bytes.get(pos..limit) else { return false };
        let Some(rel) = window.iter().position(|&b| b == b'/') else { return false };
        let slash = pos.saturating_add(rel);
        let start = slash.saturating_sub(8);
        if bytes.get(start..start.saturating_add(NEEDLE.len())) == Some(NEEDLE) {
            return true;
        }
        pos = slash.saturating_add(1);
    }
    false
}

/// Single-pass byte scan for `"\"agent_message_chunk\""` or `"\"agent_thought_chunk\""`
/// anchored on the rare `'_'` byte at offset 6.
#[inline]
fn contains_agent_chunk(bytes: &[u8]) -> bool {
    const MSG: &[u8] = b"\"agent_message_chunk\"";
    const THOUGHT: &[u8] = b"\"agent_thought_chunk\"";
    if bytes.len() < MSG.len() {
        return false;
    }
    let mut pos = 6usize;
    let limit = bytes.len().saturating_sub(14);
    while pos < limit {
        let Some(window) = bytes.get(pos..limit) else { return false };
        let Some(rel) = window.iter().position(|&b| b == b'_') else { return false };
        let us = pos.saturating_add(rel);
        let start = us.saturating_sub(6);
        let cand = bytes.get(start..start.saturating_add(MSG.len()));
        if cand == Some(MSG) || cand == Some(THOUGHT) {
            return true;
        }
        pos = us.saturating_add(1);
    }
    false
}

/// An agent's text or thinking on its way to the page: the model's first token, once the chat's
/// first prompt went out (the person's own words echoed back are a `user_message_chunk`).
pub fn is_first_token(frame: &str) -> bool {
    let bytes = frame.as_bytes();
    contains_session_update(bytes) && contains_agent_chunk(bytes)
}
