//! iPhone Use's `bluetooth` driver's parts that need a system grant, served by the Computer Use
//! worker so the Bluetooth grant is the worker's (the Screen Sharing helper's), asked once beside
//! Screen Recording and Accessibility: the Mac as a classic Bluetooth keyboard and pointer for a
//! paired iPhone. The cmux app plans every input (cmux-phone-core's `bluetooth_hid_plan`) and reads
//! the phone's lockdown values; this side only publishes the HID record, connects, and writes the
//! reports with the gesture's own timing.
//!
//! The cmux app sends `remote-host-call computer_use.iphone_bluetooth {op, ...}`; the daemon hands it
//! to the worker as the control line `{"type":"iphone-bluetooth","id":N,"request":{...}}` (worker.rs)
//! and the worker answers `{"type":"iphone-bluetooth","id":N,"result":{...}}` or
//! `"error":{code,message}`. The wire contract is cmux Remote's Swift handler's
//! (CmuxRemoteComputerUse IPhoneBluetooth.swift), so the app's driver (CmuxNextPhone
//! Drivers/Bluetooth) works against either. Ops:
//!
//! - `start {record}`: publishes the HID record (hex, bluetoothd's form) once; later starts answer
//!   at once. `{"started": true}`.
//! - `connect {address}`: opens the HID channels (control and interrupt) to a paired phone;
//!   `{"connected": bool}` after at most [`CONNECT_WAIT`].
//! - `write {steps: [{report, after_ms}]}`: writes the reports in order, waiting `after_ms` after
//!   each. `{"written": N}`.
//! - `capture {udid, device_name, path}`: the phone's capture device. This worker has none, so it
//!   answers `capture_no_frame` at once and the app's driver takes `devicectl`'s screenshot.
//!
//! Refusal codes: `bluetooth_unavailable`, `permission`, `bluetooth_not_connected`,
//! `capture_no_frame`, `bad_request`, `failed`. The platform part (CoreBluetooth's private classic
//! manager) is `platform/macos/iphone_bluetooth.rs`.

use std::sync::Arc;
use std::sync::mpsc::{Sender, channel};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

/// The worker control line's type, request and answer.
pub const CONTROL_TYPE: &str = "iphone-bluetooth";
/// Longest wait after one report of a gesture (a long press is a few seconds).
pub const MAX_STEP_MS: u64 = 10_000;
/// Longest whole write: the daemon gives one call [`crate`]'s host 20 s.
pub const MAX_TOTAL_MS: u64 = 15_000;
/// Most reports in one write (a long swipe's path is a few hundred).
pub const MAX_STEPS: usize = 4_000;
/// Longest report: the HIDP header, the id and the 8-byte pointer body.
pub const MAX_REPORT_BYTES: usize = 16;
/// How long `connect` waits for the interrupt channel: the phone accepts the HID channels about a
/// second after the link comes up.
pub const CONNECT_WAIT: Duration = Duration::from_secs(4);
/// How often `connect` reads the link's state while it waits.
const CONNECT_POLL: Duration = Duration::from_millis(100);

/// Why a request was refused; [`Failure::code`] is the wire code.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Failure {
    Unavailable,
    /// This Mac's Bluetooth is off.
    BluetoothOff,
    /// The grant that is missing ("Bluetooth").
    Permission(String),
    NotConnected,
    NoFrame,
    BadRequest(String),
    Failed(String),
}

impl Failure {
    pub fn code(&self) -> &'static str {
        match self {
            Failure::Unavailable => "bluetooth_unavailable",
            Failure::BluetoothOff => "bluetooth_off",
            Failure::Permission(_) => "permission",
            Failure::NotConnected => "bluetooth_not_connected",
            Failure::NoFrame => "capture_no_frame",
            Failure::BadRequest(_) => "bad_request",
            Failure::Failed(_) => "failed",
        }
    }

    pub fn message(&self) -> String {
        match self {
            Failure::Unavailable => {
                "this Mac's Bluetooth cannot act as a keyboard and pointer".into()
            }
            Failure::BluetoothOff => "this Mac's Bluetooth is off".into(),
            Failure::Permission(what) => {
                format!("{what} permission is not granted to cmux Computer Use")
            }
            Failure::NotConnected => "no Bluetooth HID channel to the iPhone is open".into(),
            Failure::NoFrame => "the iPhone's capture device gave no frame".into(),
            Failure::BadRequest(why) | Failure::Failed(why) => why.clone(),
        }
    }

    /// The worker's `error` object.
    pub fn to_json(&self) -> Value {
        json!({"code": self.code(), "message": self.message()})
    }
}

/// One report and the wait after it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Step {
    pub report: Vec<u8>,
    pub after_ms: u64,
}

/// One request, parsed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Request {
    Start { record: Vec<u8> },
    Connect { address: String },
    Write(Vec<Step>),
    Capture,
}

impl Request {
    pub fn parse(request: &Value) -> Result<Request, Failure> {
        match request.get("op").and_then(Value::as_str) {
            Some("start") => request
                .get("record")
                .and_then(Value::as_str)
                .and_then(unhex)
                .filter(|record| !record.is_empty())
                .map(|record| Request::Start { record })
                .ok_or_else(|| Failure::BadRequest("start needs the record as hex".into())),
            Some("connect") => request
                .get("address")
                .and_then(Value::as_str)
                .filter(|address| is_address(address))
                .map(|address| Request::Connect { address: address.to_owned() })
                .ok_or_else(|| Failure::BadRequest("connect needs a Bluetooth address".into())),
            Some("write") => {
                let raw = request
                    .get("steps")
                    .and_then(Value::as_array)
                    .ok_or_else(|| Failure::BadRequest("write needs steps".into()))?;
                steps(raw).map(Request::Write)
            }
            Some("capture") => {
                let text = |key: &str| {
                    request.get(key).and_then(Value::as_str).filter(|value| !value.is_empty())
                };
                if text("udid").is_none()
                    || text("device_name").is_none()
                    || !text("path").is_some_and(|path| path.starts_with('/'))
                {
                    return Err(Failure::BadRequest(
                        "capture needs udid, device_name and an absolute path".into(),
                    ));
                }
                Ok(Request::Capture)
            }
            other => Err(Failure::BadRequest(format!(
                "unknown iphone-bluetooth op {}",
                other.unwrap_or("nil")
            ))),
        }
    }
}

/// The steps of a write, all or nothing: a malformed or unbounded step refuses the whole write.
pub fn steps(raw: &[Value]) -> Result<Vec<Step>, Failure> {
    if raw.len() > MAX_STEPS {
        return Err(Failure::BadRequest(format!("write has more than {MAX_STEPS} steps")));
    }
    let mut steps = Vec::with_capacity(raw.len());
    let mut total = 0u64;
    for fields in raw {
        let report = fields
            .get("report")
            .and_then(Value::as_str)
            .and_then(unhex)
            .filter(|bytes| !bytes.is_empty() && bytes.len() <= MAX_REPORT_BYTES)
            .ok_or_else(|| {
                Failure::BadRequest("write has a report this worker cannot read".into())
            })?;
        let after_ms = match fields.get("after_ms") {
            None | Some(Value::Null) => 0,
            Some(value) => value.as_u64().filter(|ms| *ms <= MAX_STEP_MS).ok_or_else(|| {
                Failure::BadRequest(format!(
                    "write waits longer than {MAX_STEP_MS} ms after a report"
                ))
            })?,
        };
        total = total.saturating_add(after_ms);
        steps.push(Step { report, after_ms });
    }
    if total > MAX_TOTAL_MS {
        return Err(Failure::BadRequest(format!("write takes longer than {MAX_TOTAL_MS} ms")));
    }
    Ok(steps)
}

/// `AA:BB:CC:DD:EE:FF`.
pub fn is_address(text: &str) -> bool {
    let parts: Vec<&str> = text.split(':').collect();
    parts.len() == 6
        && parts.iter().all(|part| part.len() == 2 && u8::from_str_radix(part, 16).is_ok())
}

/// Bytes of an even-length hex string; None for anything else.
pub fn unhex(text: &str) -> Option<Vec<u8>> {
    if !text.len().is_multiple_of(2) || !text.is_ascii() {
        return None;
    }
    (0..text.len()).step_by(2).map(|at| u8::from_str_radix(&text[at..at + 2], 16).ok()).collect()
}

/// Why the HID link did not start.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum StartError {
    /// No classic manager (an OS without the private API), or it never powered on.
    Unavailable,
    /// The manager says this Mac's Bluetooth is off (the only answer that may say so: the app can't
    /// read the power state itself on every macOS).
    PoweredOff,
    /// This process may not use Bluetooth (the person has not allowed it, or turned it off).
    Unauthorized,
    /// bluetoothd refused the record.
    Refused,
}

/// CoreBluetooth's `CBManagerAuthorization` for this process: not determined (never asked),
/// restricted, denied, allowed always.
pub const AUTHORIZATION_NOT_DETERMINED: isize = 0;
pub const AUTHORIZATION_ALLOWED_ALWAYS: isize = 3;

/// Whether this process may use Bluetooth, read before the classic manager: bluetoothd answers a
/// classic session of a process it has no Bluetooth approval for with the state "Unsupported", not
/// "Unauthorized" (2026-12-12, the `iphone-use-preview6` DEV helper: TCC's preflight said not
/// determined, bluetoothd sent "Unsupported", and the app said this Mac's Bluetooth can't be a
/// keyboard instead of offering Allow Bluetooth). Anything but allowed is the permission step;
/// `None` (an OS without `+[CBManager authorization]`) leaves the decision to the manager's state.
pub fn authorization_gate(authorization: Option<isize>) -> Result<(), StartError> {
    match authorization {
        None | Some(AUTHORIZATION_ALLOWED_ALWAYS) => Ok(()),
        Some(_) => Err(StartError::Unauthorized),
    }
}

/// Whether to ask macOS for Bluetooth now: only while it has never been asked. The classic manager
/// only preflights (it never shows the prompt), so the worker asks through a public central
/// manager, whose first use shows macOS's one Bluetooth prompt for the helper.
pub fn should_ask(authorization: Option<isize>) -> bool {
    authorization == Some(AUTHORIZATION_NOT_DETERMINED)
}

/// Whether a paired device with this Apple model id may be an iPhone: an `iPhone…` id, or none
/// known. The helper listens only for these, never a paired keyboard or headphones.
pub fn may_be_phone(model: Option<&str>) -> bool {
    match model {
        None | Some("") => true,
        Some(model) => model.starts_with("iPhone"),
    }
}

/// Why a report was not written.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WriteError {
    NotConnected,
    Failed(String),
}

/// What the handler needs from the platform: the Mac's classic Bluetooth HID device.
pub trait Backend: Send + Sync {
    /// Opens the manager and publishes `record`; returns once bluetoothd took it.
    fn start(&self, record: &[u8]) -> Result<(), StartError>;
    /// Starts connecting to the paired phone at `address` (the channels open a moment later).
    fn connect(&self, address: &str);
    /// Whether the current link to a phone has both HID channels open and live
    /// ([`crate::iphone_bluetooth_link::Link::ready`]): an interrupt channel alone, or one of an
    /// earlier link, takes bytes the phone never reads.
    fn is_connected(&self) -> bool;
    /// Writes one report (HIDP header included) to the interrupt channel; `NotConnected` unless
    /// [`Backend::is_connected`] holds.
    fn write(&self, report: &[u8]) -> Result<(), WriteError>;
    /// Whether the started manager is still powered on (Bluetooth turned off after a start
    /// answers false, so the next start runs again and says so).
    fn powered(&self) -> bool {
        true
    }
    /// Waits between reports of one gesture and while a connect settles.
    fn sleep(&self, duration: Duration) {
        std::thread::sleep(duration);
    }
}

/// The handler's own state: whether the record is published (a later start answers at once).
#[derive(Default)]
pub struct Session {
    started: bool,
}

impl Session {
    /// One request's answer fields.
    pub fn handle(&mut self, backend: &dyn Backend, request: &Value) -> Result<Value, Failure> {
        match Request::parse(request)? {
            Request::Start { record } => {
                if self.started && !backend.powered() {
                    // Turned off since the start: start again, so the refusal says Bluetooth is
                    // off and the record is published anew once it is back on.
                    self.started = false;
                }
                if !self.started {
                    backend.start(&record).map_err(|error| match error {
                        StartError::Unavailable => Failure::Unavailable,
                        StartError::PoweredOff => Failure::BluetoothOff,
                        StartError::Unauthorized => Failure::Permission("Bluetooth".into()),
                        StartError::Refused => {
                            Failure::Failed("bluetoothd refused the HID record".into())
                        }
                    })?;
                    self.started = true;
                }
                Ok(json!({"started": true}))
            }
            Request::Connect { address } => Ok(json!({"connected": connect(backend, &address)})),
            Request::Write(steps) => write(backend, &steps),
            // No capture device stream here: the app's driver takes devicectl's screenshot.
            Request::Capture => Err(Failure::NoFrame),
        }
    }
}

fn connect(backend: &dyn Backend, address: &str) -> bool {
    if backend.is_connected() {
        return true;
    }
    backend.connect(address);
    let deadline = Instant::now() + CONNECT_WAIT;
    while Instant::now() < deadline {
        backend.sleep(CONNECT_POLL);
        if backend.is_connected() {
            return true;
        }
    }
    false
}

fn write(backend: &dyn Backend, steps: &[Step]) -> Result<Value, Failure> {
    for step in steps {
        backend.write(&step.report).map_err(|error| match error {
            WriteError::NotConnected => Failure::NotConnected,
            WriteError::Failed(why) => {
                Failure::Failed(format!("a report did not reach the iPhone: {why}"))
            }
        })?;
        if step.after_ms > 0 {
            backend.sleep(Duration::from_millis(step.after_ms));
        }
    }
    Ok(json!({"written": steps.len()}))
}

/// The control channel's answer to one HIDP transaction (Bluetooth HID profile 3.1): SET_PROTOCOL,
/// SET_IDLE and SET_REPORT get a successful handshake, GET_REPORT a zero report of the asked id,
/// HID_CONTROL (suspend, exit suspend, unplug) nothing.
pub fn control_reply(header: u8, report_id: Option<u8>) -> Vec<u8> {
    match header >> 4 {
        0x1 => Vec::new(),
        0x4 => {
            let id = report_id.unwrap_or(1);
            let mut reply = vec![0xA1, id];
            reply.resize(2 + report_body_size(id), 0);
            reply
        }
        _ => vec![0x00],
    }
}

/// The body size of each report in the map (cmux-phone-core bluetooth_hid::REPORT_MAP): keyboard
/// 8, pointer 8 (32 button bits, X, Y), consumer 2.
pub fn report_body_size(id: u8) -> usize {
    match id {
        1 | 2 => 8,
        _ => 2,
    }
}

/// Writes the reply to one request (its id, if it carried one, and the answer).
pub type Answer = Arc<dyn Fn(Option<u64>, Result<Value, Failure>) + Send + Sync>;

/// The worker's queue of Bluetooth requests: one at a time on their own thread, so a long press
/// never holds the control loop (a person's Stop must get through). `answer` writes the reply
/// line for a request that carries an id.
pub struct Queue {
    queue: Option<Sender<(Option<u64>, Value)>>,
    answer: Answer,
}

impl Queue {
    pub fn start(backend: Option<Arc<dyn Backend>>, answer: Answer) -> Queue {
        let queue = backend.and_then(|backend| {
            let (queue, requests) = channel::<(Option<u64>, Value)>();
            let answers = Arc::clone(&answer);
            std::thread::Builder::new()
                .name("cmux-cu-iphone-bluetooth".into())
                .spawn(move || {
                    let mut session = Session::default();
                    for (id, request) in requests {
                        answers(id, session.handle(backend.as_ref(), &request));
                    }
                })
                .ok()
                .map(|_| queue)
        });
        Queue { queue, answer }
    }

    pub fn submit(&self, id: Option<u64>, request: Value) {
        let refused = match &self.queue {
            Some(queue) => queue.send((id, request)).err().map(|_| Failure::Unavailable),
            None => Some(Failure::Unavailable),
        };
        if let Some(failure) = refused {
            (self.answer)(id, Err(failure));
        }
    }
}

/// The reply line for a request with `id`; None for one without.
pub fn reply_line(id: Option<u64>, answer: Result<Value, Failure>) -> Option<Value> {
    let id = id?;
    Some(match answer {
        Ok(result) => json!({"type": CONTROL_TYPE, "id": id, "result": result}),
        Err(failure) => json!({"type": CONTROL_TYPE, "id": id, "error": failure.to_json()}),
    })
}

#[cfg(test)]
#[path = "iphone_bluetooth_tests.rs"]
mod tests;
