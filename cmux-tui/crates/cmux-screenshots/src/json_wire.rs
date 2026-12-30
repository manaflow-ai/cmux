//! Zero-DOM JSON codecs for [`crate::detect`], [`crate::settings`], and [`crate::ffi`].

use crate::detect::Source;
use crate::json_scan::JsonCursor;
use crate::pane::{PaneSource, SourcesPlan};
use crate::rule::{IMAGES_AND_VIDEOS, ScanRule};
use crate::tools::Tool;
use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;

const HEX: &[u8; 16] = b"0123456789abcdef";

pub(crate) fn push_json_str(out: &mut String, s: &str) {
    out.push('"');
    let bytes = s.as_bytes();
    let mut start = 0;
    let mut i = 0;
    while i < bytes.len() {
        while let Some(chunk) = bytes.get(i..i.saturating_add(8)) {
            let Ok(arr) = <[u8; 8]>::try_from(chunk) else { break };
            if crate::json_scan::swar_has_json_special(u64::from_ne_bytes(arr)) {
                break;
            }
            i = i.saturating_add(8);
        }
        let Some(&b) = bytes.get(i) else { break };
        let esc: Option<&str> = match b {
            b'"' => Some("\\\""),
            b'\\' => Some("\\\\"),
            0x08 => Some("\\b"),
            0x0C => Some("\\f"),
            b'\n' => Some("\\n"),
            b'\r' => Some("\\r"),
            b'\t' => Some("\\t"),
            0x00..=0x1F => None,
            _ => {
                i = i.saturating_add(1);
                continue;
            }
        };
        if let Some(chunk) = s.get(start..i) {
            out.push_str(chunk);
        }
        if let Some(e) = esc {
            out.push_str(e);
        } else {
            out.push_str("\\u00");
            out.push(char::from(HEX.get(usize::from(b >> 4)).copied().unwrap_or(b'0')));
            out.push(char::from(HEX.get(usize::from(b & 0x0F)).copied().unwrap_or(b'0')));
        }
        i = i.saturating_add(1);
        start = i;
    }
    if let Some(tail) = s.get(start..) {
        out.push_str(tail);
    }
    out.push('"');
}

pub(crate) fn push_json_str_slice<S: AsRef<str>>(out: &mut String, items: &[S]) {
    out.push('[');
    for (i, item) in items.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        push_json_str(out, item.as_ref());
    }
    out.push(']');
}

pub(crate) fn encode_sources_json(sources: &[Source]) -> String {
    let mut out = String::with_capacity(sources.len().saturating_mul(220).max(2));
    out.push('[');
    for (idx, s) in sources.iter().enumerate() {
        if idx > 0 {
            out.push(',');
        }
        // Alphabetical key order matches serde_json::json! byte-for-byte.
        out.push_str("{\"acceptsDrops\":");
        out.push_str(if s.accepts_drops() { "true" } else { "false" });
        out.push_str(",\"folder\":");
        push_json_str(&mut out, &s.folder);
        out.push_str(",\"id\":");
        push_json_str(&mut out, &s.id);
        out.push_str(",\"origin\":");
        push_json_str(&mut out, s.origin.name());
        out.push_str(",\"rule\":{\"depth\":");
        let _ = write!(out, "{}", s.rule.depth);
        out.push_str(",\"extraImageExtensions\":");
        push_json_str_slice(&mut out, &s.rule.extra_image_extensions);
        out.push_str(",\"folderPrefix\":");
        match &s.rule.folder_prefix {
            Some(prefix) => push_json_str(&mut out, prefix),
            None => out.push_str("null"),
        }
        out.push_str(",\"kinds\":");
        let _ = write!(out, "{}", s.rule.kinds);
        out.push_str(",\"namePrefixes\":");
        push_json_str_slice(&mut out, &s.rule.name_prefixes);
        out.push_str("},\"tool\":");
        match s.origin.tool().map(Tool::raw) {
            Some(raw) => push_json_str(&mut out, raw),
            None => out.push_str("null"),
        }
        out.push_str(",\"toolName\":");
        match s.origin.tool().map(Tool::display_name) {
            Some(name) => push_json_str(&mut out, name),
            None => out.push_str("null"),
        }
        out.push('}');
    }
    out.push(']');
    out
}

pub(crate) fn encode_set_sources_plan(plan: &SourcesPlan) -> String {
    let mut out = String::with_capacity(
        48usize
            .saturating_add(plan.read.len().saturating_add(plan.removed.len()).saturating_mul(24)),
    );
    out.push_str("{\"changed\":");
    out.push_str(if plan.changed { "true" } else { "false" });
    out.push_str(",\"read\":");
    push_json_str_slice(&mut out, &plan.read);
    out.push_str(",\"removed\":");
    push_json_str_slice(&mut out, &plan.removed);
    out.push('}');
    out
}

pub(crate) fn encode_pane_state(
    listing: bool,
    access_missing: bool,
    unreadable: &BTreeSet<&str>,
    watched: Option<&[String]>,
) -> String {
    let watched_len = watched.map_or(0, <[String]>::len);
    let mut out = String::with_capacity(
        80usize.saturating_add(unreadable.len().saturating_add(watched_len).saturating_mul(32)),
    );
    out.push_str("{\"accessMissing\":");
    out.push_str(if access_missing { "true" } else { "false" });
    out.push_str(",\"listing\":");
    out.push_str(if listing { "true" } else { "false" });
    out.push_str(",\"unreadable\":[");
    for (i, id) in unreadable.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        push_json_str(&mut out, id);
    }
    out.push_str("],\"watched\":");
    match watched {
        Some(paths) => push_json_str_slice(&mut out, paths),
        None => out.push_str("null"),
    }
    out.push('}');
    out
}

pub(crate) fn encode_change_rescan(id: &str) -> String {
    let mut out = String::with_capacity(16usize.saturating_add(id.len()));
    out.push_str("{\"rescan\":");
    push_json_str(&mut out, id);
    out.push('}');
    out
}

pub(crate) fn encode_change_look(source: &str, relist: bool, paths: &[String]) -> String {
    let mut out = String::with_capacity(
        48usize.saturating_add(source.len()).saturating_add(paths.len().saturating_mul(48)),
    );
    out.push_str("{\"paths\":");
    push_json_str_slice(&mut out, paths);
    out.push_str(",\"relist\":");
    out.push_str(if relist { "true" } else { "false" });
    out.push_str(",\"source\":");
    push_json_str(&mut out, source);
    out.push('}');
    out
}

pub(crate) fn encode_walk_result(folders: &[String], readable: bool) -> String {
    let mut out = String::with_capacity(32usize.saturating_add(folders.len().saturating_mul(48)));
    out.push_str("{\"folders\":");
    push_json_str_slice(&mut out, folders);
    out.push_str(",\"readable\":");
    out.push_str(if readable { "true" } else { "false" });
    out.push('}');
    out
}

fn opt_string(c: &mut JsonCursor<'_>, depth: usize) -> Result<Option<String>, ()> {
    if c.peek() == Some(b'"') {
        Ok(Some(c.parse_string()?.into_owned()))
    } else {
        c.skip_value(depth)?;
        Ok(None)
    }
}

fn ascii_or_unicode_lower(s: &str) -> String {
    if s.is_ascii() { s.to_ascii_lowercase() } else { s.to_lowercase() }
}

fn parse_string_array_field(
    cursor: &mut JsonCursor<'_>,
    lowercase: bool,
) -> Result<Vec<String>, ()> {
    if cursor.peek() != Some(b'[') {
        cursor.skip_value(1)?;
        return Ok(Vec::new());
    }
    let mut out = Vec::new();
    cursor.for_each_array_item(|c| {
        if c.peek() == Some(b'"') {
            let s = c.parse_string()?;
            out.push(if lowercase { ascii_or_unicode_lower(&s) } else { s.into_owned() });
        } else {
            c.skip_value(2)?;
        }
        Ok(())
    })?;
    Ok(out)
}

/// A rule from its JSON object; a missing field takes the default.
fn parse_rule_object(cursor: &mut JsonCursor<'_>) -> Result<ScanRule, ()> {
    let mut rule = ScanRule {
        kinds: IMAGES_AND_VIDEOS,
        extra_image_extensions: Vec::new(),
        name_prefixes: Vec::new(),
        depth: 0,
        folder_prefix: None,
    };
    if cursor.peek() != Some(b'{') {
        cursor.skip_value(1)?;
        return Ok(rule);
    }
    cursor.for_each_object_entry(|c, key| {
        match key.as_ref() {
            "kinds" => {
                rule.kinds = if matches!(c.peek(), Some(b'-' | b'0'..=b'9')) {
                    c.parse_number_u64()?
                        .and_then(|k| u32::try_from(k).ok())
                        .unwrap_or(IMAGES_AND_VIDEOS)
                } else {
                    c.skip_value(2)?;
                    IMAGES_AND_VIDEOS
                };
            }
            "extraImageExtensions" => {
                rule.extra_image_extensions = parse_string_array_field(c, true)?;
            }
            "namePrefixes" => {
                rule.name_prefixes = parse_string_array_field(c, false)?;
            }
            "depth" => {
                rule.depth = if matches!(c.peek(), Some(b'-' | b'0'..=b'9')) {
                    c.parse_number_u64()?.and_then(|d| usize::try_from(d).ok()).unwrap_or(0)
                } else {
                    c.skip_value(2)?;
                    0
                };
            }
            "folderPrefix" => {
                if c.peek() == Some(b'"') {
                    rule.folder_prefix = Some(c.parse_string()?.into_owned());
                } else {
                    c.skip_value(2)?;
                    rule.folder_prefix = None;
                }
            }
            _ => c.skip_value(2)?,
        }
        Ok(())
    })?;
    Ok(rule)
}

/// Extracts string value of `key` from a top-level JSON object without building a DOM.
pub(crate) fn json_object_string_field(text: &str, key: &str) -> Option<String> {
    let mut cursor = JsonCursor::new(text);
    cursor.skip_ws();
    if cursor.peek() != Some(b'{') {
        return None;
    }
    let mut found: Option<String> = None;
    cursor
        .for_each_object_entry(|c, k| {
            if k == key {
                if c.peek() == Some(b'"') {
                    found = Some(c.parse_string()?.into_owned());
                } else {
                    c.skip_value(1)?;
                    found = None;
                }
            } else {
                c.skip_value(1)?;
            }
            Ok(())
        })
        .ok()?;
    cursor.expect_eof().ok()?;
    found
}

/// Parses a `ScanRule` from JSON without building a `serde_json::Value` DOM.
pub(crate) fn parse_rule_json(json: &str) -> Option<ScanRule> {
    let mut cursor = JsonCursor::new(json);
    cursor.skip_ws();
    let rule = parse_rule_object(&mut cursor).ok()?;
    cursor.expect_eof().ok()?;
    Some(rule)
}

/// Parses a JSON array of `PaneSource` objects without building a DOM.
pub(crate) fn parse_pane_sources_json(json: &str) -> Vec<PaneSource> {
    let mut cursor = JsonCursor::new(json);
    cursor.skip_ws();
    if cursor.peek() != Some(b'[') {
        return Vec::new();
    }
    let mut out = Vec::new();
    let ok = cursor
        .for_each_array_item(|c| {
            if c.peek() != Some(b'{') {
                c.skip_value(1)?;
                return Ok(());
            }
            let mut id: Option<String> = None;
            let mut label: Option<String> = None;
            let mut folder: Option<String> = None;
            let mut accepts_drops = false;
            let mut rule = ScanRule::default();
            c.for_each_object_entry(|inner, key| {
                match key.as_ref() {
                    "id" => id = opt_string(inner, 2)?,
                    "label" => label = opt_string(inner, 2)?,
                    "folder" => folder = opt_string(inner, 2)?,
                    "acceptsDrops" => {
                        accepts_drops = match inner.peek() {
                            Some(b't') => {
                                inner.consume_literal(b"true")?;
                                true
                            }
                            Some(b'f') => {
                                inner.consume_literal(b"false")?;
                                false
                            }
                            _ => {
                                inner.skip_value(2)?;
                                false
                            }
                        }
                    }
                    "rule" => rule = parse_rule_object(inner)?,
                    _ => inner.skip_value(2)?,
                }
                Ok(())
            })?;
            if let (Some(id), Some(folder)) = (id, folder) {
                out.push(PaneSource {
                    id,
                    label: label.unwrap_or_default(),
                    folder,
                    accepts_drops,
                    rule,
                });
            }
            Ok(())
        })
        .and_then(|()| cursor.expect_eof())
        .is_ok();
    if ok { out } else { Vec::new() }
}

/// Parses a JSON array of strings, ignoring non-string elements, without building a DOM.
pub(crate) fn parse_json_strings(json: &str) -> Vec<String> {
    let mut cursor = JsonCursor::new(json);
    cursor.skip_ws();
    if cursor.peek() != Some(b'[') {
        return Vec::new();
    }
    let mut out = Vec::new();
    let ok = cursor
        .for_each_array_item(|c| {
            if c.peek() == Some(b'"') {
                out.push(c.parse_string()?.into_owned());
            } else {
                c.skip_value(1)?;
            }
            Ok(())
        })
        .and_then(|()| cursor.expect_eof())
        .is_ok();
    if ok { out } else { Vec::new() }
}

/// Parses a JSON object of string preferences without building `serde_json::Value`.
pub(crate) fn parse_string_preferences(json: &str) -> Vec<(String, String)> {
    let mut cursor = JsonCursor::new(json);
    cursor.skip_ws();
    if cursor.peek() != Some(b'{') {
        return Vec::new();
    }
    let mut map: BTreeMap<String, String> = BTreeMap::new();
    let ok = cursor
        .for_each_object_entry(|c, key| {
            if c.peek() == Some(b'"') {
                map.insert(key.into_owned(), c.parse_string()?.into_owned());
            } else {
                c.skip_value(1)?;
                map.remove(key.as_ref());
            }
            Ok(())
        })
        .and_then(|()| cursor.expect_eof())
        .is_ok();
    if ok { map.into_iter().collect() } else { Vec::new() }
}

#[cfg(test)]
#[path = "json_wire_tests.rs"]
mod tests;
