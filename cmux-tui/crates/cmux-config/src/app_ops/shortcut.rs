//! `shortcut.*`: the app's read and write of a `shortcuts.bindings.<action>`
//! value (Swift `ShortcutBindingFormat`, the cmux.json shortcut formats the
//! old app accepts plus next's alternates). Swift keeps the enum it hands to
//! AppKit; the parse, the key names and the canonical form are here.
//!
//! Wire shapes:
//! - a stroke: `{key, command, shift, option, control}`; `key` uses
//!   NSMenuItem key-equivalent semantics (a lowercase character, or an AppKit
//!   function-key character such as U+F702 for the left arrow).
//! - a binding: `{"unbound": true}`, `{"stroke": S}`, `{"chord": [S, S]}` or
//!   `{"any": [B, ...]}` (each item a stroke or a chord, at least two).
//!
//! Ops:
//! - `shortcut.parse` `{value}` answers `{binding}` (null when `value` is not
//!   a binding); `shortcut.parse_many` `{values}` answers `{bindings}`, one
//!   each, in order.
//! - `shortcut.config_value` `{binding}` answers `{value}`: the cmux.json
//!   value `shortcut.parse` reads back.
//! - `shortcut.parse_stroke` `{text}` answers `{stroke}` (or null).
//! - `shortcut.config_string` `{stroke}` answers `{text}` (`cmd+shift+p`).
//! - `shortcut.key_equivalent` `{token}` answers `{key}` (or null);
//!   `shortcut.config_token` `{key}` answers `{token}`.

use serde_json::{Map, Value, json};
use unicode_segmentation::UnicodeSegmentation;

use super::{OpError, string};

// AppKit's function-key characters (NSEvent.h).
const UP: u32 = 0xF700;
const DOWN: u32 = 0xF701;
const LEFT: u32 = 0xF702;
const RIGHT: u32 = 0xF703;
const F1: u32 = 0xF704;
const HOME: u32 = 0xF729;
const END: u32 = 0xF72B;
const PAGE_UP: u32 = 0xF72C;
const PAGE_DOWN: u32 = 0xF72D;

/// The tokens that unbind (after trimming, any case).
const UNBOUND_TOKENS: [&str; 5] = ["", "none", "clear", "unbound", "disabled"];

/// One keystroke.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Stroke {
    pub key: String,
    pub command: bool,
    pub shift: bool,
    pub option: bool,
    pub control: bool,
}

/// A parsed binding value.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Binding {
    Unbound,
    Stroke(Stroke),
    Chord(Stroke, Stroke),
    Alternates(Vec<Binding>),
}

impl Binding {
    fn is_key(&self) -> bool {
        matches!(self, Binding::Stroke(_) | Binding::Chord(..))
    }
}

/// Runs a `shortcut.*` op; `None` when `op` is not one.
pub fn call(op: &str, request: &Value) -> Option<Result<Value, OpError>> {
    Some(match op {
        "shortcut.parse" => {
            let value = request.get("value").unwrap_or(&Value::Null);
            Ok(json!({ "binding": parse(value).map(|b| binding_json(&b)) }))
        }
        "shortcut.parse_many" => match request.get("values").and_then(Value::as_array) {
            Some(values) => {
                let bindings: Vec<Value> = values
                    .iter()
                    .map(|value| parse(value).map_or(Value::Null, |b| binding_json(&b)))
                    .collect();
                Ok(json!({ "bindings": bindings }))
            }
            None => Err(OpError::Invalid("expected an array `values`".to_owned())),
        },
        "shortcut.config_value" => request
            .get("binding")
            .and_then(binding_from_json)
            .map(|b| json!({ "value": config_value(&b) }))
            .ok_or_else(|| OpError::Invalid("expected a binding `binding`".to_owned())),
        "shortcut.parse_stroke" => string(request, "text")
            .map(|text| json!({ "stroke": parse_stroke(text).map(|s| stroke_json(&s)) })),
        "shortcut.config_string" => request
            .get("stroke")
            .and_then(stroke_from_json)
            .map(|s| json!({ "text": config_string(&s) }))
            .ok_or_else(|| OpError::Invalid("expected a stroke `stroke`".to_owned())),
        "shortcut.key_equivalent" => {
            string(request, "token").map(|token| json!({ "key": key_equivalent(token) }))
        }
        "shortcut.config_token" => {
            string(request, "key").map(|key| json!({ "token": config_token(key) }))
        }
        _ => return None,
    })
}

/// Parses one binding value; `None` when it is not a valid binding.
pub fn parse(value: &Value) -> Option<Binding> {
    match value {
        Value::Null => Some(Binding::Unbound),
        Value::String(text) => {
            if is_unbound_token(trim_spaces(text)) {
                return Some(Binding::Unbound);
            }
            parse_stroke(text).map(Binding::Stroke)
        }
        Value::Array(items) => {
            let strokes: Vec<Stroke> =
                items.iter().filter_map(|item| item.as_str().and_then(parse_stroke)).collect();
            if strokes.len() != items.len() {
                return None;
            }
            let mut strokes = strokes.into_iter();
            match (strokes.next(), strokes.next(), strokes.next()) {
                (None, _, _) => Some(Binding::Unbound),
                (Some(first), None, _) => Some(Binding::Stroke(first)),
                (Some(first), Some(second), None) => Some(Binding::Chord(first, second)),
                _ => None,
            }
        }
        Value::Object(members) if members.contains_key("any") => parse_alternates(members),
        Value::Object(members) => {
            let first = members.get("first").and_then(parse_stroke_object)?;
            if first.key.is_empty() {
                return Some(Binding::Unbound);
            }
            match members.get("second") {
                Some(second) if !second.is_null() => {
                    Some(Binding::Chord(first, parse_stroke_object(second)?))
                }
                _ => Some(Binding::Stroke(first)),
            }
        }
        _ => None,
    }
}

/// `{"any": [...]}`: every item a key or a chord (not an unbind token); a
/// repeated item counts once. No items unbinds; one is that binding.
fn parse_alternates(members: &Map<String, Value>) -> Option<Binding> {
    if members.len() != 1 {
        return None;
    }
    let items = members.get("any")?.as_array()?;
    let mut bindings: Vec<Binding> = Vec::new();
    for item in items {
        let binding = parse(item).filter(Binding::is_key)?;
        if !bindings.contains(&binding) {
            bindings.push(binding);
        }
    }
    match bindings.len() {
        0 => Some(Binding::Unbound),
        1 => bindings.pop(),
        _ => Some(Binding::Alternates(bindings)),
    }
}

/// The cmux.json value for `binding`, in the forms [`parse`] reads.
pub fn config_value(binding: &Binding) -> Value {
    match binding {
        Binding::Unbound => Value::Null,
        Binding::Stroke(stroke) => Value::String(config_string(stroke)),
        Binding::Chord(first, second) => json!([config_string(first), config_string(second)]),
        Binding::Alternates(bindings) => {
            json!({ "any": bindings.iter().map(config_value).collect::<Vec<_>>() })
        }
    }
}

fn is_unbound_token(trimmed: &str) -> bool {
    UNBOUND_TOKENS.iter().any(|token| trimmed.eq_ignore_ascii_case(token))
}

/// Parses `cmd+shift+p` (or `⌘⇧`-style modifier tokens) joined by `+`.
pub fn parse_stroke(text: &str) -> Option<Stroke> {
    let (modifiers_text, key_token) = if text == "+" {
        ("", "+")
    } else if let Some(head) = text.strip_suffix("++") {
        (head, "+")
    } else if let Some((head, key)) = text.rsplit_once('+') {
        (head, key)
    } else {
        ("", text)
    };
    let mut stroke =
        Stroke { key: String::new(), command: false, shift: false, option: false, control: false };
    if !modifiers_text.is_empty() {
        for modifier in modifiers_text.split('+') {
            let trimmed = trim_spaces(modifier);
            if trimmed.is_empty() {
                continue;
            }
            if trimmed.eq_ignore_ascii_case("cmd")
                || trimmed.eq_ignore_ascii_case("command")
                || trimmed == "⌘"
            {
                stroke.command = true;
            } else if trimmed.eq_ignore_ascii_case("shift") || trimmed == "⇧" {
                stroke.shift = true;
            } else if trimmed.eq_ignore_ascii_case("opt")
                || trimmed.eq_ignore_ascii_case("option")
                || trimmed.eq_ignore_ascii_case("alt")
                || trimmed == "⌥"
            {
                stroke.option = true;
            } else if trimmed.eq_ignore_ascii_case("ctrl")
                || trimmed.eq_ignore_ascii_case("control")
                || trimmed.eq_ignore_ascii_case("ctl")
                || trimmed == "⌃"
            {
                stroke.control = true;
            } else {
                return None;
            }
        }
    }
    stroke.key = key_equivalent(key_token)?;
    Some(stroke)
}

/// The recorder's object form: `{key, command, shift, option, control}`.
fn parse_stroke_object(value: &Value) -> Option<Stroke> {
    let members = value.as_object()?;
    let raw_key = members.get("key")?.as_str()?;
    let key = if raw_key.is_empty() {
        String::new()
    } else {
        key_equivalent(raw_key).unwrap_or_else(|| raw_key.to_lowercase())
    };
    let flag = |name: &str| members.get(name).and_then(Value::as_bool).unwrap_or(false);
    Some(Stroke {
        key,
        command: flag("command"),
        shift: flag("shift"),
        option: flag("option"),
        control: flag("control"),
    })
}

/// Maps a config key token to a key-equivalent character.
pub fn key_equivalent(raw_token: &str) -> Option<String> {
    let trimmed = trim_spaces(raw_token);
    if trimmed.is_empty() {
        return (raw_token == " ").then(|| " ".to_owned());
    }
    if let Some(named) = named_key_equivalent(trimmed) {
        return Some(named);
    }
    if trimmed.is_ascii() {
        if let Some(digits) = trimmed.strip_prefix(['f', 'F'])
            && let Some(number) = swift_int(digits)
            && (1..=20).contains(&number)
        {
            return Some(function_key(F1.saturating_add(number.saturating_sub(1))));
        }
        return (trimmed.len() == 1).then(|| trimmed.to_ascii_lowercase());
    }
    let lowered = trimmed.to_lowercase();
    if let Some(named) = named_key_equivalent(&lowered) {
        return Some(named);
    }
    if let Some(number) = lowered.strip_prefix('f').and_then(swift_int)
        && (1..=20).contains(&number)
    {
        return Some(function_key(F1.saturating_add(number.saturating_sub(1))));
    }
    // One character as a person sees it (Swift's `count`: grapheme clusters).
    (lowered.graphemes(true).count() == 1).then_some(lowered)
}

fn named_key_equivalent(token: &str) -> Option<String> {
    if token.eq_ignore_ascii_case("left")
        || token.eq_ignore_ascii_case("arrowleft")
        || token.eq_ignore_ascii_case("leftarrow")
        || token == "←"
    {
        return Some(function_key(LEFT));
    }
    if token.eq_ignore_ascii_case("right")
        || token.eq_ignore_ascii_case("arrowright")
        || token.eq_ignore_ascii_case("rightarrow")
        || token == "→"
    {
        return Some(function_key(RIGHT));
    }
    if token.eq_ignore_ascii_case("up")
        || token.eq_ignore_ascii_case("arrowup")
        || token.eq_ignore_ascii_case("uparrow")
        || token == "↑"
    {
        return Some(function_key(UP));
    }
    if token.eq_ignore_ascii_case("down")
        || token.eq_ignore_ascii_case("arrowdown")
        || token.eq_ignore_ascii_case("downarrow")
        || token == "↓"
    {
        return Some(function_key(DOWN));
    }
    if token.eq_ignore_ascii_case("tab") || token == "⇥" {
        return Some("\t".to_owned());
    }
    if token.eq_ignore_ascii_case("return") || token.eq_ignore_ascii_case("enter") || token == "↩"
    {
        return Some("\r".to_owned());
    }
    if token.eq_ignore_ascii_case("escape") || token.eq_ignore_ascii_case("esc") || token == "⎋" {
        return Some("\u{1B}".to_owned());
    }
    if token.eq_ignore_ascii_case("delete")
        || token.eq_ignore_ascii_case("backspace")
        || token == "⌫"
    {
        return Some("\u{8}".to_owned());
    }
    if token.eq_ignore_ascii_case("space")
        || token.eq_ignore_ascii_case("spacebar")
        || token.eq_ignore_ascii_case("<space>")
    {
        return Some(" ".to_owned());
    }
    if token.eq_ignore_ascii_case("comma") {
        return Some(",".to_owned());
    }
    if token.eq_ignore_ascii_case("period") || token.eq_ignore_ascii_case("dot") {
        return Some(".".to_owned());
    }
    if token.eq_ignore_ascii_case("slash") {
        return Some("/".to_owned());
    }
    if token.eq_ignore_ascii_case("backslash") {
        return Some("\\".to_owned());
    }
    if token.eq_ignore_ascii_case("semicolon") {
        return Some(";".to_owned());
    }
    if token.eq_ignore_ascii_case("quote") || token.eq_ignore_ascii_case("apostrophe") {
        return Some("'".to_owned());
    }
    if token.eq_ignore_ascii_case("backtick") || token.eq_ignore_ascii_case("grave") {
        return Some("`".to_owned());
    }
    if token.eq_ignore_ascii_case("minus") || token.eq_ignore_ascii_case("hyphen") {
        return Some("-".to_owned());
    }
    if token.eq_ignore_ascii_case("plus") || token.eq_ignore_ascii_case("equals") {
        return Some("=".to_owned());
    }
    if token.eq_ignore_ascii_case("leftbracket") || token.eq_ignore_ascii_case("openbracket") {
        return Some("[".to_owned());
    }
    if token.eq_ignore_ascii_case("rightbracket") || token.eq_ignore_ascii_case("closebracket") {
        return Some("]".to_owned());
    }
    if token.eq_ignore_ascii_case("home") {
        return Some(function_key(HOME));
    }
    if token.eq_ignore_ascii_case("end") {
        return Some(function_key(END));
    }
    if token.eq_ignore_ascii_case("pageup") {
        return Some(function_key(PAGE_UP));
    }
    if token.eq_ignore_ascii_case("pagedown") {
        return Some(function_key(PAGE_DOWN));
    }
    None
}

/// The config string for a stroke (`cmd+shift+p`), as the Settings writer
/// stores it.
pub fn config_string(stroke: &Stroke) -> String {
    let mut out = String::with_capacity(24);
    for (on, name) in [
        (stroke.command, "cmd"),
        (stroke.shift, "shift"),
        (stroke.option, "opt"),
        (stroke.control, "ctrl"),
    ] {
        if on {
            out.push_str(name);
            out.push('+');
        }
    }
    push_config_token(&stroke.key, &mut out);
    out
}

fn push_config_token(key: &str, out: &mut String) {
    use std::fmt::Write as _;
    let named = match key {
        "\t" => Some("tab"),
        "\r" => Some("return"),
        "\u{1B}" => Some("escape"),
        "\u{8}" | "\u{7F}" => Some("delete"),
        " " => Some("space"),
        "+" => Some("plus"),
        _ => None,
    };
    if let Some(name) = named {
        out.push_str(name);
        return;
    }
    let mut chars = key.chars();
    if let (Some(scalar), None) = (chars.next(), chars.next()) {
        let code = u32::from(scalar);
        let name = match code {
            LEFT => Some("left"),
            RIGHT => Some("right"),
            UP => Some("up"),
            DOWN => Some("down"),
            HOME => Some("home"),
            END => Some("end"),
            PAGE_UP => Some("pageup"),
            PAGE_DOWN => Some("pagedown"),
            _ => None,
        };
        if let Some(name) = name {
            out.push_str(name);
            return;
        }
        if (F1..=F1 + 19).contains(&code) {
            let _ = write!(out, "f{}", code.saturating_sub(F1).saturating_add(1));
            return;
        }
    }
    out.push_str(key);
}

/// The config token for a key-equivalent character.
pub fn config_token(key: &str) -> String {
    let mut out = String::new();
    push_config_token(key, &mut out);
    out
}

/// A stroke as its wire object.
pub fn stroke_json(stroke: &Stroke) -> Value {
    json!({
        "key": stroke.key,
        "command": stroke.command,
        "shift": stroke.shift,
        "option": stroke.option,
        "control": stroke.control,
    })
}

/// A binding as its wire object.
pub fn binding_json(binding: &Binding) -> Value {
    match binding {
        Binding::Unbound => json!({ "unbound": true }),
        Binding::Stroke(stroke) => json!({ "stroke": stroke_json(stroke) }),
        Binding::Chord(first, second) => {
            json!({ "chord": [stroke_json(first), stroke_json(second)] })
        }
        Binding::Alternates(bindings) => {
            json!({ "any": bindings.iter().map(binding_json).collect::<Vec<_>>() })
        }
    }
}

fn stroke_from_json(value: &Value) -> Option<Stroke> {
    let flag = |name: &str| value.get(name).and_then(Value::as_bool).unwrap_or(false);
    Some(Stroke {
        key: value.get("key")?.as_str()?.to_owned(),
        command: flag("command"),
        shift: flag("shift"),
        option: flag("option"),
        control: flag("control"),
    })
}

fn binding_from_json(value: &Value) -> Option<Binding> {
    let members = value.as_object()?;
    if members.get("unbound").and_then(Value::as_bool) == Some(true) {
        return Some(Binding::Unbound);
    }
    if let Some(stroke) = members.get("stroke") {
        return stroke_from_json(stroke).map(Binding::Stroke);
    }
    if let Some(chord) = members.get("chord").and_then(Value::as_array) {
        let [first, second] = chord.as_slice() else { return None };
        return Some(Binding::Chord(stroke_from_json(first)?, stroke_from_json(second)?));
    }
    let any = members.get("any")?.as_array()?;
    any.iter().map(binding_from_json).collect::<Option<Vec<_>>>().map(Binding::Alternates)
}

/// The character for an AppKit function-key code.
fn function_key(code: u32) -> String {
    // Function-key codes are valid private-use scalars; NUL stands in otherwise.
    char::from_u32(code).unwrap_or('\0').to_string()
}

/// Swift's `trimmingCharacters(in: .whitespaces)`: tab and the Unicode space
/// separators, not line breaks.
fn trim_spaces(text: &str) -> &str {
    text.trim_matches(|c: char| c == '\t' || (c.is_whitespace() && !is_line_break(c)))
}

fn is_line_break(c: char) -> bool {
    matches!(c, '\n' | '\u{0B}' | '\u{0C}' | '\r' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// Swift's `Int(String)`: an optional sign and ASCII digits only.
fn swift_int(text: &str) -> Option<u32> {
    let digits = text.strip_prefix('+').unwrap_or(text);
    if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    digits.parse().ok()
}

#[cfg(test)]
#[path = "shortcut_tests.rs"]
mod tests;
