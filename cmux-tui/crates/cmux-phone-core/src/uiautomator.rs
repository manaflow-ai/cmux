//! `uiautomator dump` XML as a phone element tree, frames in dp (Swift
//! `UIAutomatorTree`). The dump is flat XML: `hierarchy` and `node` elements
//! whose facts are attributes, so a small reader serves it without an XML
//! library in the app.
use serde::Serialize;
use std::borrow::Cow;

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
pub struct Frame {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

const ZERO: Frame = Frame { x: 0.0, y: 0.0, width: 0.0, height: 0.0 };

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Element {
    pub role: String,
    pub label: String,
    pub identifier: String,
    pub value: String,
    pub frame: Frame,
    pub children: Vec<Element>,
}

impl Element {
    fn new(role: String, label: String, identifier: String, frame: Frame) -> Self {
        Self { role, label, identifier, value: String::new(), frame, children: Vec::new() }
    }
}

/// The dump could not be read.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Unreadable;

fn parse_bound_number(part: &str) -> Option<f64> {
    if part.len() <= 15 && part.bytes().all(|byte| byte.is_ascii_digit()) {
        let mut value: u64 = 0;
        for byte in part.bytes() {
            value = value * 10 + u64::from(byte - b'0');
        }
        return Some(value as f64);
    }
    part.parse::<f64>().ok()
}

/// "[105,525][420,630]" -> a rect in dp.
pub fn frame(bounds: &str, pixels_per_point: f64) -> Frame {
    let mut nums = bounds
        .split(
            |ch: char| {
                if ch.is_ascii() { !ch.is_ascii_digit() && ch != '-' } else { !ch.is_numeric() }
            },
        )
        .filter(|part| !part.is_empty())
        .filter_map(parse_bound_number);
    let (Some(left), Some(top), Some(right), Some(bottom), None) =
        (nums.next(), nums.next(), nums.next(), nums.next(), nums.next())
    else {
        return ZERO;
    };
    let s = pixels_per_point;
    Frame { x: left / s, y: top / s, width: (right - left) / s, height: (bottom - top) / s }
}

fn decode_entity_name(name: &str) -> Result<char, Unreadable> {
    match name {
        "amp" => Ok('&'),
        "lt" => Ok('<'),
        "gt" => Ok('>'),
        "quot" => Ok('"'),
        "apos" => Ok('\''),
        _ => {
            let code =
                if let Some(hex) = name.strip_prefix("#x").or_else(|| name.strip_prefix("#X")) {
                    u32::from_str_radix(hex, 16).map_err(|_| Unreadable)?
                } else if let Some(decimal) = name.strip_prefix('#') {
                    decimal.parse().map_err(|_| Unreadable)?
                } else {
                    return Err(Unreadable);
                };
            char::from_u32(code).ok_or(Unreadable)
        }
    }
}

fn validate_entities(mut rest: &str) -> Result<(), Unreadable> {
    while let Some((_, after)) = rest.split_once('&') {
        let (name, tail) = after.split_once(';').ok_or(Unreadable)?;
        let _ = decode_entity_name(name)?;
        rest = tail;
    }
    Ok(())
}

/// Normalizes literal XML attribute whitespace (`\n`, `\r`, `\t` -> `' '`) and
/// decodes validated entities in one pass, borrowing directly when neither is present.
fn decode_attr_value(raw: &str) -> Cow<'_, str> {
    if !raw.as_bytes().iter().any(|byte| matches!(byte, b'&' | b'\n' | b'\r' | b'\t')) {
        return Cow::Borrowed(raw);
    }
    let mut out = String::with_capacity(raw.len());
    let mut rest = raw;
    let push_normalized = |dst: &mut String, segment: &str| {
        for ch in segment.chars() {
            dst.push(if matches!(ch, '\n' | '\r' | '\t') { ' ' } else { ch });
        }
    };
    while let Some((before, after)) = rest.split_once('&') {
        push_normalized(&mut out, before);
        if let Some((name, tail)) = after.split_once(';') {
            if let Ok(ch) = decode_entity_name(name) {
                out.push(ch);
            }
            rest = tail;
        } else {
            break;
        }
    }
    push_normalized(&mut out, rest);
    Cow::Owned(out)
}

#[derive(Default)]
struct NodeAttrs<'a> {
    class: Option<&'a str>,
    text: Option<&'a str>,
    content_desc: Option<&'a str>,
    resource_id: Option<&'a str>,
    bounds: Option<&'a str>,
}

/// Validates every attribute in a start tag's body without heap allocations,
/// capturing only the five attributes `<node>` reads (first occurrence wins).
fn parse_attributes<'a>(
    mut body: &'a str,
    capture_node: bool,
) -> Result<NodeAttrs<'a>, Unreadable> {
    let mut attrs = NodeAttrs::default();
    loop {
        body = body.trim_start();
        if body.is_empty() {
            return Ok(attrs);
        }
        let (name, value) = body.split_once('=').ok_or(Unreadable)?;
        let name = name.trim();
        if name.is_empty() || name.contains(char::is_whitespace) {
            return Err(Unreadable);
        }
        let mut chars = value.trim_start().chars();
        let quote = chars.next().filter(|ch| *ch == '"' || *ch == '\'').ok_or(Unreadable)?;
        let (raw, tail) = chars.as_str().split_once(quote).ok_or(Unreadable)?;
        if raw.contains('<') {
            return Err(Unreadable);
        }
        validate_entities(raw)?;
        if capture_node {
            match name {
                "class" => {
                    attrs.class.get_or_insert(raw);
                }
                "text" => {
                    attrs.text.get_or_insert(raw);
                }
                "content-desc" => {
                    attrs.content_desc.get_or_insert(raw);
                }
                "resource-id" => {
                    attrs.resource_id.get_or_insert(raw);
                }
                "bounds" => {
                    attrs.bounds.get_or_insert(raw);
                }
                _ => {}
            }
        }
        body = tail;
    }
}

/// Parses a dump; `pixels_per_point` is the screen's pixels per dp.
pub fn parse(output: &str, pixels_per_point: f64) -> Result<Element, Unreadable> {
    // The dump ends with a status line after the XML ("UI hierchary dumped to: /dev/tty").
    let text = match output.rfind("</hierarchy>") {
        Some(end) => output.get(..end + "</hierarchy>".len()).unwrap_or(output),
        None => output,
    };
    let scale = pixels_per_point.max(0.01);
    let mut stack: Vec<Element> = Vec::new();
    let mut root: Option<Element> = None;
    let mut open: Vec<&str> = Vec::new();
    let mut rest = text;
    while let Some((before, tag)) = rest.split_once('<') {
        if !before.trim().is_empty() && open.is_empty() {
            return Err(Unreadable);
        }
        if let Some(body) = tag.strip_prefix('?') {
            rest = body.split_once("?>").ok_or(Unreadable)?.1;
            continue;
        }
        if let Some(body) = tag.strip_prefix("!--") {
            rest = body.split_once("-->").ok_or(Unreadable)?.1;
            continue;
        }
        let (inner, after) = tag.split_once('>').ok_or(Unreadable)?;
        rest = after;
        if let Some(name) = inner.strip_prefix('/') {
            let name = name.trim();
            if open.pop() != Some(name) {
                return Err(Unreadable);
            }
            end_element(name, &mut stack, &mut root);
            continue;
        }
        if inner.starts_with('!') {
            continue;
        }
        let (inner, closes) = match inner.strip_suffix('/') {
            Some(inner) => (inner, true),
            None => (inner, false),
        };
        let (name, attribute_text) = inner.split_once(char::is_whitespace).unwrap_or((inner, ""));
        if name.is_empty() || (open.is_empty() && root.is_some()) {
            return Err(Unreadable);
        }
        let attrs = parse_attributes(attribute_text, name == "node")?;
        match name {
            "hierarchy" => {
                stack.push(Element::new("Screen".into(), String::new(), String::new(), ZERO));
            }
            "node" => {
                let class = attrs.class.map(decode_attr_value);
                let role_src = class.as_deref().unwrap_or("View");
                let role =
                    role_src.split('.').rfind(|part| !part.is_empty()).unwrap_or("View").to_owned();
                let label = match attrs.text {
                    Some(raw) if !raw.is_empty() => decode_attr_value(raw).into_owned(),
                    _ => attrs
                        .content_desc
                        .map_or_else(String::new, |raw| decode_attr_value(raw).into_owned()),
                };
                let identifier = attrs
                    .resource_id
                    .map_or_else(String::new, |raw| decode_attr_value(raw).into_owned());
                let bounds = attrs.bounds.map(decode_attr_value);
                stack.push(Element::new(
                    role,
                    label,
                    identifier,
                    frame(bounds.as_deref().unwrap_or(""), scale),
                ));
            }
            _ => {}
        }
        if closes {
            end_element(name, &mut stack, &mut root);
        } else {
            open.push(name);
        }
    }
    if !open.is_empty() || !rest.trim().is_empty() {
        return Err(Unreadable);
    }
    root.ok_or(Unreadable)
}

fn end_element(name: &str, stack: &mut Vec<Element>, root: &mut Option<Element>) {
    if name != "node" && name != "hierarchy" {
        return;
    }
    let Some(done) = stack.pop() else { return };
    match stack.last_mut() {
        Some(parent) => parent.children.push(done),
        None => *root = Some(done),
    }
}
