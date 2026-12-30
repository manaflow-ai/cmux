//! The browser automation's input rules (Swift `KeyStroke`, `DOMKeyCodes` and `MouseEventPlan` in
//! `CmuxNextBrowserAutomation`): a driver `input.key` call's Playwright key description becomes
//! the virtual key code, modifier flags and characters of one AppKit key event, and a driver
//! `input.mouse` call becomes an AppKit mouse event type, with the buttons held across calls.
//!
//! Modifier flags are `NSEvent.ModifierFlags` raw values ([`flag`]); event types are
//! `NSEvent.EventType` case names (`leftMouseDragged`).
//!
//! | op | request | reply |
//! | --- | --- | --- |
//! | `browser_rules_input_key_stroke` | `{key, code, text, modifiers}` | the [`KeyStroke`], or null |
//! | `browser_rules_input_mouse_event` | `{held, type, button}` | `{eventType, held}` ([`MouseEventPlan`]) |
//! | `browser_rules_input_view_point` | `{css: {x, y}, scale, viewHeight, flipped}` | `{x, y}` |

use std::borrow::Cow;

use crate::ops::OpError;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// `NSEvent.ModifierFlags` raw values.
pub mod flag {
    pub const CAPS_LOCK: u64 = 1 << 16;
    pub const SHIFT: u64 = 1 << 17;
    pub const CONTROL: u64 = 1 << 18;
    pub const OPTION: u64 = 1 << 19;
    pub const COMMAND: u64 = 1 << 20;
    pub const NUMERIC_PAD: u64 = 1 << 21;
    pub const FUNCTION: u64 = 1 << 23;
}

/// One native key event for a driver `input.key` call.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct KeyStroke {
    pub key_code: u16,
    /// `NSEvent.ModifierFlags` raw value.
    pub modifier_flags: u64,
    /// Characters the event carries (empty for modifier keys).
    pub characters: String,
    pub characters_ignoring_modifiers: String,
    /// Set for Shift, Control, Alt, Meta and CapsLock: the event is `.flagsChanged`.
    pub is_modifier: bool,
    /// A Cocoa editing selector for Meta shortcuts (`selectAll:`).
    pub editing_command: Option<String>,
}

/// macOS virtual key codes for `'A'..='Z'` indexed by `(byte - b'A')`.
const LETTER_KEYS: [u16; 26] = [
    0x00, // A
    0x0B, // B
    0x08, // C
    0x02, // D
    0x0E, // E
    0x03, // F
    0x05, // G
    0x04, // H
    0x22, // I
    0x26, // J
    0x28, // K
    0x25, // L
    0x2E, // M
    0x2D, // N
    0x1F, // O
    0x23, // P
    0x0C, // Q
    0x0F, // R
    0x01, // S
    0x11, // T
    0x20, // U
    0x09, // V
    0x0D, // W
    0x07, // X
    0x10, // Y
    0x06, // Z
];
const KEY_CODES: [&str; 26] = [
    "KeyA", "KeyB", "KeyC", "KeyD", "KeyE", "KeyF", "KeyG", "KeyH", "KeyI", "KeyJ", "KeyK", "KeyL",
    "KeyM", "KeyN", "KeyO", "KeyP", "KeyQ", "KeyR", "KeyS", "KeyT", "KeyU", "KeyV", "KeyW", "KeyX",
    "KeyY", "KeyZ",
];
const LOWER_LETTERS: [&str; 26] = [
    "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q", "r", "s",
    "t", "u", "v", "w", "x", "y", "z",
];
const DIGIT_CODES: [&str; 10] = [
    "Digit0", "Digit1", "Digit2", "Digit3", "Digit4", "Digit5", "Digit6", "Digit7", "Digit8",
    "Digit9",
];
const DIGITS: [u16; 10] = [0x1D, 0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19];
const PAD: [u16; 10] = [0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C];

/// The macOS virtual key of a DOM `KeyboardEvent.code` (US layout).
pub fn virtual_key(code: &str) -> Option<u16> {
    if let Some(letter) = code.strip_prefix("Key") {
        let [b @ b'A'..=b'Z'] = letter.as_bytes() else { return None };
        return LETTER_KEYS.get(usize::from(b - b'A')).copied();
    }
    if let Some(digit) = code.strip_prefix("Digit") {
        return single_digit(digit).and_then(|index| DIGITS.get(index).copied());
    }
    if let Some(rest) = code.strip_prefix("Numpad") {
        if let Some(key) = single_digit(rest).and_then(|index| PAD.get(index)) {
            return Some(*key);
        }
        return Some(match rest {
            "Decimal" => 0x41,
            "Multiply" => 0x43,
            "Add" => 0x45,
            "Divide" => 0x4B,
            "Enter" => 0x4C,
            "Subtract" => 0x4E,
            "Equal" => 0x51,
            _ => return None,
        });
    }
    Some(match code {
        "F1" => 0x7A,
        "F2" => 0x78,
        "F3" => 0x63,
        "F4" => 0x76,
        "F5" => 0x60,
        "F6" => 0x61,
        "F7" => 0x62,
        "F8" => 0x64,
        "F9" => 0x65,
        "F10" => 0x6D,
        "F11" => 0x67,
        "F12" => 0x6F,
        "Equal" => 0x18,
        "Minus" => 0x1B,
        "BracketRight" => 0x1E,
        "BracketLeft" => 0x21,
        "Quote" => 0x27,
        "Semicolon" => 0x29,
        "Backslash" => 0x2A,
        "Comma" => 0x2B,
        "Slash" => 0x2C,
        "Period" => 0x2F,
        "Backquote" => 0x32,
        "Enter" => 0x24,
        "Tab" => 0x30,
        "Space" => 0x31,
        "Backspace" => 0x33,
        "Escape" => 0x35,
        "MetaRight" => 0x36,
        "MetaLeft" => 0x37,
        "ShiftLeft" => 0x38,
        "CapsLock" => 0x39,
        "AltLeft" => 0x3A,
        "ControlLeft" => 0x3B,
        "ShiftRight" => 0x3C,
        "AltRight" => 0x3D,
        "ControlRight" => 0x3E,
        "Insert" => 0x72,
        "Home" => 0x73,
        "PageUp" => 0x74,
        "Delete" => 0x75,
        "End" => 0x77,
        "PageDown" => 0x79,
        "ArrowLeft" => 0x7B,
        "ArrowRight" => 0x7C,
        "ArrowDown" => 0x7D,
        "ArrowUp" => 0x7E,
        _ => return None,
    })
}

#[inline]
fn single_digit(text: &str) -> Option<usize> {
    let [b @ b'0'..=b'9'] = text.as_bytes() else { return None };
    Some(usize::from(b - b'0'))
}

fn modifier_flag(code: &str) -> Option<u64> {
    Some(match code {
        "ShiftLeft" | "ShiftRight" => flag::SHIFT,
        "ControlLeft" | "ControlRight" => flag::CONTROL,
        "AltLeft" | "AltRight" => flag::OPTION,
        "MetaLeft" | "MetaRight" => flag::COMMAND,
        "CapsLock" => flag::CAPS_LOCK,
        _ => return None,
    })
}

/// Characters AppKit puts on named keys (NSEvent function-key range).
fn named_characters(key: &str) -> Option<&'static str> {
    Some(match key {
        "Enter" => "\r",
        "Tab" => "\t",
        "Backspace" => "\u{7F}",
        "Escape" => "\u{1B}",
        " " => " ",
        "ArrowUp" => "\u{F700}",
        "ArrowDown" => "\u{F701}",
        "ArrowLeft" => "\u{F702}",
        "ArrowRight" => "\u{F703}",
        "Insert" => "\u{F746}",
        "Delete" => "\u{F728}",
        "Home" => "\u{F729}",
        "End" => "\u{F72B}",
        "PageUp" => "\u{F72C}",
        "PageDown" => "\u{F72D}",
        "F1" => "\u{F704}",
        "F2" => "\u{F705}",
        "F3" => "\u{F706}",
        "F4" => "\u{F707}",
        "F5" => "\u{F708}",
        "F6" => "\u{F709}",
        "F7" => "\u{F70A}",
        "F8" => "\u{F70B}",
        "F9" => "\u{F70C}",
        "F10" => "\u{F70D}",
        "F11" => "\u{F70E}",
        "F12" => "\u{F70F}",
        _ => return None,
    })
}

fn unshifted_symbol(code: &str) -> Option<&'static str> {
    Some(match code {
        "Equal" => "=",
        "Minus" => "-",
        "BracketRight" => "]",
        "BracketLeft" => "[",
        "Quote" => "'",
        "Semicolon" => ";",
        "Backslash" => "\\",
        "Comma" => ",",
        "Slash" => "/",
        "Period" => ".",
        "Backquote" => "`",
        "Space" => " ",
        _ => return None,
    })
}

#[inline]
fn unshifted_symbol_code_byte(byte: u8) -> Option<&'static str> {
    Some(match byte {
        b'=' => "Equal",
        b'-' => "Minus",
        b']' => "BracketRight",
        b'[' => "BracketLeft",
        b'\'' => "Quote",
        b';' => "Semicolon",
        b'\\' => "Backslash",
        b',' => "Comma",
        b'/' => "Slash",
        b'.' => "Period",
        b'`' => "Backquote",
        b' ' => "Space",
        _ => return None,
    })
}

#[inline]
fn shifted_symbol_byte(byte: u8) -> Option<&'static str> {
    Some(match byte {
        b'!' => "Digit1",
        b'@' => "Digit2",
        b'#' => "Digit3",
        b'$' => "Digit4",
        b'%' => "Digit5",
        b'^' => "Digit6",
        b'&' => "Digit7",
        b'*' => "Digit8",
        b'(' => "Digit9",
        b')' => "Digit0",
        b'+' => "Equal",
        b'_' => "Minus",
        b'}' => "BracketRight",
        b'{' => "BracketLeft",
        b'"' => "Quote",
        b':' => "Semicolon",
        b'|' => "Backslash",
        b'<' => "Comma",
        b'?' => "Slash",
        b'>' => "Period",
        b'~' => "Backquote",
        _ => return None,
    })
}

fn is_function_key(code: &str) -> bool {
    matches!(
        code,
        "ArrowLeft"
            | "ArrowRight"
            | "ArrowDown"
            | "ArrowUp"
            | "Home"
            | "End"
            | "PageUp"
            | "PageDown"
            | "Delete"
            | "Insert"
            | "F1"
            | "F2"
            | "F3"
            | "F4"
            | "F5"
            | "F6"
            | "F7"
            | "F8"
            | "F9"
            | "F10"
            | "F11"
            | "F12"
    )
}

fn is_numeric_pad(code: &str) -> bool {
    matches!(
        code,
        "NumpadDecimal"
            | "NumpadMultiply"
            | "NumpadAdd"
            | "NumpadDivide"
            | "NumpadEnter"
            | "NumpadSubtract"
            | "NumpadEqual"
            | "ArrowLeft"
            | "ArrowRight"
            | "ArrowDown"
            | "ArrowUp"
    ) || code.strip_prefix("Numpad").and_then(single_digit).is_some()
}

/// Meta shortcuts WebKit handles as editing commands (ASCII case-insensitive).
#[inline]
fn editing_command(character: &str) -> Option<&'static str> {
    let [b] = character.as_bytes() else { return None };
    Some(match b.to_ascii_lowercase() {
        b'a' => "selectAll:",
        b'c' => "copy:",
        b'x' => "cut:",
        b'v' => "paste:",
        b'z' => "undo:",
        _ => return None,
    })
}

#[inline]
fn is_single(text: &str) -> bool {
    if text.len() == 1 {
        return true;
    }
    let mut chars = text.chars();
    chars.next().is_some() && chars.next().is_none()
}

fn code_for_key_cow(key: &str) -> Option<Cow<'_, str>> {
    if let [b] = key.as_bytes() {
        return match *b {
            b' ' => Some(Cow::Borrowed("Space")),
            b'a'..=b'z' => KEY_CODES.get(usize::from(*b - b'a')).copied().map(Cow::Borrowed),
            b'A'..=b'Z' => KEY_CODES.get(usize::from(*b - b'A')).copied().map(Cow::Borrowed),
            b'0'..=b'9' => DIGIT_CODES.get(usize::from(*b - b'0')).copied().map(Cow::Borrowed),
            other => unshifted_symbol_code_byte(other)
                .or_else(|| shifted_symbol_byte(other))
                .map(Cow::Borrowed),
        };
    }
    if virtual_key(key).is_some() {
        return Some(Cow::Borrowed(key));
    }
    if !is_single(key) {
        return None;
    }
    let scalar = key.to_lowercase().chars().next()? as u32;
    if (97..=122).contains(&scalar) {
        return Some(Cow::Owned(format!("Key{}", key.to_uppercase())));
    }
    if (48..=57).contains(&scalar) {
        return Some(Cow::Owned(format!("Digit{key}")));
    }
    None
}

/// The `code` of a key given without one (`"a"`, `"Enter"`, `"#"`).
pub fn code_for_key(key: &str) -> Option<String> {
    code_for_key_cow(key).map(Cow::into_owned)
}

/// Whether typing `key` on a US layout holds Shift (`"A"`, `"#"`).
pub fn needs_shift(key: &str) -> bool {
    if let [b] = key.as_bytes() {
        return b.is_ascii_uppercase() || shifted_symbol_byte(*b).is_some();
    }
    let mut chars = key.chars();
    let (Some(ch), None) = (chars.next(), chars.next()) else {
        return false;
    };
    !ch.to_lowercase().eq(std::iter::once(ch))
}

/// The flags of the runtime's modifier names (`Shift`, `Control`, `Alt`, `Meta`).
pub fn flags_named(names: &[String]) -> u64 {
    names.iter().fold(0, |flags, name| {
        flags
            | match name.as_str() {
                "Shift" => flag::SHIFT,
                "Control" => flag::CONTROL,
                "Alt" => flag::OPTION,
                "Meta" => flag::COMMAND,
                _ => 0,
            }
    })
}

/// The unshifted character of a printable key on a US layout.
fn base<'a>(code: &'a str, key: &'a str) -> Cow<'a, str> {
    if let Some(letter) = code.strip_prefix("Key") {
        if let [b @ b'A'..=b'Z'] = letter.as_bytes() {
            if let Some(&lower) = LOWER_LETTERS.get(usize::from(b - b'A')) {
                return Cow::Borrowed(lower);
            }
        } else if is_single(letter) {
            return Cow::Owned(letter.to_lowercase());
        }
    }
    if let Some(digit) = code.strip_prefix("Digit")
        && is_single(digit)
    {
        return Cow::Borrowed(digit);
    }
    if let Some(symbol) = unshifted_symbol(code) {
        return Cow::Borrowed(symbol);
    }
    if let [b] = key.as_bytes() {
        return match *b {
            b'A'..=b'Z' => LOWER_LETTERS
                .get(usize::from(*b - b'A'))
                .copied()
                .map_or_else(|| Cow::Owned(key.to_ascii_lowercase()), Cow::Borrowed),
            _ => Cow::Borrowed(key),
        };
    }
    if is_single(key) { Cow::Owned(key.to_lowercase()) } else { Cow::Borrowed("") }
}

/// Resolves a key; `None` when it has no macOS virtual key (the caller inserts `text` through
/// the text input client instead).
pub fn resolve(
    key: &str,
    code: &str,
    text: Option<&str>,
    modifiers: &[String],
) -> Option<KeyStroke> {
    let code = if code.is_empty() {
        code_for_key_cow(key).unwrap_or(Cow::Borrowed(""))
    } else {
        Cow::Borrowed(code)
    };
    let key_code = virtual_key(&code)?;
    let mut flags = flags_named(modifiers);
    if let Some(modifier) = modifier_flag(&code) {
        return Some(KeyStroke {
            key_code,
            modifier_flags: flags | modifier,
            characters: String::new(),
            characters_ignoring_modifiers: String::new(),
            is_modifier: true,
            editing_command: None,
        });
    }
    let named = named_characters(key);
    let ignoring = match named {
        Some(named_str) => Cow::Borrowed(named_str),
        None => base(&code, key),
    };
    if needs_shift(key) {
        flags |= flag::SHIFT;
    }
    let control = match ignoring.as_bytes() {
        [b @ b'a'..=b'z'] => char::from_u32(u32::from(*b) - 96),
        _ => None,
    };
    // Key-up carries no text from the runtime; the event still needs the key's characters so
    // keyup reports the same key as keydown.
    let characters = if flags & flag::CONTROL != 0
        && let Some(ctrl) = control
    {
        String::from(ctrl)
    } else if flags & flag::COMMAND != 0 {
        ignoring.as_ref().to_owned()
    } else if let Some(named_str) = named {
        named_str.to_owned()
    } else if let Some(t) = text {
        t.to_owned()
    } else if is_single(key) {
        key.to_owned()
    } else {
        String::new()
    };
    if is_function_key(&code) {
        flags |= flag::FUNCTION;
    }
    if is_numeric_pad(&code) {
        flags |= flag::NUMERIC_PAD;
    }
    let command = if flags & flag::COMMAND != 0 { editing_command(&ignoring) } else { None };
    let editing_command =
        if flags & flag::SHIFT != 0 && command == Some("undo:") { Some("redo:") } else { command };
    Some(KeyStroke {
        key_code,
        modifier_flags: flags,
        characters,
        characters_ignoring_modifiers: ignoring.into_owned(),
        is_modifier: false,
        editing_command: editing_command.map(str::to_owned),
    })
}

/// A mouse button of a driver `input.mouse` call.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Button {
    Left,
    Right,
    Middle,
}

/// The AppKit event types for a driver `input.mouse` call, with the buttons held across calls: a
/// move while a button is down is a drag, as WebKit expects for selections and HTML5 drag starts.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct MouseEventPlan {
    held: Vec<Button>,
}

impl MouseEventPlan {
    /// A plan holding `held`.
    pub fn new(held: impl IntoIterator<Item = Button>) -> Self {
        let mut plan = Self::default();
        for button in held {
            plan.hold(button);
        }
        plan
    }

    /// The held buttons, in left, right, middle order.
    pub fn held(&self) -> Vec<Button> {
        [Button::Left, Button::Right, Button::Middle]
            .into_iter()
            .filter(|button| self.held.contains(button))
            .collect()
    }

    fn hold(&mut self, button: Button) {
        if !self.held.contains(&button) {
            self.held.push(button);
        }
    }

    /// The event type for one call; `None` for a wheel (a scroll event) or an unknown type.
    /// Updates the held buttons.
    pub fn event_type(&mut self, kind: &str, button: Button) -> Option<&'static str> {
        match kind {
            "move" => Some(if self.held.contains(&Button::Left) {
                "leftMouseDragged"
            } else if self.held.contains(&Button::Right) {
                "rightMouseDragged"
            } else if self.held.contains(&Button::Middle) {
                "otherMouseDragged"
            } else {
                "mouseMoved"
            }),
            "down" => {
                self.hold(button);
                Some(match button {
                    Button::Left => "leftMouseDown",
                    Button::Right => "rightMouseDown",
                    Button::Middle => "otherMouseDown",
                })
            }
            "up" => {
                self.held.retain(|held| *held != button);
                Some(match button {
                    Button::Left => "leftMouseUp",
                    Button::Right => "rightMouseUp",
                    Button::Middle => "otherMouseUp",
                })
            }
            _ => None,
        }
    }
}

/// A point.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

/// CSS pixels from the viewport's top-left to the web view's own coordinates, given the page
/// scale (`pageZoom * magnification`).
pub fn view_point(css: Point, scale: f64, view_height: f64, flipped: bool) -> Point {
    let factor = if scale > 0.0 { scale } else { 1.0 };
    let x = css.x * factor;
    let y = css.y * factor;
    Point { x, y: if flipped { y } else { view_height - y } }
}

#[derive(Deserialize)]
struct KeyRequest {
    key: String,
    #[serde(default)]
    code: String,
    #[serde(default)]
    text: Option<String>,
    #[serde(default)]
    modifiers: Vec<String>,
}

#[derive(Deserialize)]
struct MouseRequest {
    #[serde(default)]
    held: Vec<Button>,
    #[serde(rename = "type")]
    kind: String,
    #[serde(default = "left")]
    button: Button,
}

fn left() -> Button {
    Button::Left
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ViewPointRequest {
    css: Point,
    #[serde(default)]
    scale: f64,
    #[serde(default)]
    view_height: f64,
    #[serde(default)]
    flipped: bool,
}

fn parse<T: serde::de::DeserializeOwned>(request: Value) -> Result<T, OpError> {
    serde_json::from_value(request).map_err(|error| OpError::Invalid(error.to_string()))
}

/// Answers the `browser_rules_input_*` ops; `None` for any other op.
pub fn call(op: &str, request: Value) -> Option<Result<Value, OpError>> {
    let answer = match op {
        "browser_rules_input_key_stroke" => parse::<KeyRequest>(request).map(|request| {
            json!(resolve(&request.key, &request.code, request.text.as_deref(), &request.modifiers))
        }),
        "browser_rules_input_mouse_event" => parse::<MouseRequest>(request).map(|request| {
            let mut plan = MouseEventPlan::new(request.held);
            let event_type = plan.event_type(&request.kind, request.button);
            json!({"eventType": event_type, "held": plan.held()})
        }),
        "browser_rules_input_view_point" => parse::<ViewPointRequest>(request).map(|request| {
            json!(view_point(request.css, request.scale, request.view_height, request.flipped))
        }),
        _ => return None,
    };
    Some(answer)
}
