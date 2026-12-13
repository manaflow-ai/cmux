//! iPhone Use's `mirroring` driver, served by the Computer Use worker: it finds, captures and
//! drives macOS's iPhone Mirroring window under the grants the worker already holds (Screen
//! Recording, Accessibility), so the person is never asked twice. The cmux app sends
//! `remote-host-call computer_use.iphone_mirroring {op, ...}`; the daemon hands it to the worker as
//! the control line `{"type":"iphone-mirroring","id":N,"request":{...}}` (worker.rs) and the worker
//! answers `{"type":"iphone-mirroring","id":N,"result":{...}}` or `"error":{code,message}`.
//!
//! The wire contract is cmux Remote's Swift handler's (CmuxRemoteComputerUse IPhoneMirroring.swift),
//! so the app's driver (CmuxNextPhone Drivers/Mirroring) works against either. Ops:
//!
//! - `window`: the app's pid, its main window (number, frame in global points, on screen), whether a
//!   phone is connected (no prompt in the window) and the prompt's text when not.
//! - `window {content: true}` adds the phone screen's rectangle inside the window (the window's
//!   opaque pixels in a capture, window points).
//! - `screenshot {path, crop}`: a PNG of the window at an absolute path (`crop`: the phone's screen
//!   only), with that rectangle.
//! - `perform {steps}`: mouse steps at window points, pauses, keys, menu shortcuts, scrolls.
//! - `launch`: starts the app hidden in the background (`open -g -j`), never fronting it.
//!
//! Refusal codes: `mirroring_not_running`, `mirroring_no_window`, `permission`, `bad_request`,
//! `failed`. Nothing here activates iPhone Mirroring or moves the person's pointer: the platform
//! [`Backend`] posts events to its process and presses its menu items through accessibility.
//! This module is the platform-neutral part (parsing, window choice, event planning, the
//! handler); the Mac backend is `platform/macos/iphone_mirroring.rs`.

use std::path::PathBuf;
use std::time::{Duration, Instant};

use serde_json::{Map, Value, json};

use crate::desktop::{Point, RawFrame, Rect};

/// iPhone Mirroring's bundle id.
pub const BUNDLE_ID: &str = "com.apple.ScreenContinuity";
/// The main window's accessibility identifier (iPhone Mirroring 2.0, macOS 27).
pub const MAIN_WINDOW_IDENTIFIER: &str = "iphone-mirroring-main";
/// The worker control line's type, request and answer.
pub const CONTROL_TYPE: &str = "iphone-mirroring";
/// The longest `pause` step.
pub const MAX_PAUSE_MS: u64 = 10_000;
/// A window this small or smaller in either side is never the main window.
const MIN_SIDE: f64 = 50.0;
/// Alpha above which a pixel is the phone's screen (80%).
const OPAQUE_ALPHA: u8 = 204;

/// Why a request was refused; [`Failure::code`] is the wire code.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Failure {
    NotRunning,
    NoWindow,
    /// The grant that is missing ("Screen Recording", "Accessibility").
    Permission(String),
    BadRequest(String),
    Failed(String),
}

impl Failure {
    pub fn code(&self) -> &'static str {
        match self {
            Failure::NotRunning => "mirroring_not_running",
            Failure::NoWindow => "mirroring_no_window",
            Failure::Permission(_) => "permission",
            Failure::BadRequest(_) => "bad_request",
            Failure::Failed(_) => "failed",
        }
    }

    pub fn message(&self) -> String {
        match self {
            Failure::NotRunning => "iPhone Mirroring is not running".into(),
            Failure::NoWindow => "iPhone Mirroring has no window".into(),
            Failure::Permission(what) => {
                format!("{what} permission is not granted to cmux Computer Use")
            }
            Failure::BadRequest(why) | Failure::Failed(why) => why.clone(),
        }
    }

    /// The worker's `error` object.
    pub fn to_json(&self) -> Value {
        json!({"code": self.code(), "message": self.message()})
    }
}

/// One request, parsed.
#[derive(Clone, Debug, PartialEq)]
pub enum Request {
    Window { content: bool },
    Screenshot { path: PathBuf, crop: bool },
    Perform(Vec<Step>),
    Launch,
}

impl Request {
    pub fn parse(request: &Value) -> Result<Request, Failure> {
        match request.get("op").and_then(Value::as_str) {
            Some("window") => Ok(Request::Window {
                content: request.get("content").and_then(Value::as_bool) == Some(true),
            }),
            Some("screenshot") => {
                let path = request
                    .get("path")
                    .and_then(Value::as_str)
                    .filter(|path| path.starts_with('/'))
                    .ok_or_else(|| {
                        Failure::BadRequest("screenshot needs an absolute path".into())
                    })?;
                Ok(Request::Screenshot {
                    path: PathBuf::from(path),
                    crop: request.get("crop").and_then(Value::as_bool).unwrap_or(false),
                })
            }
            Some("perform") => {
                let raw = request
                    .get("steps")
                    .and_then(Value::as_array)
                    .filter(|steps| steps.iter().all(Value::is_object))
                    .ok_or_else(|| Failure::BadRequest("perform needs steps".into()))?;
                let steps: Vec<Step> = raw.iter().filter_map(Step::parse).collect();
                if steps.len() != raw.len() {
                    return Err(Failure::BadRequest(
                        "perform has a step this worker cannot read".into(),
                    ));
                }
                Ok(Request::Perform(steps))
            }
            Some("launch") => Ok(Request::Launch),
            other => Err(Failure::BadRequest(format!(
                "unknown iphone-mirroring op {}",
                other.unwrap_or("nil")
            ))),
        }
    }
}

/// One step of a gesture, at window points (top-left of the window).
#[derive(Clone, Debug, PartialEq)]
pub enum Step {
    Move(Point),
    /// A press; `clicks` is the click count (2 for the second press of a double tap).
    Down(Point, i64),
    Drag(Point),
    Up(Point, i64),
    Pause(u64),
    /// One key press: a virtual key code, CGEventFlags, and the text it types.
    Key {
        code: u16,
        flags: u64,
        text: Option<String>,
    },
    /// The app menu item whose shortcut is `key` with `flags` (CGEventFlags), pressed through
    /// accessibility.
    Menu {
        key: String,
        flags: u64,
    },
    Scroll {
        at: Point,
        dx: i32,
        dy: i32,
    },
}

fn number(fields: &Value, key: &str) -> Option<f64> {
    fields.get(key).and_then(Value::as_f64).filter(|value| value.is_finite())
}

/// A non-negative whole number that fits `u64` (flags), absent as 0.
fn flags(fields: &Value) -> Option<u64> {
    match fields.get("flags") {
        None | Some(Value::Null) => Some(0),
        Some(value) => value.as_u64(),
    }
}

/// A scroll delta: absent as 0, any number that fits an `i32` (fractions round toward zero).
fn delta(fields: &Value, key: &str) -> Option<i32> {
    match fields.get(key) {
        None | Some(Value::Null) => Some(0),
        Some(value) => {
            let value = value.as_f64().filter(|v| v.is_finite())?.trunc();
            (f64::from(i32::MIN)..=f64::from(i32::MAX)).contains(&value).then(|| {
                #[allow(clippy::cast_possible_truncation, reason = "range checked above")]
                let delta = value as i32;
                delta
            })
        }
    }
}

impl Step {
    /// The step a JSON object names; None for one this worker cannot read.
    pub fn parse(fields: &Value) -> Option<Step> {
        let point = || Some(Point { x: number(fields, "x")?, y: number(fields, "y")? });
        let clicks = || match fields.get("clicks") {
            None | Some(Value::Null) => Some(1),
            Some(value) => value.as_i64().filter(|n| (0..=10).contains(n)),
        };
        match fields.get("kind").and_then(Value::as_str)? {
            "move" => Some(Step::Move(point()?)),
            "down" => Some(Step::Down(point()?, clicks()?)),
            "drag" => Some(Step::Drag(point()?)),
            "up" => Some(Step::Up(point()?, clicks()?)),
            "pause" => {
                let ms = fields.get("ms").and_then(Value::as_f64)?;
                #[allow(clippy::cast_possible_truncation, reason = "bounded to 0..=10000 first")]
                let ms = (0.0..=MAX_PAUSE_MS as f64).contains(&ms).then_some(ms as u64)?;
                Some(Step::Pause(ms))
            }
            "key" => {
                let code = fields.get("code").and_then(Value::as_u64).filter(|c| *c < 256)?;
                let code = u16::try_from(code).ok()?;
                let text = fields.get("text").and_then(Value::as_str).map(str::to_string);
                Some(Step::Key { code, flags: flags(fields)?, text })
            }
            "menu" => {
                let key = fields.get("key").and_then(Value::as_str).filter(|k| !k.is_empty())?;
                Some(Step::Menu { key: key.to_string(), flags: flags(fields)? })
            }
            "scroll" => Some(Step::Scroll {
                at: point()?,
                dx: delta(fields, "dx")?,
                dy: delta(fields, "dy")?,
            }),
            _ => None,
        }
    }
}

/// A mouse event's kind (left button).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MouseKind {
    Moved,
    Down,
    Dragged,
    Up,
}

/// One event the backend posts to iPhone Mirroring's process, aimed at its window.
#[derive(Clone, Debug, PartialEq)]
pub enum Event {
    /// `global`: the event's location (global points); `local`: inside the window (the window
    /// location stamp AppKit needs to route an event posted to a background process). `clicks`:
    /// the click state, 0 to leave it unset.
    Mouse { kind: MouseKind, global: Point, local: Point, clicks: i64 },
    /// Pixel units, two wheels: `dy` vertical, `dx` horizontal.
    Scroll { global: Point, local: Point, dx: i32, dy: i32 },
    /// One key event (down or up) with its flags and UTF-16 text (empty: none).
    Key { code: u16, down: bool, flags: u64, text: Vec<u16> },
}

/// The events a mouse, scroll or key step posts, for a window whose top-left is `origin`
/// (global points). Pauses and menu commands post no event: empty.
pub fn events(step: &Step, origin: Point) -> Vec<Event> {
    let global = |at: &Point| Point { x: origin.x + at.x, y: origin.y + at.y };
    let mouse =
        |kind, at: &Point, clicks| Event::Mouse { kind, global: global(at), local: *at, clicks };
    match step {
        Step::Move(at) => vec![mouse(MouseKind::Moved, at, 0)],
        Step::Down(at, clicks) => vec![mouse(MouseKind::Down, at, *clicks)],
        Step::Drag(at) => vec![mouse(MouseKind::Dragged, at, 1)],
        Step::Up(at, clicks) => vec![mouse(MouseKind::Up, at, *clicks)],
        Step::Scroll { at, dx, dy } => {
            vec![Event::Scroll { global: global(at), local: *at, dx: *dx, dy: *dy }]
        }
        Step::Key { code, flags, text } => {
            let text: Vec<u16> = text.as_deref().unwrap_or_default().encode_utf16().collect();
            [true, false]
                .into_iter()
                .map(|down| Event::Key { code: *code, down, flags: *flags, text: text.clone() })
                .collect()
        }
        Step::Pause(_) | Step::Menu { .. } => Vec::new(),
    }
}

/// CGEventFlags masks.
pub const FLAG_SHIFT: u64 = 1 << 17;
pub const FLAG_CONTROL: u64 = 1 << 18;
pub const FLAG_OPTION: u64 = 1 << 19;
pub const FLAG_COMMAND: u64 = 1 << 20;

/// CGEventFlags as kAXMenuItemModifiers bits: 1 shift, 2 option, 4 control, 8 no command.
pub fn ax_modifiers(flags: u64) -> i64 {
    let mut bits = 0;
    if flags & FLAG_SHIFT != 0 {
        bits |= 1;
    }
    if flags & FLAG_OPTION != 0 {
        bits |= 2;
    }
    if flags & FLAG_CONTROL != 0 {
        bits |= 4;
    }
    if flags & FLAG_COMMAND == 0 {
        bits |= 8;
    }
    bits
}

/// One window server entry the window choice reads.
#[derive(Clone, Debug, PartialEq)]
pub struct WindowEntry {
    pub id: u32,
    pub pid: i32,
    pub layer: i64,
    /// Global points, top-left origin.
    pub frame: Rect,
    pub on_screen: bool,
}

/// The main window as accessibility reads it: its frame, and the text and buttons of a prompt in
/// it ("Unlock Your iPhone ...", "Connect").
#[derive(Clone, Debug, Default, PartialEq)]
pub struct AxWindow {
    pub frame: Rect,
    pub texts: Vec<String>,
    pub has_button: bool,
}

/// iPhone Mirroring's main window now.
#[derive(Clone, Debug, PartialEq)]
pub struct WindowState {
    pub pid: i32,
    pub window: u32,
    /// Global points, top-left origin.
    pub frame: Rect,
    pub on_screen: bool,
    /// A phone's screen shows (no connect, unlock or "in use" prompt in the window).
    pub connected: bool,
    /// The prompt's text when not connected.
    pub prompt: Vec<String>,
}

impl WindowState {
    pub fn fields(&self) -> Map<String, Value> {
        let value = json!({
            "pid": self.pid, "window": self.window, "on_screen": self.on_screen,
            "connected": self.connected, "prompt": self.prompt,
            "frame": rect_json(&self.frame),
        });
        match value {
            Value::Object(fields) => fields,
            _ => Map::new(),
        }
    }
}

fn rect_json(rect: &Rect) -> Value {
    json!({"x": rect.x, "y": rect.y, "width": rect.width, "height": rect.height})
}

fn close(a: &Rect, b: &Rect) -> bool {
    (a.x - b.x).abs() < 2.0
        && (a.y - b.y).abs() < 2.0
        && (a.width - b.width).abs() < 2.0
        && (a.height - b.height).abs() < 2.0
}

/// `pid`'s main window among `windows`: the one whose frame is accessibility's main window's,
/// else its largest portrait normal window.
pub fn choose_window<'a>(
    windows: &'a [WindowEntry],
    pid: i32,
    ax: Option<&AxWindow>,
) -> Option<&'a WindowEntry> {
    let candidates = || {
        windows.iter().filter(move |w| {
            w.pid == pid && w.layer == 0 && w.frame.width > MIN_SIDE && w.frame.height > MIN_SIDE
        })
    };
    ax.and_then(|ax| candidates().find(|w| close(&w.frame, &ax.frame))).or_else(|| {
        candidates().filter(|w| w.frame.height > w.frame.width).max_by(|a, b| {
            (a.frame.width * a.frame.height).total_cmp(&(b.frame.width * b.frame.height))
        })
    })
}

/// The bounding box of the opaque pixels (alpha > 80%) of a `width` x `height` alpha map (row 0
/// at the top), in pixels: the phone's screen, since the window around it is transparent.
pub fn opaque_bounds(alpha: impl Fn(u32, u32) -> u8, width: u32, height: u32) -> Option<Rect> {
    let mut found: Option<(u32, u32, u32, u32)> = None;
    for y in 0..height {
        for x in 0..width {
            if alpha(x, y) > OPAQUE_ALPHA {
                found = Some(match found {
                    None => (x, y, x, y),
                    Some((x0, y0, x1, y1)) => (x0.min(x), y0.min(y), x1.max(x), y1.max(y)),
                });
            }
        }
    }
    let (x0, y0, x1, y1) = found?;
    Some(Rect {
        x: f64::from(x0),
        y: f64::from(y0),
        width: f64::from(x1) - f64::from(x0) + 1.0,
        height: f64::from(y1) - f64::from(y0) + 1.0,
    })
}

/// A frame's opaque box (its RGBA alpha channel).
pub fn frame_opaque_bounds(frame: &RawFrame) -> Option<Rect> {
    let width = usize::try_from(frame.width).ok()?;
    let alpha = |x: u32, y: u32| {
        let (Ok(x), Ok(y)) = (usize::try_from(x), usize::try_from(y)) else { return 0 };
        y.checked_mul(width)
            .and_then(|row| row.checked_add(x))
            .and_then(|pixel| pixel.checked_mul(4))
            .and_then(|at| at.checked_add(3))
            .and_then(|at| frame.rgba.get(at).copied())
            .unwrap_or(0)
    };
    opaque_bounds(alpha, frame.width, frame.height)
}

/// `pixels` (a pixel rect) in window points at `scale` pixels per point.
fn points(pixels: &Rect, scale: f64) -> Value {
    rect_json(&Rect {
        x: pixels.x / scale,
        y: pixels.y / scale,
        width: pixels.width / scale,
        height: pixels.height / scale,
    })
}

/// The pixels of `frame` inside `rect` (pixels), as tightly packed RGBA.
pub fn crop(frame: &RawFrame, rect: &Rect) -> Option<(u32, u32, Vec<u8>)> {
    let to_u32 = |value: f64| {
        (value.is_finite() && value >= 0.0 && value <= f64::from(u32::MAX)).then(|| {
            #[allow(clippy::cast_possible_truncation, reason = "range checked above")]
            let whole = value as u32;
            whole
        })
    };
    let (x, y, width, height) =
        (to_u32(rect.x)?, to_u32(rect.y)?, to_u32(rect.width)?, to_u32(rect.height)?);
    if width == 0
        || height == 0
        || x.checked_add(width)? > frame.width
        || y.checked_add(height)? > frame.height
    {
        return None;
    }
    let stride = usize::try_from(frame.width).ok()?.checked_mul(4)?;
    let row_bytes = usize::try_from(width).ok()?.checked_mul(4)?;
    let left = usize::try_from(x).ok()?.checked_mul(4)?;
    let mut out = Vec::with_capacity(row_bytes.checked_mul(usize::try_from(height).ok()?)?);
    for row in y..y.checked_add(height)? {
        let start = usize::try_from(row).ok()?.checked_mul(stride)?.checked_add(left)?;
        out.extend_from_slice(frame.rgba.get(start..start.checked_add(row_bytes)?)?);
    }
    Some((width, height, out))
}

/// Premultiplied RGBA (as captures come) to straight alpha (as PNG stores it), in place.
pub fn unpremultiply(rgba: &mut [u8]) {
    for pixel in rgba.chunks_exact_mut(4) {
        let [r, g, b, a] = pixel else { continue };
        if *a == 0 || *a == u8::MAX {
            continue;
        }
        let alpha = u16::from(*a);
        for channel in [r, g, b] {
            let straight = (u16::from(*channel) * 255 + alpha / 2) / alpha;
            *channel = u8::try_from(straight.min(255)).unwrap_or(u8::MAX);
        }
    }
}

/// What the handler needs from the platform: iPhone Mirroring's process, the window server, the
/// accessibility tree, the worker's own capture and its per-process event posting.
pub trait Backend: Send + Sync {
    /// iPhone Mirroring's pid while it runs.
    fn running_pid(&self) -> Option<i32>;
    /// Every window the window server knows.
    fn windows(&self) -> Vec<WindowEntry>;
    /// The main window through accessibility; None without the grant or a window.
    fn ax_main_window(&self, pid: i32) -> Option<AxWindow>;
    fn screen_capture_granted(&self) -> bool;
    fn accessibility_granted(&self) -> bool;
    /// One window's pixels (RGBA, premultiplied), also while it is hidden or covered.
    fn capture(&self, window: u32) -> Result<RawFrame, String>;
    /// Posts one event to `pid`, aimed at `window` (never activating the app).
    fn post(&self, pid: i32, window: u32, event: &Event) -> Result<(), Failure>;
    /// Presses the menu item whose shortcut is `key` with kAXMenuItemModifiers `modifiers`.
    fn press_menu(&self, pid: i32, key: &str, modifiers: i64) -> Result<(), Failure>;
    /// Starts iPhone Mirroring hidden, in the background (`open -g -j -b`).
    fn launch(&self) -> Result<(), String>;
    /// Holds a press for a pause step.
    fn sleep(&self, duration: Duration) {
        std::thread::sleep(duration);
    }
}

/// One request's answer fields.
pub fn handle(backend: &dyn Backend, request: &Value) -> Result<Value, Failure> {
    match Request::parse(request)? {
        Request::Window { content: false } => {
            window(backend).map(|state| Value::Object(state.fields()))
        }
        Request::Window { content: true } => measure(backend),
        Request::Screenshot { path, crop } => screenshot(backend, &path, crop),
        Request::Perform(steps) => perform(backend, &steps),
        Request::Launch => launch(backend),
    }
}

/// The main window's state now.
pub fn window(backend: &dyn Backend) -> Result<WindowState, Failure> {
    let pid = backend.running_pid().ok_or(Failure::NotRunning)?;
    let ax = backend.ax_main_window(pid);
    let windows = backend.windows();
    let chosen = choose_window(&windows, pid, ax.as_ref()).ok_or(Failure::NoWindow)?;
    let prompt = ax.as_ref().map(|ax| ax.texts.clone()).unwrap_or_default();
    let connected = ax.as_ref().is_some_and(|ax| ax.texts.is_empty() && !ax.has_button);
    Ok(WindowState {
        pid,
        window: chosen.id,
        frame: chosen.frame,
        on_screen: chosen.on_screen,
        connected,
        prompt,
    })
}

/// Pixels per point of a capture of `state`'s window.
fn scale_of(frame: &RawFrame, state: &WindowState) -> f64 {
    if state.frame.width > 0.0 { f64::from(frame.width) / state.frame.width } else { 1.0 }
}

/// The window and the phone screen's rectangle in it, from a capture written nowhere.
fn measure(backend: &dyn Backend) -> Result<Value, Failure> {
    if !backend.screen_capture_granted() {
        return Err(Failure::Permission("Screen Recording".into()));
    }
    let state = window(backend)?;
    let mut fields = state.fields();
    if let Ok(frame) = backend.capture(state.window)
        && state.frame.width > 0.0
        && let Some(opaque) = frame_opaque_bounds(&frame)
    {
        fields.insert("content".into(), points(&opaque, scale_of(&frame, &state)));
    }
    Ok(Value::Object(fields))
}

/// A PNG of the window at `path`; `crop`: only the phone's screen (the window's opaque pixels).
fn screenshot(
    backend: &dyn Backend,
    path: &std::path::Path,
    crop_to_screen: bool,
) -> Result<Value, Failure> {
    if !backend.screen_capture_granted() {
        return Err(Failure::Permission("Screen Recording".into()));
    }
    let state = window(backend)?;
    let start = Instant::now();
    let frame = backend.capture(state.window).map_err(Failure::Failed)?;
    let scale = scale_of(&frame, &state);
    let opaque = frame_opaque_bounds(&frame);
    let cropped = opaque.as_ref().filter(|_| crop_to_screen).and_then(|rect| crop(&frame, rect));
    let (width, height, mut rgba) =
        cropped.unwrap_or_else(|| (frame.width, frame.height, frame.rgba.clone()));
    unpremultiply(&mut rgba);
    let png = crate::frame::encode_png(width, height, &rgba)
        .map_err(|error| Failure::Failed(format!("could not encode the screenshot: {error}")))?;
    write_atomically(path, &png)
        .map_err(|error| Failure::Failed(format!("could not write {}: {error}", path.display())))?;
    let mut fields = state.fields();
    fields.insert("width".into(), json!(width));
    fields.insert("height".into(), json!(height));
    fields.insert("scale".into(), json!(scale));
    fields
        .insert("ms".into(), json!(u64::try_from(start.elapsed().as_millis()).unwrap_or(u64::MAX)));
    if let Some(opaque) = opaque.filter(|_| scale > 0.0) {
        fields.insert("content".into(), points(&opaque, scale));
    }
    Ok(Value::Object(fields))
}

fn write_atomically(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    let mut name = path.file_name().map(std::ffi::OsStr::to_os_string).unwrap_or_default();
    name.push(format!(".{}.tmp", std::process::id()));
    let staging = path.with_file_name(name);
    std::fs::write(&staging, bytes)?;
    std::fs::rename(&staging, path).inspect_err(|_| {
        let _ = std::fs::remove_file(&staging);
    })
}

/// Posts `steps` in order; stops at the first that fails.
fn perform(backend: &dyn Backend, steps: &[Step]) -> Result<Value, Failure> {
    if !backend.accessibility_granted() {
        return Err(Failure::Permission("Accessibility".into()));
    }
    let state = window(backend)?;
    let origin = Point { x: state.frame.x, y: state.frame.y };
    for step in steps {
        match step {
            Step::Pause(ms) => backend.sleep(Duration::from_millis(*ms)),
            Step::Menu { key, flags } => {
                backend.press_menu(state.pid, key, ax_modifiers(*flags))?;
            }
            _ => {
                for event in events(step, origin) {
                    backend.post(state.pid, state.window, &event)?;
                }
            }
        }
    }
    Ok(json!({"posted": steps.len(), "pid": state.pid}))
}

/// Starts iPhone Mirroring hidden; a running app is left as it is.
fn launch(backend: &dyn Backend) -> Result<Value, Failure> {
    if let Some(pid) = backend.running_pid() {
        return Ok(json!({"pid": pid, "launched": false}));
    }
    backend
        .launch()
        .map_err(|why| Failure::Failed(format!("could not start iPhone Mirroring: {why}")))?;
    Ok(json!({"launched": true}))
}

#[cfg(test)]
#[path = "iphone_mirroring_tests.rs"]
mod tests;
