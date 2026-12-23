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
use crate::keyboard_layout::Layout;

/// Report ids in [`REPORT_MAP`].
pub const KEYBOARD_REPORT: u8 = 1;
pub const POINTER_REPORT: u8 = 2;
pub const CONSUMER_REPORT: u8 = 3;

/// The largest absolute pointer coordinate (both axes run 0...this).
pub const POINTER_MAX: u16 = 32767;

/// DATA | INPUT, the HIDP header every interrupt-channel report starts with.
pub const HIDP_INPUT: u8 = 0xA1;

/// Keyboard (boot layout), an absolute pointer (32 buttons, X and Y 0...32767), and one consumer usage.
///
/// iOS keeps the report map it read at the first HID connection from a Mac's Bluetooth address and reuses it on
/// every reconnection (measured on iOS 27.2: a phone that had met another keyboard-and-pointer app on this Mac kept
/// that app's map). So the keyboard and pointer reports keep this exact layout, the common one for an AssistiveTouch
/// pointer, and never change: a phone that cached any map of this shape reads them right. The consumer report is an
/// addition a phone that cached an older map ignores; nothing depends on it.
/// AssistiveTouch follows the absolute pointer one to one (0.24 pt error measured), so no relative mode is needed.
pub const REPORT_MAP: &[u8] = &[
    // 2: absolute pointer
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
    0x20,
    0x15,
    0x00,
    0x25,
    0x01,
    0x95,
    0x20,
    0x75,
    0x01,
    0x81,
    0x02,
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
    0x03, //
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
    0x03, //
    0x95,
    0x06,
    0x75,
    0x08,
    0x15,
    0x00,
    0x25,
    0x65,
    0x05,
    0x07,
    0x19,
    0x00,
    0x29,
    0x65,
    0x81,
    0x00, //
    0xC0, //
    // 3: consumer control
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

/// An absolute pointer report at `x`, `y` (0...POINTER_MAX); bit 0 of `buttons` is the primary button.
pub fn pointer(buttons: u32, x: u16, y: u16) -> Vec<u8> {
    let mut out = vec![HIDP_INPUT, POINTER_REPORT];
    out.extend_from_slice(&buttons.to_le_bytes());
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

/// How the pointer reaches a point: the absolute report, corrected by a measured mapping per axis (the identity
/// until a calibration measures one).
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct PointerMode {
    #[serde(default)]
    pub x: Axis,
    #[serde(default)]
    pub y: Axis,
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
/// The home gesture: the cursor rests at the bottom edge this long before the press.
pub const HOME_SETTLE_MS: u32 = 300;
/// The home gesture: the press is held this long before the drag starts.
pub const HOME_HOLD_MS: u32 = 100;

struct Planner {
    screen: (f64, f64),
    mode: PointerMode,
    steps: Vec<Step>,
}

impl Planner {
    fn at(&mut self, buttons: u32, point: (f64, f64), after_ms: u32) -> Result<(), PlanError> {
        let (x, y) = absolute(self.screen, point, self.mode.x, self.mode.y)?;
        self.steps.push(step(pointer(buttons, x, y), after_ms));
        Ok(())
    }

    fn click(&mut self, point: (f64, f64), hold_ms: u32) -> Result<(), PlanError> {
        self.at(1, point, hold_ms)?;
        self.at(0, point, MOVE_SETTLE_MS)
    }

    /// Press at `from`, hold, move frame by frame to `to`, release: a touch drag (swipe, scroll, the home gesture).
    fn path(
        &mut self,
        from: (f64, f64),
        to: (f64, f64),
        seconds: f64,
        hold: f64,
    ) -> Result<(), PlanError> {
        let touches = input::swipe(self.screen, from, to, seconds)?;
        self.at(0, from, MOVE_SETTLE_MS)?;
        let hold_ms = (hold.max(0.0) * 1000.0).round() as u32;
        self.at(1, from, hold_ms.max(FRAME_MS))?;
        for touch in touches.iter().skip(1) {
            self.at(1, (touch.x * self.screen.0, touch.y * self.screen.1), FRAME_MS)?;
        }
        self.at(0, to, MOVE_SETTLE_MS)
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

    /// The home gesture: the cursor drawn at the bottom edge first, a press held a moment, then a quick drag up.
    /// Measured on iOS 27.2 with AssistiveTouch: a press that lands with the cursor's first move to the edge, or
    /// a drag that starts the instant the button goes down, is often read as a touch on the app instead (the app
    /// stays up). `pause` holds at the top of the drag (the app switcher).
    fn home_swipe(&mut self, pause_ms: u32) -> Result<(), PlanError> {
        let (width, height) = self.screen;
        let from = (width / 2.0, height - 1.0);
        let to = (width / 2.0, height * 0.43);
        self.at(0, from, HOME_SETTLE_MS)?;
        self.at(1, from, HOME_HOLD_MS)?;
        let frames = 10;
        for frame in 1..=frames {
            let t = f64::from(frame) / f64::from(frames);
            let point = (from.0, from.1 + (to.1 - from.1) * t);
            self.at(1, point, if frame == frames { pause_ms.max(FRAME_MS) } else { FRAME_MS })?;
        }
        self.at(0, to, MOVE_SETTLE_MS)
    }
}

/// The HID usage of a named key (the `phone.key` contract's names) on a phone with `layout`.
pub fn key_usage(name: &str, layout: Layout) -> Option<u8> {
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
        // One letter (Command-A, Command-L): its key on the phone's layout, where iOS reads the
        // shortcut (Command-A is the U.S. Q key on French AZERTY). A digit: the digit row's key.
        letter if letter.len() == 1 && letter.as_bytes()[0].is_ascii_lowercase() => {
            layout.letter_usage(char::from(letter.as_bytes()[0]))?
        }
        digit if digit.len() == 1 && digit.as_bytes()[0].is_ascii_digit() => {
            match digit.as_bytes()[0] {
                b'0' => 0x27,
                d => 0x1E + (d - b'1'),
            }
        }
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

/// Consumer usages for the hardware buttons: Power, volume, and Voice Command (Siri).
pub const POWER: u16 = 0x0030;
pub const VOLUME_UP: u16 = 0x00E9;
pub const VOLUME_DOWN: u16 = 0x00EA;
pub const VOICE_COMMAND: u16 = 0x00CF;

/// The timed reports that perform `input` on a `screen` (points) through `mode`, typing with the
/// phone's keyboard `layout`.
pub fn plan(
    input: &HidInput,
    screen: (f64, f64),
    mode: PointerMode,
    layout: Layout,
) -> Result<Vec<Step>, PlanError> {
    let mut planner = Planner { screen, mode, steps: Vec::new() };
    match input {
        HidInput::Move { x, y } => planner.at(0, (*x, *y), MOVE_SETTLE_MS)?,
        HidInput::Tap { x, y } => {
            planner.at(0, (*x, *y), MOVE_SETTLE_MS)?;
            planner.click((*x, *y), CLICK_MS)?;
        }
        HidInput::DoubleTap { x, y } => {
            planner.at(0, (*x, *y), MOVE_SETTLE_MS)?;
            planner.click((*x, *y), CLICK_MS)?;
            planner.click((*x, *y), CLICK_MS)?;
        }
        HidInput::LongPress { x, y, seconds } => {
            planner.at(0, (*x, *y), MOVE_SETTLE_MS)?;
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
            let chords = crate::bluetooth_hid_text::chords(text, layout).map_err(|missing| {
                PlanError::Unsupported(crate::bluetooth_hid_text::refusal(&missing, layout))
            })?;
            for chord in chords {
                planner.keys(chord.modifiers, chord.usage);
            }
        }
        HidInput::Key { key, modifiers, repeat } => {
            let usage = key_usage(key, layout)
                .ok_or_else(|| PlanError::Unsupported(format!("the {key} key")))?;
            let bits = modifier_bits(modifiers)
                .ok_or_else(|| PlanError::Unsupported("that modifier".to_owned()))?;
            for _ in 0..(*repeat).clamp(1, 100) {
                planner.keys(bits, usage);
            }
        }
        HidInput::Button { button } => match button.as_str() {
            // A keyboard has no Home key iOS honors (Command-H does nothing on an iPhone); the touch gesture does.
            "home" => planner.home_swipe(0)?,
            "app-switch" => planner.home_swipe(600)?,
            "lock" => planner.consumer_press(POWER, 60),
            "volume-up" => planner.consumer_press(VOLUME_UP, 60),
            "volume-down" => planner.consumer_press(VOLUME_DOWN, 60),
            "siri" => planner.consumer_press(VOICE_COMMAND, 1200),
            other => return Err(PlanError::Unsupported(format!("the {other} button"))),
        },
    }
    Ok(planner.steps)
}

// MARK: screen

#[derive(Deserialize)]
struct DisplaysFile {
    result: Displays,
}

#[derive(Deserialize)]
struct Displays {
    displays: Vec<Display>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Display {
    #[serde(default)]
    backlight_state: String,
    bounds: ((f64, f64), (f64, f64)),
    #[serde(default)]
    current_orientation: String,
    #[serde(default = "one_f64")]
    point_scale: f64,
    #[serde(default)]
    primary: bool,
    #[serde(default, rename = "type")]
    kind: serde_json::Value,
    #[serde(default)]
    unique_id: Option<String>,
}

/// The display a person sees: its size in points, as turned, and its id for `devicectl`'s screenshot (which
/// otherwise captures the primary display: on a foldable that is the outer one, dark while the phone is open).
#[derive(Debug, Clone, PartialEq)]
pub struct LitDisplay {
    pub width: f64,
    pub height: f64,
    pub id: Option<String>,
}

fn one_f64() -> f64 {
    1.0
}

/// The screen in points, current orientation, from `devicectl device info displays --json-output`: the lit
/// integrated display (a foldable has two and lights one), else the primary one.
pub fn display_points(output: &str) -> Option<(f64, f64)> {
    lit_display(output).map(|d| (d.width, d.height))
}

/// The lit integrated display of `devicectl device info displays` output, else the primary one.
pub fn lit_display(output: &str) -> Option<LitDisplay> {
    let file: DisplaysFile = serde_json::from_str(output).ok()?;
    let integrated = |d: &&Display| d.kind.get("integrated").is_some();
    let displays = &file.result.displays;
    let display = displays
        .iter()
        .filter(integrated)
        .find(|d| d.backlight_state == "activeOn")
        .or_else(|| displays.iter().find(|d| d.primary))?;
    let scale = if display.point_scale > 0.0 { display.point_scale } else { 1.0 };
    let (width, height) = (display.bounds.1.0 / scale, display.bounds.1.1 / scale);
    let turned = matches!(display.current_orientation.as_str(), "rot90" | "rot270");
    let (width, height) = if turned { (height, width) } else { (width, height) };
    Some(LitDisplay { width, height, id: display.unique_id.clone() })
}

#[cfg(test)]
#[path = "bluetooth_hid_tests.rs"]
mod tests;
