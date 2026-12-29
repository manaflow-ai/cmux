//! Trusted input through `Input.dispatch*` (events reach the page with
//! `isTrusted === true`, as the WebKit driver's native events do).

use super::driver::Inner;
use super::keys::{implied_text, modifier_bits, mouse_button, virtual_key_code};
use crate::protocol::{DriverError, ErrorCode, required_str, timeout_of};
use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use std::time::{Duration, Instant};

/// At most this long for the page's touch probe before a press (a busy page
/// answers later; then the press goes as mouse, as before cx-3ny35).
const TOUCH_PROBE_WAIT: Duration = Duration::from_secs(2);

impl Inner {
    pub(super) fn mouse(&self, params: &Value) -> Result<Value, DriverError> {
        let session = self.session(params)?;
        let deadline = crate::protocol::deadline_after(timeout_of(params));
        let kind = required_str(params, "type")?;
        let modifiers = modifier_bits(params)?;
        let (button, bit) = mouse_button(params.get("button").and_then(Value::as_str))?;
        let click_count = params.get("clickCount").and_then(Value::as_i64).unwrap_or(1);
        let (x, y, buttons) = {
            let mut state = self.lock();
            let tab = state
                .tabs
                .get_mut(&session.target_id)
                .ok_or_else(|| DriverError::closed(format!("Tab {} closed", session.target_id)))?;
            let x = params.get("x").and_then(Value::as_f64).unwrap_or(tab.mouse.0);
            let y = params.get("y").and_then(Value::as_f64).unwrap_or(tab.mouse.1);
            tab.mouse = (x, y);
            match kind {
                "down" => tab.buttons |= bit,
                "up" => tab.buttons &= !bit,
                _ => {}
            }
            (x, y, tab.buttons)
        };
        // The tab keeps CSS px (`tab.mouse`); Chromium gets view points.
        let (x, y) = self.input_point((x, y));
        if kind != "wheel" && self.touch_input(&session, kind, deadline) {
            return self.touch(&session, kind, (x, y), buttons, modifiers, deadline);
        }
        let mut event = json!({"x": x, "y": y, "modifiers": modifiers, "buttons": buttons});
        match kind {
            "move" => {
                event.set("type", json!("mouseMoved"));
                event.set("button", json!(pressed_button(buttons)));
            }
            "down" => {
                event.set("type", json!("mousePressed"));
                event.set("button", json!(button));
                event.set("clickCount", json!(click_count));
            }
            "up" => {
                event.set("type", json!("mouseReleased"));
                event.set("button", json!(button));
                event.set("clickCount", json!(click_count));
            }
            "wheel" => {
                event.set("type", json!("mouseWheel"));
                event.set("button", json!("none"));
                // Deltas are view points too under the emulation scale.
                let scale = self.input_scale();
                event.set(
                    "deltaX",
                    json!(params.get("deltaX").and_then(Value::as_f64).unwrap_or(0.0) * scale),
                );
                event.set(
                    "deltaY",
                    json!(params.get("deltaY").and_then(Value::as_f64).unwrap_or(0.0) * scale),
                );
            }
            other => return Err(DriverError::invalid(format!("Unknown mouse event {other}"))),
        }
        let sent = self.send_until(&session, "Input.dispatchMouseEvent", event, deadline);
        self.released(kind, sent)?;
        Ok(Value::Null)
    }

    /// A release whose tab closed before Chromium answered it was delivered:
    /// the page closed itself in response (a button whose click handler calls
    /// `window.close()`), and Chromium drops the reply with the tab's CDP
    /// session. On a loaded machine the detach wins the race with the reply
    /// (run 47624495865: a popup's own close button failed the click with
    /// "Target closed: CDP session … detached"). Playwright's click resolves
    /// there too. A press, or a release to a browser that is gone (the
    /// connection closed), still fails.
    fn released(&self, kind: &str, sent: Result<Value, DriverError>) -> Result<Value, DriverError> {
        match sent {
            Err(error)
                if kind == "up"
                    && error.code == ErrorCode::Closed
                    && self.conn.closed_reason().is_none() =>
            {
                Ok(Value::Null)
            }
            other => other,
        }
    }

    /// Whether this pointer event goes as touch: the app announced touch
    /// emulation, or (DevTools device mode, which the app is not told about)
    /// the page reports touch points at the press. A press decides for its
    /// moves and its release; a hover move between presses follows the last one.
    fn touch_input(&self, session: &super::driver::Session, kind: &str, deadline: Instant) -> bool {
        let announced = self.touch_emulation.load(std::sync::atomic::Ordering::Relaxed);
        if kind != "down" {
            return announced
                || self.lock().tabs.get(&session.target_id).is_some_and(|tab| tab.touch_press);
        }
        let touch = announced || self.page_has_touch(session, deadline);
        if let Some(tab) = self.lock().tabs.get_mut(&session.target_id) {
            tab.touch_press = touch;
        }
        touch
    }

    /// `navigator.maxTouchPoints` above 0: Chromium's touch emulation is on
    /// (whoever set it). Any error reads as no touch, the mouse path.
    fn page_has_touch(&self, session: &super::driver::Session, deadline: Instant) -> bool {
        let wait = deadline.saturating_duration_since(Instant::now()).min(TOUCH_PROBE_WAIT);
        self.conn
            .call(
                Some(&session.session_id),
                "Runtime.evaluate",
                json!({"expression": "navigator.maxTouchPoints", "returnByValue": true}),
                wait,
            )
            .ok()
            .and_then(|reply| {
                reply.get("result").and_then(|r| r.get("value")).and_then(Value::as_i64)
            })
            .is_some_and(|points| points > 0)
    }

    /// Pointer input on a touch-emulating tab (cx-3ny35): a press is a
    /// touch start, a move with a button held a touch move, a release a touch
    /// end, which Chromium turns into the tap's click. A hover move has no
    /// touch form and sends nothing. The wheel stays a mouse wheel.
    fn touch(
        &self,
        session: &super::driver::Session,
        kind: &str,
        (x, y): (f64, f64),
        buttons: i64,
        modifiers: i64,
        deadline: Instant,
    ) -> Result<Value, DriverError> {
        let point = json!([{"x": x, "y": y}]);
        let (kind, points) = match kind {
            "down" => ("touchStart", point),
            "move" if buttons != 0 => ("touchMove", point),
            "move" => return Ok(Value::Null),
            "up" => ("touchEnd", json!([])),
            other => return Err(DriverError::invalid(format!("Unknown mouse event {other}"))),
        };
        let event = json!({"type": kind, "touchPoints": points, "modifiers": modifiers});
        let sent = self.send_until(session, "Input.dispatchTouchEvent", event, deadline);
        self.released(if kind == "touchEnd" { "up" } else { kind }, sent)?;
        Ok(Value::Null)
    }

    pub(super) fn key(&self, params: &Value) -> Result<Value, DriverError> {
        let session = self.session(params)?;
        let deadline = crate::protocol::deadline_after(timeout_of(params));
        let kind = required_str(params, "type")?;
        let key = required_str(params, "key")?;
        let code = params.get("code").and_then(Value::as_str).unwrap_or("");
        let modifiers = modifier_bits(params)?;
        let location = params.get("location").and_then(Value::as_i64).unwrap_or(0);
        let vk = virtual_key_code(code, key);
        {
            let mut state = self.lock();
            if let Some(tab) = state.tabs.get_mut(&session.target_id) {
                let same = |held: &(String, String, i64)| {
                    if code.is_empty() { held.0 == key } else { held.1 == code }
                };
                match kind {
                    "down" if !tab.held_keys.iter().any(same) => {
                        tab.held_keys.push((key.to_owned(), code.to_owned(), location));
                    }
                    "up" => tab.held_keys.retain(|held| !same(held)),
                    _ => {}
                }
            }
        }
        let mut event = json!({
            "key": key,
            "code": code,
            "modifiers": modifiers,
            "windowsVirtualKeyCode": vk,
            "nativeVirtualKeyCode": vk,
            "location": location,
            "isKeypad": location == 3,
            "autoRepeat": params.get("autoRepeat").and_then(Value::as_bool).unwrap_or(false),
        });
        match kind {
            "down" => {
                let text = params
                    .get("text")
                    .and_then(Value::as_str)
                    .filter(|text| !text.is_empty())
                    .or_else(|| implied_text(key, modifiers));
                match text {
                    Some(text) => {
                        event.set("type", json!("keyDown"));
                        event.set("text", json!(text));
                        event.set("unmodifiedText", json!(text));
                    }
                    None => {
                        event.set("type", json!("rawKeyDown"));
                    }
                }
                let commands = editing_commands(code, modifiers);
                if !commands.is_empty() {
                    event.set("commands", json!(commands));
                }
            }
            "up" => {
                event.set("type", json!("keyUp"));
            }
            other => return Err(DriverError::invalid(format!("Unknown key event {other}"))),
        }
        let sent = self.send_until(&session, "Input.dispatchKeyEvent", event, deadline);
        self.released(kind, sent)?;
        Ok(Value::Null)
    }

    /// Releases what the sessions left pressed in a tab (driver-protocol.md
    /// "Sessions and tabs"): a key-up per held key, last pressed first, with
    /// the modifiers still held, then a button-up per held mouse button at
    /// the last mouse position. Trusted events, like every input.
    pub(super) fn release_held_input(&self, target_id: &str) -> Result<(), DriverError> {
        let (keys, buttons, (x, y)) = {
            let mut state = self.lock();
            let Some(tab) = state.tabs.get_mut(target_id) else { return Ok(()) };
            let held = (std::mem::take(&mut tab.held_keys), tab.buttons, tab.mouse);
            tab.buttons = 0;
            held
        };
        if keys.is_empty() && buttons == 0 {
            return Ok(());
        }
        let session = self.session(&json!({"targetId": target_id}))?;
        let deadline = crate::protocol::deadline_after(super::driver::INTERNAL_TIMEOUT);
        let (x, y) = self.input_point((x, y));
        let modifier = |key: &str| match key {
            "Alt" => 1,
            "Control" => 2,
            "Meta" => 4,
            "Shift" => 8,
            _ => 0,
        };
        for (i, (key, code, location)) in keys.iter().enumerate().rev() {
            let modifiers: i64 = keys
                .get(..i)
                .unwrap_or_default()
                .iter()
                .map(|held| modifier(&held.0))
                .fold(0, |a, b| a | b);
            let vk = virtual_key_code(code, key);
            let event = json!({
                "type": "keyUp", "key": key, "code": code, "modifiers": modifiers,
                "windowsVirtualKeyCode": vk, "nativeVirtualKeyCode": vk,
                "location": location, "isKeypad": *location == 3,
            });
            self.send_until(&session, "Input.dispatchKeyEvent", event, deadline)?;
        }
        let touch_press = self.lock().tabs.get(target_id).is_some_and(|tab| tab.touch_press);
        if buttons != 0
            && (touch_press || self.touch_emulation.load(std::sync::atomic::Ordering::Relaxed))
        {
            let event = json!({"type": "touchCancel", "touchPoints": []});
            self.send_until(&session, "Input.dispatchTouchEvent", event, deadline)?;
            return Ok(());
        }
        let mut left = buttons;
        for (bit, button) in [(1, "left"), (2, "right"), (4, "middle")] {
            if buttons & bit == 0 {
                continue;
            }
            left &= !bit;
            let event = json!({
                "type": "mouseReleased", "x": x, "y": y, "button": button,
                "buttons": left, "clickCount": 1, "modifiers": 0,
            });
            self.send_until(&session, "Input.dispatchMouseEvent", event, deadline)?;
        }
        Ok(())
    }

    pub(super) fn insert_text(&self, params: &Value) -> Result<Value, DriverError> {
        let session = self.session(params)?;
        let text = required_str(params, "text")?;
        self.send_until(
            &session,
            "Input.insertText",
            json!({"text": text}),
            crate::protocol::deadline_after(timeout_of(params)),
        )?;
        Ok(Value::Null)
    }
}

fn pressed_button(buttons: i64) -> &'static str {
    if buttons & 1 != 0 {
        "left"
    } else if buttons & 2 != 0 {
        "right"
    } else if buttons & 4 != 0 {
        "middle"
    } else {
        "none"
    }
}

/// The macOS editing command table, sent as `commands` on every platform.
///
/// The REPL keyboard is macOS's everywhere (the runtime maps ControlOrMeta
/// to Meta), but Chromium runs Meta shortcuts natively nowhere: macOS
/// Chromium needs `commands` (as Playwright sends them), and Linux and
/// Windows Chromium bind these edits to Control. Chromium runs a key's
/// commands only when the page did not prevent the keydown, so a page that
/// handles the key keeps it. Meta+B/I/U format rich text as Chrome's editor
/// does for Command+B/I/U (classic cmux: BrowserReplFrameGate+FormattingShortcut).
pub(super) fn editing_commands(code: &str, modifiers: i64) -> Vec<&'static str> {
    const ALT: i64 = 1;
    const CONTROL: i64 = 2;
    const META: i64 = 4;
    const SHIFT: i64 = 8;
    let shift = modifiers & SHIFT != 0;
    let command = match (modifiers & (ALT | CONTROL | META), code) {
        (META, "KeyA") => "selectAll",
        (META, "KeyB") => "bold",
        (META, "KeyI") => "italic",
        (META, "KeyU") => "underline",
        (META, "KeyZ") if shift => "redo",
        (META, "KeyZ") => "undo",
        (META, "Backspace") => "deleteToBeginningOfLine",
        (ALT, "Backspace") => "deleteWordBackward",
        (META, "ArrowLeft") if shift => "moveToBeginningOfLineAndModifySelection",
        (META, "ArrowLeft") => "moveToBeginningOfLine",
        (META, "ArrowRight") if shift => "moveToEndOfLineAndModifySelection",
        (META, "ArrowRight") => "moveToEndOfLine",
        (META, "ArrowUp") if shift => "moveToBeginningOfDocumentAndModifySelection",
        (META, "ArrowUp") => "moveToBeginningOfDocument",
        (META, "ArrowDown") if shift => "moveToEndOfDocumentAndModifySelection",
        (META, "ArrowDown") => "moveToEndOfDocument",
        (ALT, "ArrowLeft") if shift => "moveWordLeftAndModifySelection",
        (ALT, "ArrowLeft") => "moveWordLeft",
        (ALT, "ArrowRight") if shift => "moveWordRightAndModifySelection",
        (ALT, "ArrowRight") => "moveWordRight",
        _ => return Vec::new(),
    };
    vec![command]
}

#[cfg(test)]
#[path = "input_tests.rs"]
mod tests;
