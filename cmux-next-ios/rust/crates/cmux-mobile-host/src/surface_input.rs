//! A surface viewer's input (`surface.rs`), as the lines the app's simulator source takes.
//!
//! A phone's viewer sends any key with its modifiers, any button, any text and the wheel (T45,
//! Aziz, 2026-12-06: "remove every single thing that blocks the phone from doing something on
//! the mac"): the app applies what the simulator takes and ignores the rest. A machine peer's
//! viewer keeps the rules a phone had before T45: touches, text up to [`MAX_TEXT_BYTES`], the
//! keys in [`KEYS`] and the buttons in [`BUTTONS`].

use serde_json::{Value, json};

/// The hello cap hostd adds for a phone's viewer. A phone's own `hello` never reaches a host
/// (`browser::filter_phone_frame`), so only hostd says it.
pub const FULL_INPUT: &str = "input.full";
/// Keys a viewer holds down at once (released when it goes): a bound on hostd's memory.
pub const MAX_HELD_KEYS: usize = 64;
/// The longest text one input event of a machine peer types.
const MAX_TEXT_BYTES: usize = 4096;
/// Keys a machine peer may press on a simulator (DOM `code` names; the app maps them to HID
/// usages). Letters and symbols arrive as text.
const KEYS: &[&str] =
    &["Backspace", "Enter", "Tab", "Escape", "Delete", "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown"];
/// Hardware buttons a machine peer may press on a simulator.
const BUTTONS: &[&str] = &["home", "lock"];

/// The app line for one input event (the JSON of an rd `service` input), or None for an event
/// a surface does not take. `touching` is whether a finger is down (a mouse-style `move` with no
/// button is no touch). `full`: a phone's viewer ([`FULL_INPUT`]).
pub fn input_line(event: &Value, touching: &mut bool, full: bool) -> Option<Value> {
    let unit = |v: Option<f64>| v.filter(|v| v.is_finite()).map(|v| v.clamp(0.0, 1.0));
    match event.get("e").and_then(Value::as_str)? {
        "pointer" => {
            let x = unit(event.get("x").and_then(Value::as_f64))?;
            let y = unit(event.get("y").and_then(Value::as_f64))?;
            let phase = match event.get("kind").and_then(Value::as_str)? {
                "down" => {
                    *touching = true;
                    "began"
                }
                "move" if *touching => "moved",
                "up" if *touching => {
                    *touching = false;
                    "ended"
                }
                _ => return None,
            };
            Some(json!({"t": "touch", "phase": phase, "x": x, "y": y}))
        }
        "ime_commit" => {
            let text = event.get("text").and_then(Value::as_str)?;
            let control = |c: char| c.is_control() && c != '\n' && c != '\t';
            if text.is_empty() || !full && (text.len() > MAX_TEXT_BYTES || text.chars().any(control)) {
                return None;
            }
            Some(json!({"t": "text", "text": text}))
        }
        "key" => {
            let code = event.get("code").and_then(Value::as_str).filter(|code| !code.is_empty())?;
            let down = event.get("down").and_then(Value::as_bool)?;
            if !full {
                return KEYS.contains(&code).then(|| json!({"t": "key", "key": code, "down": down}));
            }
            let modifiers = event.get("modifiers").and_then(Value::as_u64).unwrap_or(0);
            Some(json!({"t": "key", "key": code, "down": down, "modifiers": modifiers}))
        }
        "button" => {
            let button = event.get("button").and_then(Value::as_str).filter(|button| !button.is_empty())?;
            (full || BUTTONS.contains(&button)).then(|| json!({"t": "button", "button": button}))
        }
        "wheel" if full => {
            let x = unit(event.get("x").and_then(Value::as_f64))?;
            let y = unit(event.get("y").and_then(Value::as_f64))?;
            let delta =
                |key: &str| event.get(key).and_then(Value::as_f64).filter(|v| v.is_finite()).unwrap_or(0.0);
            Some(json!({"t": "wheel", "x": x, "y": y, "dx": delta("dx"), "dy": delta("dy")}))
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pointer(kind: &str, x: f64, y: f64) -> Value {
        json!({"e": "pointer", "kind": kind, "x": x, "y": y})
    }

    /// Touches are the same for every viewer.
    #[test]
    fn touches_are_clamped_to_the_screen() {
        for full in [false, true] {
            let mut touching = false;
            // A hover move before any touch is nothing.
            assert_eq!(input_line(&pointer("move", 0.5, 0.5), &mut touching, full), None);
            assert_eq!(
                input_line(&pointer("down", 0.25, 0.75), &mut touching, full),
                Some(json!({"t": "touch", "phase": "began", "x": 0.25, "y": 0.75}))
            );
            // Points outside the screen are clamped to its edge.
            assert_eq!(
                input_line(&pointer("move", 1.5, -2.0), &mut touching, full),
                Some(json!({"t": "touch", "phase": "moved", "x": 1.0, "y": 0.0}))
            );
            assert_eq!(input_line(&pointer("up", 0.3, 0.3), &mut touching, full).unwrap()["phase"], "ended");
            assert!(!touching);
        }
    }

    /// T45: a machine peer's viewer keeps the short lists a phone had.
    #[test]
    fn a_machine_peer_presses_only_the_listed_keys_and_buttons() {
        let mut touching = false;
        let line = |event: Value, touching: &mut bool| input_line(&event, touching, false);
        assert_eq!(
            line(json!({"e": "ime_commit", "text": "héllo"}), &mut touching),
            Some(json!({"t": "text", "text": "héllo"}))
        );
        assert_eq!(line(json!({"e": "ime_commit", "text": "a\u{1b}b"}), &mut touching), None);
        assert_eq!(
            line(json!({"e": "ime_commit", "text": "x".repeat(MAX_TEXT_BYTES + 1)}), &mut touching),
            None
        );
        assert_eq!(
            line(json!({"e": "key", "code": "Backspace", "down": true}), &mut touching),
            Some(json!({"t": "key", "key": "Backspace", "down": true}))
        );
        assert_eq!(line(json!({"e": "key", "code": "MetaLeft", "down": true}), &mut touching), None);
        assert_eq!(
            line(json!({"e": "button", "button": "home"}), &mut touching),
            Some(json!({"t": "button", "button": "home"}))
        );
        assert_eq!(line(json!({"e": "button", "button": "siri"}), &mut touching), None);
        assert_eq!(line(json!({"e": "wheel", "x": 0.1, "y": 0.1, "dy": 3.0}), &mut touching), None);
    }

    /// T45: a phone's viewer was held to 9 keys, Home and Lock, 4 KiB of text with no control
    /// characters, no modifiers and no wheel.
    #[test]
    fn t45_a_phone_sends_any_key_button_text_and_the_wheel() {
        let mut touching = false;
        let line = |event: Value, touching: &mut bool| input_line(&event, touching, true);
        assert_eq!(
            line(json!({"e": "key", "code": "KeyH", "down": true, "modifiers": 8}), &mut touching),
            Some(json!({"t": "key", "key": "KeyH", "down": true, "modifiers": 8}))
        );
        assert_eq!(
            line(json!({"e": "key", "code": "MetaLeft", "down": false}), &mut touching),
            Some(json!({"t": "key", "key": "MetaLeft", "down": false, "modifiers": 0}))
        );
        for button in ["siri", "volume-up", "app-switch"] {
            assert_eq!(
                line(json!({"e": "button", "button": button}), &mut touching),
                Some(json!({"t": "button", "button": button}))
            );
        }
        let long = "x".repeat(MAX_TEXT_BYTES * 4);
        assert_eq!(line(json!({"e": "ime_commit", "text": long}), &mut touching).unwrap()["text"], long);
        assert_eq!(
            line(json!({"e": "ime_commit", "text": "a\u{1b}b"}), &mut touching),
            Some(json!({"t": "text", "text": "a\u{1b}b"}))
        );
        assert_eq!(
            line(json!({"e": "wheel", "x": 0.5, "y": 2.0, "dx": 0.0, "dy": -3.5}), &mut touching),
            Some(json!({"t": "wheel", "x": 0.5, "y": 1.0, "dx": 0.0, "dy": -3.5}))
        );
        // Still no event a surface does not take, and still no empty one.
        assert_eq!(line(json!({"e": "ime_commit", "text": ""}), &mut touching), None);
        assert_eq!(line(json!({"e": "key", "code": "", "down": true}), &mut touching), None);
        assert_eq!(line(json!({"e": "pinch", "scale": 2.0}), &mut touching), None);
    }
}
