//! The Cable iPhone driver's rules (plans/cmux-next/iphone-wired-stream.md, Swift
//! `CableIPhoneDriver`): touches, buttons and keys reach the phone through Xcode's CoreDevice,
//! which the `cmux-iphone-cable` helper loads (`Native/IPhoneCoreDevice`). The helper is a thin
//! loop that runs timed events; this module decides everything else:
//!
//! - **Readiness** ([`readiness`]): the helper's `hello` (did CoreDevice and the shim load, at the
//!   ABI and protocol this app speaks), its device list (is the phone one CoreDevice knows) and
//!   its `open` answer (is the phone's tunnel up) become ready, one setup step, or unavailable.
//!   Anything unexpected (no helper, another protocol, a shim at another ABI, a missing CoreDevice
//!   symbol) is unavailable, never an error: Automatic then uses Bluetooth.
//! - **Plans** ([`plan`]): one phone input (the app's `PhoneInput` wire, the same one
//!   [`crate::bluetooth_hid::HidInput`] reads) as timed digitizer, button and keyboard events. A
//!   swipe that starts at a screen edge and moves inward is an edge swipe (the bottom edge's swipe
//!   up is Home and the app switcher), the only way the phone reads it as the system gesture.
//! - **Text** goes key by key through the phone's keyboard layout
//!   ([`crate::keyboard_layout`], as the Bluetooth keyboard types it); long text, or text with a
//!   character no key types, is pasted instead: the app puts it on the phone's pasteboard and the
//!   plan presses Command-V.
//!
//! Points are the phone's screen points, top-left origin; CoreDevice's digitizer takes the unit
//! square of the screen (`x / width`, `y / height`).
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::bluetooth_hid::{self, COMMAND, CONTROL, HidInput, OPTION, PlanError, SHIFT};
use crate::input::{self, OutsideScreen, Touch, TouchPhase};
use crate::keyboard_layout::Layout;

/// The JSON-lines protocol the app speaks with `cmux-iphone-cable` (its `hello` says which one it
/// speaks). Bumped with the helper's `HELPER_PROTOCOL` whenever a request or answer changes shape.
pub const HELPER_PROTOCOL: u32 = 1;

/// A swipe that starts this close to an edge (points) and moves away from it is an edge swipe.
pub const EDGE_POINTS: f64 = 12.0;
/// How long a tap's finger stays down (the simulator's 50 ms touch).
pub const TAP_MS: u32 = 50;
/// The gap between a double tap's two taps (inside UIKit's 0.3 s double-tap window).
pub const DOUBLE_TAP_GAP_MS: u32 = 120;
/// Between key events (each event is one call through CoreDevice, which paces itself too).
pub const KEY_MS: u32 = 8;
/// A hardware button's press.
pub const BUTTON_MS: u32 = 80;
/// Text longer than this many characters is pasted, not typed key by key.
pub const PASTE_AFTER: usize = 200;
/// After Command-V: the paste reads the phone's pasteboard when the key goes down, and this leaves
/// the text field its turn. The pasteboard keeps the pasted text afterwards (an "Allow Paste"
/// question can hold the paste until someone answers it, so the app never restores the old one).
pub const PASTE_SETTLE_MS: u32 = 300;
/// The app switcher (the 16 Plus on iOS 27.2 over Cable): a slow drag up from the bottom edge to
/// [`APP_SWITCH_TOP`], [`APP_SWITCH_MOVES`] moves [`APP_SWITCH_MOVE_MS`] apart, then held there
/// [`APP_SWITCH_HOLD_MOVES`] moves [`APP_SWITCH_HOLD_MOVE_MS`] apart that wobble by
/// [`APP_SWITCH_WOBBLE`] (a finger's tremor), then the lift. A fast flick to 0.45 that rested
/// 600 ms went Home 6 of 6; a still hold (one move, then nothing until the lift) opened the
/// switcher as a helper's first gesture but went Home once the helper had sent any other drag;
/// the wobbling hold opened it 9 of 9 there.
pub const APP_SWITCH_TOP: f64 = 0.6;
pub const APP_SWITCH_MOVES: u32 = 16;
pub const APP_SWITCH_MOVE_MS: u32 = 20;
pub const APP_SWITCH_HOLD_MOVES: u32 = 11;
pub const APP_SWITCH_HOLD_MOVE_MS: u32 = 60;
/// Of the screen's height (about 2 points on a phone).
pub const APP_SWITCH_WOBBLE: f64 = 0.002;

/// HID consumer page and its button usages (CoreDevice's `sendCustomButton`).
pub const CONSUMER_PAGE: u16 = 0x0C;
pub const HOME: u16 = 0x40;
pub const POWER: u16 = 0x30;
pub const VOLUME_UP: u16 = 0xE9;
pub const VOLUME_DOWN: u16 = 0xEA;
pub const VOICE_COMMAND: u16 = 0xCF;

/// Keyboard page usages of the left modifier keys, in the bit order of a keyboard report's
/// modifier byte (Control, Shift, Option, Command).
const MODIFIER_KEYS: [(u8, u16); 4] =
    [(CONTROL, 0xE0), (SHIFT, 0xE1), (OPTION, 0xE2), (COMMAND, 0xE3)];

/// Which screen edge a touch starts from (CoreDevice's `DigitizerEdge`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Edge {
    None,
    Top,
    Bottom,
    Left,
    Right,
}

/// A digitizer event's phase.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    Down,
    Move,
    Up,
}

/// One event the helper sends through CoreDevice.
#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Event {
    /// One finger on the digitizer: `x`, `y` in the unit square of the screen.
    Touch { x: f64, y: f64, phase: Phase, edge: Edge },
    /// A keyboard page (0x07) usage going down or up.
    Key { usage: u16, down: bool },
    /// A hardware button by HID page and usage going down or up.
    Button { page: u16, usage: u16, down: bool },
}

/// One event and how long the helper waits after sending it.
#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
pub struct Step {
    #[serde(flatten)]
    pub event: Event,
    pub after_ms: u32,
}

/// What performs one input: events, and text the app puts on the phone's pasteboard first.
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
pub struct Plan {
    pub steps: Vec<Step>,
    /// Set the phone's pasteboard to this before the steps (which press Command-V).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub paste: Option<String>,
}

struct Planner {
    screen: (f64, f64),
    layout: Layout,
    steps: Vec<Step>,
}

impl Planner {
    fn push(&mut self, event: Event, after_ms: u32) {
        self.steps.push(Step { event, after_ms });
    }

    fn unit(&self, point: (f64, f64)) -> Result<(f64, f64), OutsideScreen> {
        let (width, height) = self.screen;
        if !(width > 0.0 && height > 0.0) {
            return Err(OutsideScreen);
        }
        let (x, y) = (point.0 / width, point.1 / height);
        if (0.0..=1.0).contains(&x) && (0.0..=1.0).contains(&y) {
            Ok((x, y))
        } else {
            Err(OutsideScreen)
        }
    }

    fn touch(
        &mut self,
        point: (f64, f64),
        phase: Phase,
        edge: Edge,
        after_ms: u32,
    ) -> Result<(), OutsideScreen> {
        let (x, y) = self.unit(point)?;
        self.push(Event::Touch { x, y, phase, edge }, after_ms);
        Ok(())
    }

    fn tap(&mut self, point: (f64, f64), hold_ms: u32) -> Result<(), OutsideScreen> {
        self.touch(point, Phase::Down, Edge::None, hold_ms)?;
        self.touch(point, Phase::Up, Edge::None, 0)
    }

    /// Paced touches from `input`'s gesture rules (normalized points, offsets from the start),
    /// each step waiting until the next one's offset; the whole gesture carries `edge`.
    fn touches(&mut self, touches: &[Touch], edge: Edge) {
        for (index, touch) in touches.iter().enumerate() {
            let next =
                touches.get(index + 1).map_or(touch.offset_micros, |next| next.offset_micros);
            let after_ms = u32::try_from(((next - touch.offset_micros).max(0) + 500) / 1000)
                .unwrap_or(u32::MAX);
            let phase = match touch.phase {
                TouchPhase::Began => Phase::Down,
                TouchPhase::Moved => Phase::Move,
                TouchPhase::Ended => Phase::Up,
            };
            self.push(Event::Touch { x: touch.x, y: touch.y, phase, edge }, after_ms);
        }
    }

    /// `modifiers` held around `usage`: each modifier key down, the key down and up, the modifiers
    /// up in reverse (CoreDevice's keyboard takes one key per event, not a report).
    fn chord(&mut self, modifiers: u8, usage: u16) {
        let held: Vec<u16> = MODIFIER_KEYS
            .iter()
            .filter(|(bit, _)| modifiers & bit != 0)
            .map(|(_, key)| *key)
            .collect();
        for key in &held {
            self.push(Event::Key { usage: *key, down: true }, KEY_MS);
        }
        self.push(Event::Key { usage, down: true }, KEY_MS);
        self.push(Event::Key { usage, down: false }, KEY_MS);
        for key in held.iter().rev() {
            self.push(Event::Key { usage: *key, down: false }, KEY_MS);
        }
    }

    fn button(&mut self, usage: u16, hold_ms: u32) {
        self.push(Event::Button { page: CONSUMER_PAGE, usage, down: true }, hold_ms);
        self.push(Event::Button { page: CONSUMER_PAGE, usage, down: false }, 0);
    }

    /// The app switcher: down at the bottom edge's middle, a slow drag up to [`APP_SWITCH_TOP`],
    /// the hold (moves that wobble in place), then the lift (every event `edge: bottom`).
    fn app_switcher_swipe(&mut self) -> Result<(), OutsideScreen> {
        let (width, height) = self.screen;
        let x = width / 2.0;
        self.touch((x, height), Phase::Down, Edge::Bottom, 16)?;
        for step in 1..=APP_SWITCH_MOVES {
            let y = 1.0 - (1.0 - APP_SWITCH_TOP) * f64::from(step) / f64::from(APP_SWITCH_MOVES);
            self.touch((x, height * y), Phase::Move, Edge::Bottom, APP_SWITCH_MOVE_MS)?;
        }
        for step in 1..=APP_SWITCH_HOLD_MOVES {
            let y = APP_SWITCH_TOP + APP_SWITCH_WOBBLE * f64::from(step % 2);
            self.touch((x, height * y), Phase::Move, Edge::Bottom, APP_SWITCH_HOLD_MOVE_MS)?;
        }
        self.touch((x, height * APP_SWITCH_TOP), Phase::Up, Edge::Bottom, 0)
    }

    fn type_text(&mut self, text: &str) -> Option<String> {
        let long = text.chars().count() > PASTE_AFTER;
        match crate::bluetooth_hid_text::chords(text, self.layout) {
            Ok(chords) if !long => {
                for chord in chords {
                    self.chord(chord.modifiers, u16::from(chord.usage));
                }
                None
            }
            // Long text, or a character no key types (an emoji, another script): paste it.
            _ => {
                let v = self.layout.letter_usage('v').unwrap_or(0x19);
                self.chord(COMMAND, u16::from(v));
                if let Some(last) = self.steps.last_mut() {
                    last.after_ms = PASTE_SETTLE_MS;
                }
                Some(text.to_owned())
            }
        }
    }
}

/// The edge a swipe from `from` to `to` starts at on a `screen` (points): within [`EDGE_POINTS`]
/// of an edge and moving away from it, the nearest such edge; else [`Edge::None`].
pub fn swipe_edge(screen: (f64, f64), from: (f64, f64), to: (f64, f64)) -> Edge {
    let (width, height) = screen;
    let candidates = [
        (Edge::Bottom, height - from.1, to.1 < from.1),
        (Edge::Top, from.1, to.1 > from.1),
        (Edge::Left, from.0, to.0 > from.0),
        (Edge::Right, width - from.0, to.0 < from.0),
    ];
    candidates
        .into_iter()
        .filter(|(_, distance, inward)| *inward && (0.0..=EDGE_POINTS).contains(distance))
        .min_by(|a, b| a.1.total_cmp(&b.1))
        .map_or(Edge::None, |(edge, _, _)| edge)
}

/// The events that perform `input` on a `screen` (points), typing with the phone's keyboard
/// `layout`.
pub fn plan(input: &HidInput, screen: (f64, f64), layout: Layout) -> Result<Plan, PlanError> {
    let mut planner = Planner { screen, layout, steps: Vec::new() };
    let mut paste = None;
    match input {
        HidInput::Tap { x, y } => planner.tap((*x, *y), TAP_MS)?,
        HidInput::DoubleTap { x, y } => {
            planner.tap((*x, *y), TAP_MS)?;
            if let Some(last) = planner.steps.last_mut() {
                last.after_ms = DOUBLE_TAP_GAP_MS;
            }
            planner.tap((*x, *y), TAP_MS)?;
        }
        HidInput::LongPress { x, y, seconds } => {
            let hold = (seconds.clamp(input::SHORTEST_LONG_PRESS, input::LONGEST_GESTURE) * 1000.0)
                .round();
            planner.tap((*x, *y), hold as u32)?;
        }
        HidInput::Swipe { from_x, from_y, to_x, to_y, seconds } => {
            let (from, to) = ((*from_x, *from_y), (*to_x, *to_y));
            let touches = input::swipe(screen, from, to, seconds.min(input::LONGEST_GESTURE))?;
            planner.touches(&touches, swipe_edge(screen, from, to));
        }
        HidInput::Drag { from_x, from_y, to_x, to_y, seconds, hold } => {
            let (from, to) = ((*from_x, *from_y), (*to_x, *to_y));
            let touches = input::drag(screen, from, to, *seconds, *hold)?;
            planner.touches(&touches, swipe_edge(screen, from, to));
        }
        HidInput::Text { text } => paste = planner.type_text(text),
        HidInput::Key { key, modifiers, repeat } => {
            let usage = bluetooth_hid::key_usage(key, layout)
                .ok_or_else(|| PlanError::Unsupported(format!("the {key} key")))?;
            let bits = bluetooth_hid::modifier_bits(modifiers)
                .ok_or_else(|| PlanError::Unsupported("that modifier".to_owned()))?;
            for _ in 0..(*repeat).clamp(1, 100) {
                planner.chord(bits, u16::from(usage));
            }
        }
        HidInput::Button { button } => match button.as_str() {
            "home" => planner.button(HOME, BUTTON_MS),
            "app-switch" => planner.app_switcher_swipe()?,
            "lock" => planner.button(POWER, BUTTON_MS),
            "volume-up" => planner.button(VOLUME_UP, BUTTON_MS),
            "volume-down" => planner.button(VOLUME_DOWN, BUTTON_MS),
            "siri" => planner.button(VOICE_COMMAND, 1200),
            other => return Err(PlanError::Unsupported(format!("the {other} button"))),
        },
        HidInput::Move { .. } => {
            return Err(PlanError::Unsupported(
                "moving a pointer (Cable touches the screen)".to_owned(),
            ));
        }
    }
    Ok(Plan { steps: planner.steps, paste })
}

// MARK: readiness

/// The helper's `hello`: which protocol it speaks and whether CoreDevice and its shim loaded.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(default)]
pub struct Hello {
    pub protocol: Option<u32>,
    pub loaded: bool,
    /// Where loading stopped: `core_device` (Xcode's frameworks are not installed), `frameworks`
    /// (installed, but would not load), `shim` (a CoreDevice symbol the shim needs is missing),
    /// `abi` (the shim is another version than the helper).
    pub stage: Option<String>,
    pub error: Option<String>,
    /// CoreDevice's `CFBundleVersion` ("699.4").
    pub core_device: Option<String>,
    pub shim_abi: Option<u32>,
    pub expected_shim_abi: Option<u32>,
}

/// A phone CoreDevice knows, from the helper's `devices`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(default)]
pub struct HelperDevice {
    pub udid: String,
    pub name: String,
    pub identifier: String,
}

/// The helper's `open` answer for one phone.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(default)]
pub struct Opened {
    pub ok: bool,
    pub error: Option<String>,
}

/// A step that stands between Cable and the phone.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Setup {
    /// Xcode is not installed or has not been opened once (its CoreDevice is missing).
    Xcode,
    /// CoreDevice does not know the phone: plug it in, unlock it, tap Trust.
    Trust,
    /// CoreDevice knows the phone but could not reach it (asleep, out of reach, its developer
    /// services not up).
    Connect,
}

/// Why Cable can never drive a phone with this app and this Xcode.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Unavailable {
    /// The helper is not in this build, or did not start or answer.
    HelperMissing,
    /// The helper, its shim or this Xcode's CoreDevice is a version this app does not speak.
    Incompatible,
    /// The helper answered, but not with an answer this app reads.
    Failed,
}

/// The Cable driver's readiness for one phone.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum Readiness {
    Ready,
    NeedsSetup { step: Setup },
    Unavailable { why: Unavailable },
}

/// Whether `device` is the phone `udid` (CoreDevice's udid, or its identifier).
fn is_phone(device: &HelperDevice, udid: &str) -> bool {
    [&device.udid, &device.identifier]
        .into_iter()
        .any(|id| !id.is_empty() && id.eq_ignore_ascii_case(udid))
}

/// The Cable driver's readiness for phone `udid`, from the helper's answers (`None`: not asked,
/// or no answer). Fails soft: every answer it does not expect is unavailable or a setup step.
pub fn readiness(
    hello: Option<&Hello>,
    devices: Option<&[HelperDevice]>,
    opened: Option<&Opened>,
    udid: &str,
) -> Readiness {
    let unavailable = |why| Readiness::Unavailable { why };
    let Some(hello) = hello else { return unavailable(Unavailable::HelperMissing) };
    if hello.protocol != Some(HELPER_PROTOCOL) {
        return unavailable(Unavailable::Incompatible);
    }
    if !hello.loaded {
        return match hello.stage.as_deref() {
            Some("core_device") => Readiness::NeedsSetup { step: Setup::Xcode },
            Some("frameworks" | "shim" | "abi") => unavailable(Unavailable::Incompatible),
            _ => unavailable(Unavailable::Failed),
        };
    }
    // A helper that loaded a shim of another version is a broken build; never drive through it.
    if hello.shim_abi.is_none() || hello.shim_abi != hello.expected_shim_abi {
        return unavailable(Unavailable::Incompatible);
    }
    let Some(devices) = devices else { return unavailable(Unavailable::Failed) };
    if !devices.iter().any(|device| is_phone(device, udid)) {
        return Readiness::NeedsSetup { step: Setup::Trust };
    }
    match opened {
        Some(Opened { ok: true, .. }) => Readiness::Ready,
        _ => Readiness::NeedsSetup { step: Setup::Connect },
    }
}

/// The `cable_readiness` op: `hello`, `devices` and `open` as the helper answered them (absent:
/// not asked or no answer); a part that does not read is treated as no answer.
pub fn readiness_reply(
    hello: Option<Value>,
    devices: Option<Value>,
    opened: Option<Value>,
    udid: &str,
) -> Value {
    let hello: Option<Hello> = hello.and_then(|v| serde_json::from_value(v).ok());
    let devices: Option<Vec<HelperDevice>> = devices.and_then(|v| serde_json::from_value(v).ok());
    let opened: Option<Opened> = opened.and_then(|v| serde_json::from_value(v).ok());
    json!(readiness(hello.as_ref(), devices.as_deref(), opened.as_ref(), udid))
}

/// The `cable_plan` op: `{steps: [...], paste?}`, or the refusal the Bluetooth plan gives
/// (`outside_screen`, `unsupported` with `what`).
pub fn plan_reply(input: Value, screen: (f64, f64), layout: Layout) -> Value {
    let Ok(input) = serde_json::from_value::<HidInput>(input) else {
        return json!({ "error": "unsupported", "what": "that input" });
    };
    match plan(&input, screen, layout) {
        Ok(plan) => json!(plan),
        Err(PlanError::OutsideScreen) => json!({ "error": "outside_screen" }),
        Err(PlanError::Unsupported(what)) => json!({ "error": "unsupported", "what": what }),
    }
}

#[cfg(test)]
#[path = "cable_tests.rs"]
mod tests;
