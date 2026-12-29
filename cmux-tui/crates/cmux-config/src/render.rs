//! JSON text in the exact form Swift's `JSONValue.prettyText` and
//! `compactText` write it: sorted keys, two-space indent, integers without a
//! fraction, and only the escapes Swift's `quote` emits.

use std::fmt::Write as _;

use serde_json::{Map, Value};

use crate::value::is_exact_integer;

/// Pretty JSON text. `base_indent` prefixes every line after the first so the
/// value can be spliced into an indented document.
pub fn pretty(value: &Value, base_indent: &str) -> String {
    let mut out = String::new();
    render(value, Some("  "), 0, base_indent, &mut out);
    out
}

/// Single-line JSON text with sorted keys.
pub fn compact(value: &Value) -> String {
    let mut out = String::new();
    render(value, None, 0, "", &mut out);
    out
}

fn push_indent(out: &mut String, base: &str, unit: &str, level: usize) {
    out.push_str(base);
    for _ in 0..level {
        out.push_str(unit);
    }
}

fn is_sorted_keys(members: &Map<String, Value>) -> bool {
    let mut prev: Option<&str> = None;
    for key in members.keys() {
        if let Some(p) = prev
            && p > key.as_str()
        {
            return false;
        }
        prev = Some(key.as_str());
    }
    true
}

fn render_object_entries<'a>(
    entries: impl Iterator<Item = (&'a String, &'a Value)>,
    indent: Option<&str>,
    level: usize,
    base: &str,
    out: &mut String,
) {
    let Some(unit) = indent else {
        out.push('{');
        for (index, (key, val)) in entries.enumerate() {
            if index > 0 {
                out.push(',');
            }
            push_quoted(key, out);
            out.push(':');
            render(val, None, 0, "", out);
        }
        out.push('}');
        return;
    };
    out.push_str("{\n");
    for (index, (key, val)) in entries.enumerate() {
        if index > 0 {
            out.push_str(",\n");
        }
        let next_level = level.saturating_add(1);
        push_indent(out, base, unit, next_level);
        push_quoted(key, out);
        out.push_str(": ");
        render(val, indent, next_level, base, out);
    }
    out.push('\n');
    push_indent(out, base, unit, level);
    out.push('}');
}

fn render(value: &Value, indent: Option<&str>, level: usize, base: &str, out: &mut String) {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(flag) => out.push_str(if *flag { "true" } else { "false" }),
        Value::Number(number) => push_number(number.as_f64().unwrap_or(0.0), out),
        Value::String(text) => push_quoted(text, out),
        Value::Array(items) => {
            if items.is_empty() {
                out.push_str("[]");
                return;
            }
            let Some(unit) = indent else {
                out.push('[');
                for (index, item) in items.iter().enumerate() {
                    if index > 0 {
                        out.push(',');
                    }
                    render(item, None, 0, "", out);
                }
                out.push(']');
                return;
            };
            out.push_str("[\n");
            for (index, item) in items.iter().enumerate() {
                if index > 0 {
                    out.push_str(",\n");
                }
                let next_level = level.saturating_add(1);
                push_indent(out, base, unit, next_level);
                render(item, indent, next_level, base, out);
            }
            out.push('\n');
            push_indent(out, base, unit, level);
            out.push(']');
        }
        Value::Object(members) => {
            if members.is_empty() {
                out.push_str("{}");
                return;
            }
            if is_sorted_keys(members) {
                render_object_entries(members.iter(), indent, level, base, out);
            } else {
                let mut entries: Vec<(&String, &Value)> = members.iter().collect();
                entries.sort_by(|a, b| a.0.cmp(b.0));
                render_object_entries(entries.into_iter(), indent, level, base, out);
            }
        }
    }
}

fn push_number(x: f64, out: &mut String) {
    if is_exact_integer(x) {
        let _ = write!(out, "{}", crate::value::f64_to_i64_saturating(x));
        return;
    }
    let magnitude = x.abs();
    if magnitude != 0.0 && !(1e-4..1e16).contains(&magnitude) {
        // Swift: `1e-05`, `1.5e+16` (sign and at least two exponent digits).
        let text = format!("{x:e}");
        let (mantissa, exponent) = text.split_once('e').unwrap_or((&text, "0"));
        let (sign, digits) = match exponent.strip_prefix('-') {
            Some(digits) => ('-', digits),
            None => ('+', exponent),
        };
        let _ = write!(out, "{mantissa}e{sign}{digits:0>2}");
        return;
    }
    let start = out.len();
    let _ = write!(out, "{x}");
    if let Some(written) = out.get(start..)
        && !written.contains('.')
        && !written.contains("inf")
        && !written.contains("NaN")
    {
        out.push_str(".0");
    }
}

/// A number as Swift writes it: an exact integer below 1e15 without a
/// fraction, otherwise Swift's shortest `Double` description.
pub fn format_number(x: f64) -> String {
    let mut out = String::new();
    push_number(x, &mut out);
    out
}

pub(crate) fn push_quoted(text: &str, out: &mut String) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    out.push('"');
    let mut start = 0usize;
    for (i, &b) in text.as_bytes().iter().enumerate() {
        if b < 0x20 || b == b'"' || b == b'\\' {
            if start < i
                && let Some(chunk) = text.get(start..i)
            {
                out.push_str(chunk);
            }
            match b {
                b'"' => out.push_str("\\\""),
                b'\\' => out.push_str("\\\\"),
                b'\n' => out.push_str("\\n"),
                b'\r' => out.push_str("\\r"),
                b'\t' => out.push_str("\\t"),
                0x08 => out.push_str("\\b"),
                0x0c => out.push_str("\\f"),
                other => {
                    let hi = HEX.get(usize::from(other >> 4)).copied().unwrap_or(b'0');
                    let lo = HEX.get(usize::from(other & 0x0f)).copied().unwrap_or(b'0');
                    out.push_str("\\u00");
                    out.push(char::from(hi));
                    out.push(char::from(lo));
                }
            }
            start = i.saturating_add(1);
        }
    }
    if let Some(tail) = text.get(start..) {
        out.push_str(tail);
    }
    out.push('"');
}

/// JSON string literal for `text` (Swift `JSONValue.quote`).
pub fn quote(text: &str) -> String {
    let mut result = String::with_capacity(text.len().saturating_add(2));
    push_quoted(text, &mut result);
    result
}
