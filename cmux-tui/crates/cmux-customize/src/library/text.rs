//! The library's words and looks: entry names from the words that asked,
//! the light thumbnail, and messages that never quote what they read.

use serde_json::Value;

use super::{Entry, Thumbnail};
use crate::profile::{Profile, valid_name};

const MAX_SWATCHES: usize = 6;
const MAX_THUMB_KEYS: usize = 12;

/// The colors and keys an entry sets.
pub fn thumbnail(profile: &Profile) -> Thumbnail {
    let mut swatches: Vec<String> = Vec::with_capacity(MAX_SWATCHES);
    for value in profile.settings.values() {
        if swatches.len() >= MAX_SWATCHES {
            break;
        }
        collect_value_colors(value, &mut swatches);
    }
    for text in profile.files.values() {
        if swatches.len() >= MAX_SWATCHES {
            break;
        }
        collect_colors(text, &mut swatches);
    }
    let keys =
        profile.settings.keys().chain(profile.files.keys()).take(MAX_THUMB_KEYS).cloned().collect();
    Thumbnail { swatches, keys }
}

fn collect_value_colors(value: &Value, swatches: &mut Vec<String>) {
    if swatches.len() >= MAX_SWATCHES {
        return;
    }
    match value {
        Value::String(text) => collect_colors(text, swatches),
        Value::Array(items) => {
            for item in items {
                if swatches.len() >= MAX_SWATCHES {
                    break;
                }
                collect_value_colors(item, swatches);
            }
        }
        Value::Object(map) => {
            for (k, v) in map {
                if swatches.len() >= MAX_SWATCHES {
                    break;
                }
                collect_colors(k, swatches);
                if swatches.len() >= MAX_SWATCHES {
                    break;
                }
                collect_value_colors(v, swatches);
            }
        }
        Value::Null | Value::Bool(_) | Value::Number(_) => {}
    }
}

/// `#rgb` and `#rrggbb` colors in `text`, lowercase, appended up to `limit`.
fn collect_colors_with_limit(text: &str, swatches: &mut Vec<String>, limit: usize, dedup: bool) {
    if swatches.len() >= limit || !text.contains('#') {
        return;
    }
    let mut rest = text;
    while swatches.len() < limit
        && let Some((_, after)) = rest.split_once('#')
    {
        let run_len = after.bytes().take_while(u8::is_ascii_hexdigit).count();
        if (run_len == 6 || run_len == 3)
            && after
                .get(run_len..)
                .and_then(|tail| tail.chars().next())
                .is_none_or(|c| !c.is_ascii_alphanumeric())
            && let Some(hex) = after.get(..run_len)
        {
            let already = dedup
                && swatches.iter().any(|s| s.get(1..).is_some_and(|h| h.eq_ignore_ascii_case(hex)));
            if !already {
                let mut color = String::with_capacity(run_len.saturating_add(1));
                color.push('#');
                for b in hex.bytes() {
                    color.push(char::from(b.to_ascii_lowercase()));
                }
                swatches.push(color);
            }
        }
        rest = after;
    }
}

fn collect_colors(text: &str, swatches: &mut Vec<String>) {
    collect_colors_with_limit(text, swatches, MAX_SWATCHES, true);
}

#[cfg(test)]
fn colors(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    collect_colors_with_limit(text, &mut out, usize::MAX, false);
    out
}

/// A file name from the first words: `make the sidebar compact` becomes
/// `make-the-sidebar-compact`.
pub(super) fn slug(words: &str) -> String {
    let words = words.strip_prefix("profile ").unwrap_or(words);
    let mut out = String::with_capacity(words.len().min(40));
    for c in words.chars() {
        if c.is_ascii_alphanumeric() {
            out.push(c.to_ascii_lowercase());
        } else if !out.ends_with('-') && !out.is_empty() {
            out.push('-');
        }
        if out.len() >= 40 {
            break;
        }
    }
    while out.ends_with('-') {
        out.pop();
    }
    if valid_name(&out) { out } else { "change".to_owned() }
}

pub(super) fn unique_name(entries: &[Entry], wanted: &str) -> String {
    let taken = |name: &str| entries.iter().any(|entry| entry.name() == name);
    if !taken(wanted) {
        return wanted.to_owned();
    }
    let stem: String = wanted.chars().take(56).collect();
    (2..).map(|n| format!("{stem}-{n}")).find(|name| !taken(name)).unwrap_or_default()
}

pub(super) fn one_line(text: &str) -> String {
    let mut out = String::with_capacity(text.len().min(204));
    let mut count = 0usize;
    let mut truncated = false;
    for (idx, word) in text.split_whitespace().enumerate() {
        if idx > 0 {
            if count == 200 {
                truncated = true;
                break;
            }
            out.push(' ');
            count = count.saturating_add(1);
        }
        for ch in word.chars() {
            if count == 200 {
                truncated = true;
                break;
            }
            out.push(ch);
            count = count.saturating_add(1);
        }
        if truncated {
            break;
        }
    }
    if truncated {
        out.push('…');
    }
    out
}

/// A serde message without the value it quoted.
pub(super) fn redact_serde(message: &str) -> String {
    let unquoted = |text: &str| text.split(['`', '"']).next().unwrap_or(text).trim_end().to_owned();
    match message.split_once(" at line ") {
        Some((head, tail)) => format!("{} at line {tail}", unquoted(head)),
        None => unquoted(message),
    }
}

#[cfg(test)]
#[path = "text_tests.rs"]
mod tests;
