//! The bluetooth iPhone driver's rules (plans/cmux-next/iphone-use.md, Swift
//! `BluetoothIPhoneDriver`): the Mac presents itself to a paired iPhone as a
//! classic Bluetooth HID keyboard and pointer, which AssistiveTouch follows.
//! This module owns the bytes: the HID report map, the SDP service record in
//! the form bluetoothd takes it, every input report, and the plan that turns
//! one phone input (tap, swipe, text, key, button) into timed reports. Swift
//! only publishes the record and writes the planned reports to the L2CAP
//! interrupt channel.
use serde::{Deserialize, Serialize};

use crate::input::{self, OutsideScreen};

/// Report ids in [`REPORT_MAP`].
pub const KEYBOARD_REPORT: u8 = 1;
pub const MOUSE_REPORT: u8 = 2;
pub const POINTER_REPORT: u8 = 3;
pub const CONSUMER_REPORT: u8 = 4;

/// The largest absolute pointer coordinate (both axes run 0...this).
pub const POINTER_MAX: u16 = 32767;

/// DATA | INPUT, the HIDP header every interrupt-channel report starts with.
pub const HIDP_INPUT: u8 = 0xA1;

/// Keyboard (boot layout), a relative 3-button mouse with 16-bit motion, wheel
/// and pan, an absolute pointer (0...32767 per axis), and one consumer usage.
pub const REPORT_MAP: &[u8] = &[
    // 1: keyboard
    0x05,
    0x01,
    0x09,
    0x06,
    0xA1,
    0x01,
    0x85,
    KEYBOARD_REPORT, //
    0x05,
    0x07,
    0x19,
    0xE0,
    0x29,
    0xE7,
    0x15,
    0x00,
    0x25,
    0x01,
    0x75,
    0x01,
    0x95,
    0x08,
    0x81,
    0x02,
    0x95,
    0x01,
    0x75,
    0x08,
    0x81,
    0x01, //
    0x95,
    0x05,
    0x75,
    0x01,
    0x05,
    0x08,
    0x19,
    0x01,
    0x29,
    0x05,
    0x91,
    0x02,
    0x95,
    0x01,
    0x75,
    0x03,
    0x91,
    0x01, //
    0x95,
    0x06,
    0x75,
    0x08,
    0x15,
    0x00,
    0x26,
    0xFF,
    0x00,
    0x05,
    0x07,
    0x19,
    0x00,
    0x2A,
    0xFF,
    0x00,
    0x81,
    0x00, //
    0xC0, //
    // 2: relative mouse
    0x05,
    0x01,
    0x09,
    0x02,
    0xA1,
    0x01,
    0x85,
    MOUSE_REPORT,
    0x09,
    0x01,
    0xA1,
    0x00, //
    0x05,
    0x09,
    0x19,
    0x01,
    0x29,
    0x03,
    0x15,
    0x00,
    0x25,
    0x01,
    0x95,
    0x03,
    0x75,
    0x01,
    0x81,
    0x02,
    0x95,
    0x01,
    0x75,
    0x05,
    0x81,
    0x01, //
    0x05,
    0x01,
    0x09,
    0x30,
    0x09,
    0x31,
    0x16,
    0x01,
    0x80,
    0x26,
    0xFF,
    0x7F,
    0x75,
    0x10,
    0x95,
    0x02,
    0x81,
    0x06, //
    0x09,
    0x38,
    0x15,
    0x81,
    0x25,
    0x7F,
    0x75,
    0x08,
    0x95,
    0x01,
    0x81,
    0x06, //
    0x05,
    0x0C,
    0x0A,
    0x38,
    0x02,
    0x95,
    0x01,
    0x81,
    0x06, //
    0xC0,
    0xC0, //
    // 3: absolute pointer
    0x05,
    0x01,
    0x09,
    0x02,
    0xA1,
    0x01,
    0x85,
    POINTER_REPORT,
    0x09,
    0x01,
    0xA1,
    0x00, //
    0x05,
    0x09,
    0x19,
    0x01,
    0x29,
    0x03,
    0x15,
    0x00,
    0x25,
    0x01,
    0x95,
    0x03,
    0x75,
    0x01,
    0x81,
    0x02,
    0x95,
    0x01,
    0x75,
    0x05,
    0x81,
    0x01, //
    0x05,
    0x01,
    0x09,
    0x30,
    0x09,
    0x31,
    0x15,
    0x00,
    0x26,
    0xFF,
    0x7F,
    0x75,
    0x10,
    0x95,
    0x02,
    0x81,
    0x02, //
    0xC0,
    0xC0, //
    // 4: consumer control
    0x05,
    0x0C,
    0x09,
    0x01,
    0xA1,
    0x01,
    0x85,
    CONSUMER_REPORT,
    0x15,
    0x00,
    0x26,
    0xFF,
    0x03,
    0x19,
    0x00,
    0x2A,
    0xFF,
    0x03,
    0x75,
    0x10,
    0x95,
    0x01,
    0x81,
    0x00,
    0xC0,
];

// MARK: SDP record

/// One SDP data element in bluetoothd's own record form (what
/// `-[CBClassicManager addServiceWithData:]` reads and `CBClassicPeer.sdpRecordData` returns): a type byte, a
/// little-endian u16 size, then the payload. Integers and UUIDs carry 4 little-endian bytes whatever their SDP
/// width (the size field says the width), booleans 1 byte, text its bytes, and a sequence's size is its child count.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Element {
    U8(u8),
    U16(u16),
    U32(u32),
    Uuid16(u16),
    Text(Vec<u8>),
    Bool(bool),
    Seq(Vec<Element>),
}

impl Element {
    fn text(text: &str) -> Element {
        Element::Text(text.as_bytes().to_vec())
    }

    fn header(out: &mut Vec<u8>, kind: u8, size: u16) {
        out.push(kind);
        out.extend_from_slice(&size.to_le_bytes());
    }

    pub fn encode(&self, out: &mut Vec<u8>) {
        match self {
            Element::U8(value) => {
                Self::header(out, 1, 1);
                out.extend_from_slice(&u32::from(*value).to_le_bytes());
            }
            Element::U16(value) => {
                Self::header(out, 1, 2);
                out.extend_from_slice(&u32::from(*value).to_le_bytes());
            }
            Element::U32(value) => {
                Self::header(out, 1, 4);
                out.extend_from_slice(&value.to_le_bytes());
            }
            Element::Uuid16(value) => {
                Self::header(out, 3, 2);
                out.extend_from_slice(&u32::from(*value).to_le_bytes());
            }
            Element::Text(bytes) => {
                Self::header(out, 4, bytes.len() as u16);
                out.extend_from_slice(bytes);
            }
            Element::Bool(value) => {
                Self::header(out, 5, 1);
                out.push(u8::from(*value));
            }
            Element::Seq(children) => {
                Self::header(out, 6, children.len() as u16);
                for child in children {
                    child.encode(out);
                }
            }
        }
    }
}

/// The HID service record's attributes (Bluetooth HID profile 1.1.1, section 5.3).
pub fn sdp_attributes(name: &str) -> Vec<(u16, Element)> {
    use Element::*;
    let l2cap = 0x0100;
    let hidp = 0x0011;
    vec![
        (0x0001, Seq(vec![Uuid16(0x1124)])),
        (0x0004, Seq(vec![Seq(vec![Uuid16(l2cap), U16(0x0011)]), Seq(vec![Uuid16(hidp)])])),
        (0x0005, Seq(vec![Uuid16(0x1002)])),
        (0x0006, Seq(vec![U16(0x656E), U16(0x006A), U16(0x0100)])),
        (0x0009, Seq(vec![Seq(vec![Uuid16(0x1124), U16(0x0101)])])),
        (
            0x000D,
            Seq(vec![Seq(vec![Seq(vec![Uuid16(l2cap), U16(0x0013)]), Seq(vec![Uuid16(hidp)])])]),
        ),
        (0x0100, Element::text(name)),
        (0x0101, Element::text("Keyboard and pointer")),
        (0x0102, Element::text("cmux")),
        (0x0200, U16(0x0100)),
        (0x0201, U16(0x0111)),
        // Combo keyboard and pointing device.
        (0x0202, U8(0xC0)),
        (0x0203, U8(0x00)),
        (0x0204, Bool(true)),
        (0x0205, Bool(true)),
        (0x0206, Seq(vec![Seq(vec![U8(0x22), Text(REPORT_MAP.to_vec())])])),
        (0x0207, Seq(vec![Seq(vec![U16(0x0409), U16(0x0100)])])),
        (0x0209, Bool(true)),
        (0x020A, Bool(true)),
        (0x020B, U16(0x0101)),
        (0x020C, U16(0x0C80)),
        (0x020D, Bool(true)),
        (0x020E, Bool(false)),
    ]
}

/// The record `addServiceWithData:` takes: a little-endian u16 attribute count, then each attribute as its
/// little-endian u16 id and its element.
pub fn sdp_record(name: &str) -> Vec<u8> {
    let attributes = sdp_attributes(name);
    let mut out = (attributes.len() as u16).to_le_bytes().to_vec();
    for (id, element) in &attributes {
        out.extend_from_slice(&id.to_le_bytes());
        element.encode(&mut out);
    }
    out
}

// MARK: reports

/// Modifier bits of the keyboard report.
pub const CONTROL: u8 = 0x01;
pub const SHIFT: u8 = 0x02;
pub const OPTION: u8 = 0x04;
pub const COMMAND: u8 = 0x08;

/// A keyboard report (header included): modifiers and up to six keys held.
pub fn keyboard(modifiers: u8, keys: &[u8]) -> Vec<u8> {
    let mut out = vec![HIDP_INPUT, KEYBOARD_REPORT, modifiers, 0];
    out.extend((0..6).map(|index| keys.get(index).copied().unwrap_or(0)));
    out
}

/// A relative mouse report: buttons (bit 0 primary), motion, wheel and pan.
pub fn mouse(buttons: u8, dx: i16, dy: i16, wheel: i8, pan: i8) -> Vec<u8> {
    let mut out = vec![HIDP_INPUT, MOUSE_REPORT, buttons & 0x07];
    out.extend_from_slice(&dx.to_le_bytes());
    out.extend_from_slice(&dy.to_le_bytes());
    out.push(wheel as u8);
    out.push(pan as u8);
    out
}

/// An absolute pointer report at `x`, `y` (0...POINTER_MAX).
pub fn pointer(buttons: u8, x: u16, y: u16) -> Vec<u8> {
    let mut out = vec![HIDP_INPUT, POINTER_REPORT, buttons & 0x07];
    out.extend_from_slice(&x.min(POINTER_MAX).to_le_bytes());
    out.extend_from_slice(&y.min(POINTER_MAX).to_le_bytes());
    out
}

/// A consumer control report holding `usage` (0 releases).
pub fn consumer(usage: u16) -> Vec<u8> {
    let mut out = vec![HIDP_INPUT, CONSUMER_REPORT];
    out.extend_from_slice(&usage.to_le_bytes());
    out
}

// MARK: pointer mapping

/// One axis of the measured mapping: where the cursor lands (points) for a commanded point,
/// `landed = scale * commanded + offset`. The identity until a calibration measures it.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Axis {
    pub scale: f64,
    pub offset: f64,
}

impl Default for Axis {
    fn default() -> Self {
        Axis { scale: 1.0, offset: 0.0 }
    }
}

impl Axis {
    /// The commanded value that lands on `target`.
    pub fn inverse(&self, target: f64) -> f64 {
        if self.scale.abs() < 1e-9 { target } else { (target - self.offset) / self.scale }
    }
}

/// The least-squares axis through (commanded, landed) samples; the identity with fewer than two distinct ones.
pub fn fit_axis(samples: &[(f64, f64)]) -> Axis {
    let n = samples.len() as f64;
    if samples.len() < 2 {
        return samples
            .first()
            .map(|(c, l)| Axis { scale: 1.0, offset: l - c })
            .unwrap_or_default();
    }
    let mean_c = samples.iter().map(|(c, _)| c).sum::<f64>() / n;
    let mean_l = samples.iter().map(|(_, l)| l).sum::<f64>() / n;
    let var = samples.iter().map(|(c, _)| (c - mean_c).powi(2)).sum::<f64>();
    if var < 1e-9 {
        return Axis { scale: 1.0, offset: mean_l - mean_c };
    }
    let cov = samples.iter().map(|(c, l)| (c - mean_c) * (l - mean_l)).sum::<f64>();
    let scale = cov / var;
    Axis { scale, offset: mean_l - scale * mean_c }
}

/// How the pointer reaches a point.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "mode", rename_all = "snake_case")]
pub enum PointerMode {
    /// The absolute pointer report, corrected by a measured mapping per axis.
    Absolute {
        #[serde(default)]
        x: Axis,
        #[serde(default)]
        y: Axis,
    },
    /// Relative moves: first pinned to the top-left corner, then `points_per_count` points per mouse count
    /// (AssistiveTouch's tracking speed, measured), in steps no larger than `max_step` counts so pointer
    /// acceleration stays linear.
    Relative { points_per_count: f64, max_step: i16 },
}

impl Default for PointerMode {
    fn default() -> Self {
        PointerMode::Absolute { x: Axis::default(), y: Axis::default() }
    }
}

/// The absolute report coordinate for `point` (points) on a `screen` (points), after the measured mapping.
pub fn absolute(
    screen: (f64, f64),
    point: (f64, f64),
    x: Axis,
    y: Axis,
) -> Result<(u16, u16), OutsideScreen> {
    if !(screen.0 > 0.0 && screen.1 > 0.0) {
        return Err(OutsideScreen);
    }
    if !((0.0..=screen.0).contains(&point.0) && (0.0..=screen.1).contains(&point.1)) {
        return Err(OutsideScreen);
    }
    let unit = |value: f64, size: f64| -> u16 {
        let fraction = (value / size).clamp(0.0, 1.0);
        (fraction * f64::from(POINTER_MAX)).round() as u16
    };
    Ok((unit(x.inverse(point.0), screen.0), unit(y.inverse(point.1), screen.1)))
}

// MARK: plans

/// One report and how long to wait after writing it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Step {
    pub report: Vec<u8>,
    pub after_ms: u32,
}

fn step(report: Vec<u8>, after_ms: u32) -> Step {
    Step { report, after_ms }
}

/// What the plan acts on (the app's `PhoneInput` wire, plus the kinds the bluetooth driver adds).
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum HidInput {
    Tap {
        x: f64,
        y: f64,
    },
    DoubleTap {
        x: f64,
        y: f64,
    },
    LongPress {
        x: f64,
        y: f64,
        #[serde(default = "default_long_press")]
        seconds: f64,
    },
    Swipe {
        from_x: f64,
        from_y: f64,
        to_x: f64,
        to_y: f64,
        #[serde(default = "default_swipe")]
        seconds: f64,
    },
    Drag {
        from_x: f64,
        from_y: f64,
        to_x: f64,
        to_y: f64,
        #[serde(default = "default_swipe")]
        seconds: f64,
        #[serde(default)]
        hold: f64,
    },
    Text {
        text: String,
    },
    Key {
        key: String,
        #[serde(default)]
        modifiers: Vec<String>,
        #[serde(default = "one")]
        repeat: u32,
    },
    Button {
        button: String,
    },
    /// Moves the cursor without pressing (calibration).
    Move {
        x: f64,
        y: f64,
    },
}

fn default_long_press() -> f64 {
    1.0
}
fn default_swipe() -> f64 {
    input::DEFAULT_SWIPE
}
fn one() -> u32 {
    1
}

/// Why an input has no plan.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PlanError {
    OutsideScreen,
    /// The driver cannot do this (what, for the person).
    Unsupported(String),
}

impl From<OutsideScreen> for PlanError {
    fn from(_: OutsideScreen) -> Self {
        PlanError::OutsideScreen
    }
}

/// Milliseconds a press is held for a tap (AssistiveTouch reads shorter clicks as taps too; this matches
/// the simulator's 50 ms touch).
pub const CLICK_MS: u32 = 50;
/// Settle after a pointer move before pressing, so the press lands where the cursor is drawn.
pub const MOVE_SETTLE_MS: u32 = 40;
/// Between key reports.
pub const KEY_MS: u32 = 12;
/// One drag frame.
pub const FRAME_MS: u32 = 16;

struct Planner {
    screen: (f64, f64),
    mode: PointerMode,
    steps: Vec<Step>,
}

impl Planner {
    /// The pointer report for `buttons` at `point`; relative mode moves from the corner (or `from`).
    fn at(
        &mut self,
        buttons: u8,
        point: (f64, f64),
        from: Option<(f64, f64)>,
        after_ms: u32,
    ) -> Result<(), PlanError> {
        match self.mode {
            PointerMode::Absolute { x, y } => {
                let (ax, ay) = absolute(self.screen, point, x, y)?;
                self.steps.push(step(pointer(buttons, ax, ay), after_ms));
            }
            PointerMode::Relative { points_per_count, max_step } => {
                if !((0.0..=self.screen.0).contains(&point.0)
                    && (0.0..=self.screen.1).contains(&point.1))
                {
                    return Err(PlanError::OutsideScreen);
                }
                let start = match from {
                    Some(start) => start,
                    None => {
                        // Pin to the top-left corner: more travel than the screen in large steps.
                        let reach = ((self.screen.0.max(self.screen.1)
                            / points_per_count.max(1e-3))
                            * 1.5) as i64;
                        let max = i64::from(max_step.max(1));
                        let mut left = reach.max(1);
                        while left > 0 {
                            let chunk = left.min(max) as i16;
                            self.steps.push(step(mouse(buttons, -chunk, -chunk, 0, 0), 8));
                            left -= i64::from(chunk);
                        }
                        (0.0, 0.0)
                    }
                };
                let counts = |delta: f64| (delta / points_per_count.max(1e-3)).round() as i64;
                let (mut dx, mut dy) = (counts(point.0 - start.0), counts(point.1 - start.1));
                let max = i64::from(max_step.max(1));
                while dx != 0 || dy != 0 {
                    let sx = dx.clamp(-max, max);
                    let sy = dy.clamp(-max, max);
                    self.steps.push(step(mouse(buttons, sx as i16, sy as i16, 0, 0), 8));
                    dx -= sx;
                    dy -= sy;
                }
                if let Some(last) = self.steps.last_mut() {
                    last.after_ms = last.after_ms.max(after_ms);
                } else {
                    self.steps.push(step(mouse(buttons, 0, 0, 0, 0), after_ms));
                }
            }
        }
        Ok(())
    }

    fn release(&mut self, point: (f64, f64), after_ms: u32) -> Result<(), PlanError> {
        match self.mode {
            PointerMode::Absolute { .. } => self.at(0, point, None, after_ms),
            PointerMode::Relative { .. } => {
                self.steps.push(step(mouse(0, 0, 0, 0, 0), after_ms));
                Ok(())
            }
        }
    }

    fn press(&mut self, point: (f64, f64), after_ms: u32) -> Result<(), PlanError> {
        match self.mode {
            PointerMode::Absolute { .. } => self.at(1, point, None, after_ms),
            PointerMode::Relative { .. } => {
                self.steps.push(step(mouse(1, 0, 0, 0, 0), after_ms));
                Ok(())
            }
        }
    }

    fn click(&mut self, point: (f64, f64), hold_ms: u32) -> Result<(), PlanError> {
        self.press(point, hold_ms)?;
        self.release(point, MOVE_SETTLE_MS)
    }

    fn path(
        &mut self,
        from: (f64, f64),
        to: (f64, f64),
        seconds: f64,
        hold: f64,
    ) -> Result<(), PlanError> {
        let touches = input::swipe(self.screen, from, to, seconds)?;
        self.at(0, from, None, MOVE_SETTLE_MS)?;
        let hold_ms = (hold.max(0.0) * 1000.0).round() as u32;
        self.press(from, hold_ms.max(FRAME_MS))?;
        let mut previous = from;
        for touch in touches.iter().skip(1) {
            let point = (touch.x * self.screen.0, touch.y * self.screen.1);
            self.at(1, point, Some(previous), FRAME_MS)?;
            previous = point;
        }
        self.release(to, MOVE_SETTLE_MS)
    }

    fn keys(&mut self, modifiers: u8, usage: u8) {
        if modifiers != 0 {
            self.steps.push(step(keyboard(modifiers, &[]), KEY_MS));
        }
        self.steps.push(step(keyboard(modifiers, &[usage]), KEY_MS));
        self.steps.push(step(keyboard(modifiers, &[]), KEY_MS));
        if modifiers != 0 {
            self.steps.push(step(keyboard(0, &[]), KEY_MS));
        }
    }

    fn consumer_press(&mut self, usage: u16, hold_ms: u32) {
        self.steps.push(step(consumer(usage), hold_ms));
        self.steps.push(step(consumer(0), 60));
    }
}

/// The HID usage of a named key (the `phone.key` contract's names).
pub fn key_usage(name: &str) -> Option<u8> {
    Some(match name {
        "return" | "enter" => 0x28,
        "escape" => 0x29,
        "delete" | "backspace" => 0x2A,
        "tab" => 0x2B,
        "space" => 0x2C,
        "right" => 0x4F,
        "left" => 0x50,
        "down" => 0x51,
        "up" => 0x52,
        "home" => 0x4A,
        "end" => 0x4D,
        "forward_delete" => 0x4C,
        _ => return None,
    })
}

/// Modifier bits for the `phone.key` contract's names; None for an unknown name.
pub fn modifier_bits(names: &[String]) -> Option<u8> {
    names.iter().try_fold(0u8, |bits, name| {
        Some(
            bits | match name.as_str() {
                "control" => CONTROL,
                "shift" => SHIFT,
                "option" => OPTION,
                "command" => COMMAND,
                _ => return None,
            },
        )
    })
}

/// Consumer usages iOS acts on: AC Home, Power, volume, and Voice Command (Siri).
pub const AC_HOME: u16 = 0x0223;
pub const POWER: u16 = 0x0030;
pub const VOLUME_UP: u16 = 0x00E9;
pub const VOLUME_DOWN: u16 = 0x00EA;
pub const VOICE_COMMAND: u16 = 0x00CF;

/// The timed reports that perform `input` on a `screen` (points) through `mode`.
pub fn plan(
    input: &HidInput,
    screen: (f64, f64),
    mode: PointerMode,
) -> Result<Vec<Step>, PlanError> {
    let mut planner = Planner { screen, mode, steps: Vec::new() };
    match input {
        HidInput::Move { x, y } => planner.at(0, (*x, *y), None, MOVE_SETTLE_MS)?,
        HidInput::Tap { x, y } => {
            planner.at(0, (*x, *y), None, MOVE_SETTLE_MS)?;
            planner.click((*x, *y), CLICK_MS)?;
        }
        HidInput::DoubleTap { x, y } => {
            planner.at(0, (*x, *y), None, MOVE_SETTLE_MS)?;
            planner.click((*x, *y), CLICK_MS)?;
            planner.click((*x, *y), CLICK_MS)?;
        }
        HidInput::LongPress { x, y, seconds } => {
            planner.at(0, (*x, *y), None, MOVE_SETTLE_MS)?;
            let hold = (seconds.clamp(0.1, 30.0) * 1000.0).round() as u32;
            planner.click((*x, *y), hold)?;
        }
        HidInput::Swipe { from_x, from_y, to_x, to_y, seconds } => {
            planner.path((*from_x, *from_y), (*to_x, *to_y), *seconds, 0.0)?;
        }
        HidInput::Drag { from_x, from_y, to_x, to_y, seconds, hold } => {
            planner.path((*from_x, *from_y), (*to_x, *to_y), *seconds, *hold)?;
        }
        HidInput::Text { text } => {
            let strokes = input::strokes(text).ok_or_else(|| {
                PlanError::Unsupported("typing characters a US keyboard has no key for".to_owned())
            })?;
            for stroke in strokes {
                planner.keys(if stroke.shift { SHIFT } else { 0 }, stroke.usage as u8);
            }
        }
        HidInput::Key { key, modifiers, repeat } => {
            let usage =
                key_usage(key).ok_or_else(|| PlanError::Unsupported(format!("the {key} key")))?;
            let bits = modifier_bits(modifiers)
                .ok_or_else(|| PlanError::Unsupported("that modifier".to_owned()))?;
            for _ in 0..(*repeat).clamp(1, 100) {
                planner.keys(bits, usage);
            }
        }
        HidInput::Button { button } => match button.as_str() {
            "home" => planner.consumer_press(AC_HOME, 60),
            "app-switch" => {
                planner.consumer_press(AC_HOME, 40);
                planner.consumer_press(AC_HOME, 40);
            }
            "lock" => planner.consumer_press(POWER, 60),
            "volume-up" => planner.consumer_press(VOLUME_UP, 60),
            "volume-down" => planner.consumer_press(VOLUME_DOWN, 60),
            "siri" => planner.consumer_press(VOICE_COMMAND, 1200),
            other => return Err(PlanError::Unsupported(format!("the {other} button"))),
        },
    }
    Ok(planner.steps)
}

#[cfg(test)]
#[path = "bluetooth_hid_tests.rs"]
mod tests;
