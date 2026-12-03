//! `cmux-screen-sharing __browser-capture`: the screen capture of web pages in cmux, run in the
//! Screen Sharing helper so macOS charges it to the helper's Screen Recording grant, never to
//! cmux (plans/cmux-next/browser-permissions-shared-helper.md). The cmux app starts the helper's
//! verified copy with responsibility disclaimed (`SignedHelperLaunch`) when a page first shares
//! its screen and ends it by closing the channel; a grant made in System Settings reaches the
//! next worker with no restart of cmux. Hidden: people and agents never run it. No Chromium code
//! runs here: the worker captures and hands the app IOSurfaces, which the app gives Chromium.
//!
//! Pages' cameras and microphones run here too, under the helper's Camera and Microphone grants
//! (src/browser_capture/devices.rs), and their location (src/browser_location.rs).
//!
//! Channels: stdin and stdout are one end of a socket pair the app made (control, JSON lines);
//! frames go as Mach messages to a port the app checked in, and microphone audio to a second one
//! (src/mac/frame_port.rs).
//!
//! SECURITY:
//! - Only the app drives it. The control socket's peer is read from the kernel
//!   (`LOCAL_PEERTOKEN`): it must be the process that started this one (the parent), and when
//!   this helper is signed by a team, that process's running code must satisfy `anchor apple
//!   generic` with this helper's own Team ID and a `com.cmuxterm.app*` signing identifier (as
//!   `webrtc_child.rs` checks its child). `LOCAL_PEERTOKEN` names the last process to use the
//!   app's end (XNU updates it on each send and receive there), so the worker reads it again
//!   before each line and refuses one when another process (pid and pid version) used that end
//!   last. That re-check is a second line: what keeps other processes off the channel is that the
//!   app's end is close-on-exec and the app never hands it on, and the worker's ends reach no
//!   process but this one. An ad hoc (DEV) helper has no team to compare: its grants are keyed to
//!   its own code hash, so they are that dev build's alone, as with `__webrtc-host`.
//! - Every capture carries the app's consent. The first line (`hello`) gives a 32-byte key;
//!   each `start` carries `token = HMAC-SHA256(key, "cmux-capture-v1\n{kind}\n{source}\n{grant}\n
//!   {browser}\n{origin}\n{not_after_ms}")`, minted by the app only when the person allowed that
//!   page to capture that source (or cmux's site setting answered for them). The worker refuses a
//!   start whose token does not verify, has expired, lives longer than [`MAX_LIFETIME_MS`] (60 s) or
//!   names a grant already used.
//! - Capture ends on `stop`, when the app's channel closes (the app ended), when the person stops
//!   it from the menu bar, or when its window closes.
//!
//! Lines, app to worker (each one JSON object with one key):
//!   {"hello":{"version":1,"key":"<64 hex>","frames":"<bootstrap name>","audio":"<name>"}}
//!     first, once (`audio`, optional: the port pages' microphones send to)
//!     -> {"ready":{"version":1,"pid":N}}
//!   {"permissions":{}} -> {"permissions":{"screen_recording":bool,"camera":A,"microphone":A}},
//!     each A "granted", "denied" (or restricted) or "not_determined" (macOS never asked)
//!   {"request_permission":{"kind":"screen"|"camera"|"microphone"}} -> macOS's prompt for the
//!     helper (camera and microphone: only while macOS never asked), then the permissions line
//!   {"sources":{"id":N}} -> {"sources":{"id":N,"displays":[{"id":"display:<CGDirectDisplayID>",
//!     "width":W,"height":H,"main":bool}],"windows":[{"id":"window:<CGWindowID>","title":"..",
//!     "width":W,"height":H}]}} (the windows a page may share: other apps', on screen, titled)
//!   {"start":{"id":N,"kind":"display"|"window","source":"display:<n>"|"window:<n>","grant":"<32 hex>",
//!     "browser":B,"origin":"https://..","not_after_ms":T,"token":"<64 hex>","fps":F,"max_width":W}}
//!     -> {"started":{"id":N,"width":W,"height":H}}, then frames on the frame port
//!   {"start":{"id":N,"kind":"camera","source":"camera:<AVCaptureDevice uniqueID>",..,"fps":F,
//!     "max_width":W,"max_height":H}} -> {"started":{"id":N,"width":W,"height":H}}, then frames
//!     of that size (W x H, scaled and cropped from the camera's picture) on the frame port
//!   {"start":{"id":N,"kind":"microphone","source":"microphone:<CoreAudio UID>"|
//!     "microphone:default",..,"rate":R,"channels":1|2}} -> {"started":{"id":N,"rate":R,
//!     "channels":C}}, then one message per 10 ms quantum on the audio port, at exactly that rate
//!     and channels (src/mac/frame_port.rs)
//!   {"stop":{"id":N}} -> {"stopped":{"id":N}}
//!   location_open, location_close, location_watch, location_unwatch and
//!   {"request_permission":{"kind":"location"}}: pages' location (src/browser_location.rs)
//! Worker to app, unasked: {"ended":{"id":N,"reason":".."}} (the capture ended by itself: a window
//! closed, a camera or microphone disconnected).
//! Any refusal or failure: {"error":{"id":N,"of":"<the line's verb>" (both when the line had an
//! id),"code":"..","message":".."}}; codes: peer_refused, hello_required, bad_request,
//! consent_refused, needs_grant, capture_failed, frames_unavailable. A `sources` id and a `start`
//! id are the app's own two counters, so `of` says which request an error answers: a failed
//! `sources` never reads as the end of a capture with the same number, nor a failed `start` as an
//! answer to a `sources`.

mod devices;

use crate::browser_location::PageLocation;
use crate::mac::devices::Media;
use crate::mac::frame_port::{FrameInfo, FramePort, SendError};
use devices::{DeviceJob, Shape, Which};
use hmac::{Hmac, Mac};
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::Sha256;
use std::collections::{HashMap, VecDeque};
use std::io::{BufRead, BufReader, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::sync::Arc;
use std::thread::JoinHandle;

/// The hidden mode word (the app's `BrowserCaptureWorker`).
pub const MODE: &str = "__browser-capture";
/// The protocol version `hello` and `ready` carry.
pub const VERSION: u32 = 1;
/// The longest a token may stay valid: the app mints them for exactly this long (60 s, the
/// lifetime the design on cmux#13742 gives), so a token claiming more was not the app's.
pub const MAX_LIFETIME_MS: u64 = 60_000;
/// The longest control line taken.
const MAX_LINE: usize = 64 * 1024;
/// Captures running at once (a page asks for one; a few tabs may share at once).
const MAX_STREAMS: usize = 8;
/// The last frames sent, never written again while listed (ScreenCaptureKit's stay retained here,
/// the synthetic ring skips their slots), so no surface is written while a message naming it is
/// on its way (the receiver's contract: queue limit 1, a use count on receipt;
/// src/mac/frame_port.rs).
const HELD_FRAMES: usize = 3;
/// Frame rates a page may ask for.
const FPS_RANGE: std::ops::RangeInclusive<u32> = 1..=60;
const DEFAULT_FPS: u32 = 30;
/// The domain-separated prefix of every consent message.
const CONSENT_PREFIX: &str = "cmux-capture-v1";
/// The process exit code after refusing the peer.
const EXIT_REFUSED: i32 = 3;

/// Runs the worker on stdin and stdout until the app closes the channel; the exit code.
pub fn run(args: &[String]) -> i32 {
    if !args.is_empty() {
        eprintln!("usage: cmux-screen-sharing {MODE}");
        return 2;
    }
    let out = Arc::new(Out);
    let lines = out.clone();
    let location = PageLocation::new(Arc::new(move |line: &Value| lines.line(line)));
    let peer = match peer::verify(libc::STDIN_FILENO) {
        Ok(peer) => peer,
        Err(e) => {
            eprintln!("cmux-screen-sharing {MODE}: refused: {e}");
            out.error("peer_refused", &e);
            return EXIT_REFUSED;
        }
    };
    let mut worker = Worker::new(out, peer, location);
    let code = worker.serve();
    worker.stop_all();
    code
}

/// Writes whole lines to stdout (the control socket), one at a time across threads.
struct Out;

impl Out {
    fn line(&self, value: &Value) {
        let mut text = value.to_string();
        text.push('\n');
        let mut stdout = std::io::stdout().lock();
        // A closed channel means the app ended; the reader sees EOF and the worker exits.
        let _ = stdout.write_all(text.as_bytes()).and_then(|()| stdout.flush());
    }

    /// An error that answers no request (a line with no id, or none to read): no id, so no request
    /// waits on it (a request's error is ``Out::answer_error``, which names it).
    fn error(&self, code: &str, message: &str) {
        self.answer_error("", None, code, message);
    }

    /// An error answering the request `of` (the line's verb) with `id`: both go in when it had one.
    fn answer_error(&self, of: &str, id: Option<u64>, code: &str, message: &str) {
        let mut error = json!({ "code": code, "message": message });
        if let (Some(id), Some(map)) = (id, error.as_object_mut()) {
            map.insert("id".into(), json!(id));
            if !of.is_empty() {
                map.insert("of".into(), json!(of));
            }
        }
        self.line(&json!({ "error": error }));
    }
}

/// One verified consent check's inputs.
#[derive(Clone, Copy, Debug)]
pub struct Ask<'a> {
    pub kind: &'a str,
    pub source: &'a str,
    pub grant: &'a str,
    pub browser: i64,
    pub origin: &'a str,
    pub not_after_ms: u64,
    pub token: &'a str,
}

/// The key the app gave and the grants already used.
pub struct Consent {
    key: [u8; 32],
    /// Grant id to its expiry: kept until it expires (then a replay is refused as expired).
    used: HashMap<String, u64>,
}

impl Consent {
    pub fn new(key: [u8; 32]) -> Self {
        Self { key, used: HashMap::new() }
    }

    /// The message the app's token signs.
    pub fn message(ask: &Ask<'_>) -> String {
        format!(
            "{CONSENT_PREFIX}\n{}\n{}\n{}\n{}\n{}\n{}",
            ask.kind, ask.source, ask.grant, ask.browser, ask.origin, ask.not_after_ms
        )
    }

    /// Ok once per valid token; the reason otherwise.
    pub fn check(&mut self, ask: &Ask<'_>, now_ms: u64) -> Result<(), &'static str> {
        let device = matches!(ask.kind, "camera" | "microphone");
        if !device && !matches!(ask.kind, "display" | "window" | "location") {
            return Err("unknown capture kind");
        }
        if ask.grant.len() != 32
            || !ask.grant.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
        {
            return Err("the grant is not 32 lowercase hex digits");
        }
        let plain = |text: &str, max: usize| {
            !text.is_empty() && text.len() <= max && text.bytes().all(|b| b.is_ascii_graphic())
        };
        // A device's id is Chromium's: UTF-8 of at most 256 bytes after the `<kind>:` prefix (a
        // CoreAudio UID may hold spaces), with no control characters.
        let device_id = |text: &str| {
            let id = text.split_once(':').map_or("", |(_, id)| id);
            !id.is_empty() && id.len() <= 256 && !text.contains(char::is_control)
        };
        let source = if device { device_id(ask.source) } else { plain(ask.source, 256) };
        if !plain(ask.origin, 2048) || !source {
            return Err("the origin or source is not plain text");
        }
        if ask.not_after_ms < now_ms {
            return Err("the consent expired");
        }
        if ask.not_after_ms > now_ms.saturating_add(MAX_LIFETIME_MS) {
            return Err("the consent lives too long");
        }
        let token = hex32(ask.token).ok_or("the token is not 64 hex digits")?;
        let mut mac = Hmac::<Sha256>::new_from_slice(&self.key).map_err(|_| "bad key")?;
        mac.update(Self::message(ask).as_bytes());
        // Constant time (hmac's verify).
        mac.verify_slice(&token).map_err(|_| "the token does not match")?;
        self.used.retain(|_, until| *until >= now_ms);
        if self.used.contains_key(ask.grant) {
            return Err("the grant was already used");
        }
        self.used.insert(ask.grant.to_owned(), ask.not_after_ms);
        Ok(())
    }
}

/// 64 hex digits as 32 bytes.
pub fn hex32(text: &str) -> Option<[u8; 32]> {
    let bytes = text.as_bytes();
    if bytes.len() != 64 {
        return None;
    }
    let digit = |b: u8| match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    };
    let mut out = [0u8; 32];
    for (slot, pair) in out.iter_mut().zip(bytes.chunks_exact(2)) {
        let [high, low] = pair else { return None };
        *slot = (digit(*high)? << 4) | digit(*low)?;
    }
    Some(out)
}

/// The wall clock in ms (the app's `not_after_ms` clock).
fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
}

#[derive(Deserialize)]
struct Hello {
    version: u32,
    key: String,
    frames: String,
    /// The audio port's bootstrap name (pages' microphones), when the app checked one in.
    audio: Option<String>,
}

#[derive(Deserialize)]
struct Start {
    id: u64,
    kind: String,
    source: String,
    grant: String,
    browser: i64,
    origin: String,
    not_after_ms: u64,
    token: String,
    fps: Option<u32>,
    max_width: Option<u32>,
    /// A camera's frame height (with `max_width`, the size the page asked for).
    max_height: Option<u32>,
    /// A microphone's stream: its rate in Hz and its channels.
    rate: Option<u32>,
    channels: Option<u32>,
}

/// What a start captures.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Source {
    Display(u32),
    Window(u32),
    /// Bench builds: a generated picture with the frame marker (tests; no grant needed).
    #[cfg(feature = "bench")]
    Synthetic,
}

impl Source {
    fn parse(kind: &str, source: &str) -> Option<Self> {
        let number = |text: &str| text.parse::<u32>().ok().filter(|_| !text.starts_with('+'));
        match (kind, source.split_once(':')) {
            ("display", Some(("display", id))) => number(id).map(Self::Display),
            ("window", Some(("window", id))) => number(id).map(Self::Window),
            #[cfg(feature = "bench")]
            ("display", None) if source == "synthetic" => Some(Self::Synthetic),
            _ => None,
        }
    }
}

struct Stream {
    /// Dropped to stop the capture thread (its poll sees the hang-up).
    stop: Option<OwnedFd>,
    thread: Option<JoinHandle<()>>,
}

impl Stream {
    fn end(&mut self) {
        drop(self.stop.take());
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

struct Worker {
    out: Arc<Out>,
    peer: peer::Peer,
    consent: Option<Consent>,
    frames: Option<Arc<FramePort>>,
    /// The audio port hello named (pages' microphones).
    audio: Option<Arc<FramePort>>,
    streams: HashMap<u64, Stream>,
    /// Pages' location sessions and the helper's CoreLocation while one is open.
    location: PageLocation,
}

impl Worker {
    fn new(out: Arc<Out>, peer: peer::Peer, location: PageLocation) -> Self {
        let streams = HashMap::new();
        Self { out, peer, consent: None, frames: None, audio: None, streams, location }
    }

    /// Reads lines until EOF; the exit code.
    fn serve(&mut self) -> i32 {
        // SAFETY: fd 0 is this process's stdin, open for its whole life; ManuallyDrop keeps it open.
        let input = std::mem::ManuallyDrop::new(unsafe { std::fs::File::from_raw_fd(0) });
        let mut reader = BufReader::new(&*input);
        let mut line = String::new();
        loop {
            line.clear();
            let read = reader.by_ref().take(MAX_LINE as u64 + 1).read_line(&mut line);
            match read {
                Ok(0) => return 0,
                Ok(n) if n > MAX_LINE => {
                    self.out.error("bad_request", "the line is too long");
                    return 2;
                }
                Ok(_) => {}
                Err(e) => {
                    eprintln!("cmux-screen-sharing {MODE}: the control channel failed: {e}");
                    return 1;
                }
            }
            // The app's end was last used by the process the start-up check accepted (module doc).
            if let Err(e) = self.peer.same(libc::STDIN_FILENO) {
                eprintln!("cmux-screen-sharing {MODE}: refused: {e}");
                self.out.error("peer_refused", &e);
                return EXIT_REFUSED;
            }
            if let Some(code) = self.handle(line.trim_end()) {
                return code;
            }
        }
    }

    /// One line; Some(exit code) to end the worker.
    fn handle(&mut self, line: &str) -> Option<i32> {
        let value: Value = match serde_json::from_str(line) {
            Ok(value) => value,
            Err(e) => {
                self.out.error("bad_request", &format!("not JSON: {e}"));
                return None;
            }
        };
        let Some((verb, body)) =
            value.as_object().filter(|o| o.len() == 1).and_then(|o| o.iter().next())
        else {
            self.out.error("bad_request", "a line is one object with one key");
            return None;
        };
        let id = body.get("id").and_then(Value::as_u64);
        if verb == "hello" {
            return self.hello(body);
        }
        if self.consent.is_none() {
            self.out.answer_error(verb, id, "hello_required", "the first line must be hello");
            return Some(2);
        }
        if let Some(consent) = self.consent.as_mut() {
            if self.location.handle(verb, body, consent, now_ms()) {
                return None;
            }
        }
        match verb.as_str() {
            "permissions" => permissions(&self.out),
            "request_permission" => self.request_permission(id, body),
            "sources" => self.sources(id),
            "start" => self.start(body),
            "stop" => match id {
                Some(id) => {
                    if let Some(mut stream) = self.streams.remove(&id) {
                        stream.end();
                    }
                    self.out.line(&json!({ "stopped": { "id": id } }));
                }
                None => self.out.error("bad_request", "stop needs an id"),
            },
            other => {
                self.out.answer_error(other, id, "bad_request", &format!("unknown line {other}"))
            }
        }
        None
    }

    fn hello(&mut self, body: &Value) -> Option<i32> {
        if self.consent.is_some() {
            self.out.error("bad_request", "hello comes once");
            return Some(2);
        }
        let hello: Hello = match Hello::deserialize(body) {
            Ok(hello) => hello,
            Err(e) => {
                self.out.error("bad_request", &format!("hello: {e}"));
                return Some(2);
            }
        };
        if hello.version != VERSION {
            self.out.error("bad_request", &format!("version {} is not {VERSION}", hello.version));
            return Some(2);
        }
        let Some(key) = hex32(&hello.key) else {
            self.out.error("bad_request", "the key is not 64 hex digits");
            return Some(2);
        };
        match FramePort::connect(&hello.frames) {
            Ok(port) => self.frames = Some(Arc::new(port)),
            Err(e) => {
                self.out.error("frames_unavailable", &e);
                return Some(1);
            }
        }
        if let Some(name) = &hello.audio {
            match FramePort::connect_audio(name) {
                Ok(port) => self.audio = Some(Arc::new(port)),
                Err(e) => {
                    self.out.error("frames_unavailable", &e);
                    return Some(1);
                }
            }
        }
        self.consent = Some(Consent::new(key));
        self.out.line(&json!({ "ready": { "version": VERSION, "pid": std::process::id() } }));
        None
    }

    /// macOS's prompt for one of the helper's grants, then the permissions line. A camera's or a
    /// microphone's answer comes on a queue of AVFoundation's, so this thread reads on meanwhile.
    fn request_permission(&self, id: Option<u64>, body: &Value) {
        let media = match body.get("kind").and_then(Value::as_str) {
            Some("screen") => {
                if let Err(e) =
                    crate::permissions::request(crate::permissions::Grant::ScreenRecording)
                {
                    eprintln!("cmux-screen-sharing {MODE}: request-permission: {e}");
                }
                return permissions(&self.out);
            }
            Some("camera") => Media::Camera,
            Some("microphone") => Media::Microphone,
            _ => {
                let message = "kind must be screen, camera, microphone or location";
                return self.out.answer_error("request_permission", id, "bad_request", message);
            }
        };
        let out = self.out.clone();
        let answered = Box::new(move |_granted: bool| permissions(&out));
        if let Err(e) = crate::mac::devices::request_access(media, answered) {
            self.out.answer_error("request_permission", id, "capture_failed", &e);
        }
    }

    fn sources(&self, id: Option<u64>) {
        let listed = crate::mac::capture::displays("main").and_then(|(sizes, main, ids)| {
            let windows = crate::mac::window::list()?;
            Ok((sizes, main, ids, windows))
        });
        let (sizes, main, ids, windows) = match listed {
            Ok(listed) => listed,
            Err(e) => {
                let granted = crate::permissions::screen_recording_granted().unwrap_or(true);
                let code = if granted { "capture_failed" } else { "needs_grant" };
                return self.out.answer_error("sources", id, code, &e.to_string());
            }
        };
        let displays: Vec<Value> = ids
            .iter()
            .zip(sizes)
            .enumerate()
            .map(|(index, (display, (width, height)))| {
                json!({ "id": format!("display:{display}"), "width": width, "height": height, "main": index == main })
            })
            .collect();
        let windows: Vec<Value> = windows
            .into_iter()
            .map(|w| {
                json!({ "id": format!("window:{}", w.id), "title": w.title,
                        "width": w.size.0, "height": w.size.1 })
            })
            .collect();
        self.out
            .line(&json!({ "sources": { "id": id, "displays": displays, "windows": windows } }));
    }

    fn start(&mut self, body: &Value) {
        let id = body.get("id").and_then(Value::as_u64);
        let start = match Start::deserialize(body) {
            Ok(start) => start,
            Err(e) => {
                return self.out.answer_error("start", id, "bad_request", &format!("start: {e}"))
            }
        };
        let ask = Ask {
            kind: &start.kind,
            source: &start.source,
            grant: &start.grant,
            browser: start.browser,
            origin: &start.origin,
            not_after_ms: start.not_after_ms,
            token: &start.token,
        };
        // A location grant (src/browser_location.rs) never starts a capture.
        if !matches!(ask.kind, "display" | "window" | "camera" | "microphone") {
            return self.out.answer_error(
                "start",
                id,
                "bad_request",
                "kind must be display, window, camera or microphone",
            );
        }
        let Some(consent) = self.consent.as_mut() else {
            return self.out.answer_error(
                "start",
                id,
                "hello_required",
                "the first line must be hello",
            );
        };
        if let Err(reason) = consent.check(&ask, now_ms()) {
            eprintln!("cmux-screen-sharing {MODE}: start {} refused: {reason}", start.id);
            return self.out.answer_error("start", id, "consent_refused", reason);
        }
        if let Some(media) = Media::from_word(&start.kind) {
            return self.start_device(&start, media);
        }
        let Some(source) = Source::parse(&start.kind, &start.source) else {
            return self.out.answer_error(
                "start",
                id,
                "bad_request",
                "the source does not name a display or window of that kind",
            );
        };
        if let Err((code, message)) = self.room_for(start.id) {
            return self.out.answer_error("start", id, code, message);
        }
        let Some(frames) = self.frames.clone() else {
            return self.out.answer_error("start", id, "frames_unavailable", "no frame port");
        };
        let job = Job {
            id: start.id,
            source,
            fps: fps(start.fps),
            max_width: start.max_width,
            out: self.out.clone(),
            frames,
        };
        self.spawn(start.id, move |stop| job.run(stop));
    }

    /// A camera or microphone start whose consent verified: the device opens on its own thread
    /// (macOS may ask the person first), which answers `started` or the error.
    fn start_device(&mut self, start: &Start, media: Media) {
        let id = Some(start.id);
        let Some(which) = Which::parse(media, &start.source) else {
            return self.out.answer_error(
                "start",
                id,
                "bad_request",
                "the source does not name a device of that kind",
            );
        };
        let shape = match media {
            Media::Camera => {
                let side = |asked: Option<u32>, default: u32| {
                    asked.unwrap_or(default).clamp(2, devices::MAX_SIDE) & !1
                };
                let size = (side(start.max_width, 640), side(start.max_height, 480));
                Shape::Camera { size, fps: fps(start.fps) }
            }
            Media::Microphone => {
                let rate = start.rate.unwrap_or(devices::DEFAULT_RATE);
                let channels = start.channels.unwrap_or(1);
                if !devices::stream_ok(rate, channels) {
                    let message = format!(
                        "a microphone runs at 8000 to 192000 Hz in steps of 100, in 1 or 2 \
                         channels: not {rate} Hz in {channels}"
                    );
                    return self.out.answer_error("start", id, "bad_request", &message);
                }
                let Some(port) = self.audio.clone() else {
                    return self.out.answer_error(
                        "start",
                        id,
                        "frames_unavailable",
                        "no audio port",
                    );
                };
                Shape::Microphone { rate, channels, port }
            }
        };
        if let Err((code, message)) = self.room_for(start.id) {
            return self.out.answer_error("start", id, code, message);
        }
        let Some(frames) = self.frames.clone() else {
            return self.out.answer_error("start", id, "frames_unavailable", "no frame port");
        };
        let job = DeviceJob { id: start.id, which, shape, out: self.out.clone(), frames };
        self.spawn(start.id, move |stop| job.run(stop));
    }

    /// Whether a capture with this id may start: none running with it, and fewer than the most.
    fn room_for(&mut self, id: u64) -> Result<(), (&'static str, &'static str)> {
        self.streams.retain(|_, stream| stream.thread.as_ref().is_some_and(|t| !t.is_finished()));
        if self.streams.contains_key(&id) {
            return Err(("bad_request", "a capture with that id is running"));
        }
        if self.streams.len() >= MAX_STREAMS {
            return Err(("capture_failed", "too many captures at once"));
        }
        Ok(())
    }

    /// Runs one capture on its own thread until its stop pipe closes.
    fn spawn(&mut self, id: u64, run: impl FnOnce(&OwnedFd) + Send + 'static) {
        let (stop_read, stop_write) = match pipe() {
            Ok(ends) => ends,
            Err(e) => {
                return self.out.answer_error("start", Some(id), "capture_failed", &e.to_string())
            }
        };
        let thread = std::thread::Builder::new()
            .name(format!("browser-capture-{id}"))
            .spawn(move || run(&stop_read));
        match thread {
            Ok(thread) => {
                self.streams.insert(id, Stream { stop: Some(stop_write), thread: Some(thread) });
            }
            Err(e) => self.out.answer_error("start", Some(id), "capture_failed", &e.to_string()),
        }
    }

    fn stop_all(&mut self) {
        for (_, mut stream) in self.streams.drain() {
            stream.end();
        }
        self.location.end();
    }
}

/// A frame rate a page asked for, within [`FPS_RANGE`].
fn fps(asked: Option<u32>) -> u32 {
    asked.unwrap_or(DEFAULT_FPS).clamp(*FPS_RANGE.start(), *FPS_RANGE.end())
}

/// The permissions line: the helper's Screen Recording, Camera and Microphone access, read from
/// macOS without asking.
fn permissions(out: &Out) {
    match access_now() {
        Ok(access) => out.line(&json!({ "permissions": access })),
        Err(e) => out.error("capture_failed", &e),
    }
}

/// The permissions line's fields.
fn access_now() -> Result<Value, String> {
    let screen = crate::permissions::screen_recording_granted().map_err(|e| e.to_string())?;
    let camera = crate::mac::devices::access(Media::Camera)?.word();
    let microphone = crate::mac::devices::access(Media::Microphone)?.word();
    Ok(json!({ "screen_recording": screen, "camera": camera, "microphone": microphone }))
}

/// A close-on-exec pipe: (read, write).
fn pipe() -> std::io::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [0 as RawFd; 2];
    // SAFETY: a valid two-element out-array.
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    let [read, write] = fds;
    // SAFETY: two descriptors pipe() just made, each owned once.
    let ends = unsafe { (OwnedFd::from_raw_fd(read), OwnedFd::from_raw_fd(write)) };
    for fd in [read, write] {
        // SAFETY: our own descriptors.
        unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) };
    }
    // SAFETY: our own read end.
    unsafe { libc::fcntl(read, libc::F_SETFL, libc::O_NONBLOCK) };
    Ok(ends)
}

/// Whether the stop pipe's writer closed (or wrote).
fn stopped(stop: &OwnedFd) -> bool {
    let mut byte = [0u8; 1];
    // SAFETY: reading into a local from our own non-blocking descriptor.
    let read = unsafe { libc::read(stop.as_raw_fd(), byte.as_mut_ptr().cast(), 1) };
    read >= 0
        || !matches!(
            std::io::Error::last_os_error().kind(),
            std::io::ErrorKind::WouldBlock | std::io::ErrorKind::Interrupted
        )
}

/// One capture, on its own thread.
struct Job {
    id: u64,
    source: Source,
    fps: u32,
    max_width: Option<u32>,
    out: Arc<Out>,
    frames: Arc<FramePort>,
}

impl Job {
    fn run(self, stop: &OwnedFd) {
        let ended = match self.source {
            Source::Display(display) => self.capture(
                // `only:`: the consented display or none, never the main one in its place.
                crate::mac::capture::Capture::start_for_session(
                    &format!("only:{display}"),
                    self.fps,
                    self.max_width,
                    true,
                ),
                stop,
            ),
            Source::Window(window) => self.capture(
                crate::mac::capture::Capture::start_window(window, self.fps, self.max_width, true),
                stop,
            ),
            #[cfg(feature = "bench")]
            Source::Synthetic => self.synthetic(stop),
        };
        if let Some(reason) = ended {
            self.out.line(&json!({ "ended": { "id": self.id, "reason": reason } }));
        }
    }

    fn send(&self, surface: *mut std::ffi::c_void, info: &FrameInfo) -> Result<bool, String> {
        send_frame(&self.frames, surface, info)
    }

    /// Streams `capture` until stopped; Some(reason) when it ended by itself.
    fn capture(
        &self,
        capture: crate::Res<crate::mac::capture::Capture>,
        stop: &OwnedFd,
    ) -> Option<String> {
        let mut capture = match capture {
            Ok(capture) => capture,
            Err(e) => {
                let granted = crate::permissions::screen_recording_granted().unwrap_or(true);
                let code = if granted { "capture_failed" } else { "needs_grant" };
                self.out.answer_error("start", Some(self.id), code, &e.to_string());
                return None;
            }
        };
        let (width, height) = capture.size();
        self.out.line(&json!({ "started": { "id": self.id, "width": width, "height": height } }));
        let scale = f64::from(width) / capture.bounds().width.max(1.0);
        let content = [0.0, 0.0, f64::from(width), f64::from(height)];
        let reader = capture.frames();
        let mut damage = Vec::new();
        let mut last_times = None;
        let mut sequence = 0u64;
        let mut held = VecDeque::with_capacity(HELD_FRAMES + 1);
        loop {
            if let Err(e) = crate::fdwait::wait_readable(&[capture.fd(), stop.as_raw_fd()], None) {
                return Some(format!("the capture's wait failed: {e}"));
            }
            if stopped(stop) {
                return None;
            }
            capture.drain(&mut damage);
            if let Err(e) = capture.recover() {
                return Some(e.to_string());
            }
            if let Some(reason) = capture.window_news().ended {
                return Some(reason);
            }
            let Some((frame, times)) = reader.newest() else { continue };
            let fresh = match times {
                Some(times) => last_times != Some(times),
                None => !damage.is_empty(),
            };
            damage.clear();
            if !fresh {
                continue;
            }
            last_times = times;
            let Some(surface) = frame.io_surface() else { continue };
            sequence += 1;
            let timestamp_us =
                times.map_or_else(uptime_us, |(shown, _)| protocol_to_uptime_us(shown));
            let info = FrameInfo { stream: self.id, sequence, timestamp_us, content, scale };
            match self.send(surface, &info) {
                Ok(true) => {
                    held.push_back(frame);
                    if held.len() > HELD_FRAMES {
                        held.pop_front();
                    }
                }
                Ok(false) => {}
                Err(e) => return Some(e),
            }
        }
    }

    /// Bench builds: a generated 640x360 picture (or `max_width` wide, 16:9) whose marker counts
    /// the frames, at `fps`, until stopped. Exercises everything but ScreenCaptureKit.
    #[cfg(feature = "bench")]
    fn synthetic(&self, stop: &OwnedFd) -> Option<String> {
        let width = self.max_width.unwrap_or(640).clamp(640, 1920) & !1;
        let height = (width * 9 / 16) & !1;
        synthetic(self.id, (width, height), self.fps, &self.out, &self.frames, stop)
    }
}

/// Sends one frame: Ok(true) sent, Ok(false) dropped (the app's queue is full), Err(reason) when
/// the capture must end.
fn send_frame(
    frames: &FramePort,
    surface: *mut std::ffi::c_void,
    info: &FrameInfo,
) -> Result<bool, String> {
    match frames.send_frame(surface, info) {
        Ok(()) => Ok(true),
        Err(SendError::Full) => Ok(false),
        Err(SendError::Gone) => Err("the app's frame port is gone".into()),
        Err(SendError::Failed(e)) => Err(e),
    }
}

/// Bench builds: a generated `width` x `height` picture (the synthetic screen and camera) whose
/// marker counts the frames, at `fps`, until stopped; Some(reason) when it ended by itself.
#[cfg(feature = "bench")]
fn synthetic(
    id: u64,
    (width, height): (u32, u32),
    fps: u32,
    out: &Out,
    frames: &FramePort,
    stop: &OwnedFd,
) -> Option<String> {
    use crate::mac::synthetic::Surface;
    use crate::synthetic::{Painter, Scene};
    // Surfaces taken in turn; a busy one skips its tick, as a full queue skips a frame.
    let surfaces: crate::Res<Vec<Surface>> =
        (0..HELD_FRAMES + 2).map(|_| Surface::new(width, height)).collect();
    let mut surfaces = match surfaces {
        Ok(surfaces) => surfaces,
        Err(e) => {
            out.answer_error("start", Some(id), "capture_failed", &e.to_string());
            return None;
        }
    };
    let painter = Painter::new(Scene::Bars, width as usize, height as usize);
    out.line(&json!({ "started": { "id": id, "width": width, "height": height } }));
    let interval_ns = 1_000_000_000 / u64::from(fps.max(1));
    let content = [0.0, 0.0, f64::from(width), f64::from(height)];
    let mut sequence = 0u64;
    let mut slot = 0usize;
    // The slots of the last frames sent, never painted again while listed, as `capture` holds
    // ScreenCaptureKit's: the receiver takes its use count only after it took the message.
    let mut held = VecDeque::with_capacity(HELD_FRAMES + 1);
    loop {
        sequence += 1;
        slot = (slot + 1) % surfaces.len();
        let surface = surfaces.get_mut(slot)?;
        // Just sent, still waiting on the frame port (it reads in use while its Mach port is
        // in flight), or held by the receiver: this tick is skipped.
        if !held.contains(&slot) && !crate::mac::frame_port::in_use(surface.as_ptr()) {
            let counter = u32::try_from(sequence & 0xffff).unwrap_or(0);
            if let Err(e) = surface.paint(&painter, (width, height), counter, counter) {
                return Some(e.to_string());
            }
            let info =
                FrameInfo { stream: id, sequence, timestamp_us: uptime_us(), content, scale: 2.0 };
            match send_frame(frames, surface.as_ptr(), &info) {
                Ok(true) => {
                    held.push_back(slot);
                    if held.len() > HELD_FRAMES {
                        held.pop_front();
                    }
                }
                Ok(false) => {}
                Err(e) => return Some(e),
            }
        }
        // The frame pace: the stop pipe's wait doubles as the frame timer.
        if let Err(e) = crate::fdwait::wait_readable(&[stop.as_raw_fd()], Some(interval_ns)) {
            return Some(e.to_string());
        }
        if stopped(stop) {
            return None;
        }
    }
}

/// CLOCK_UPTIME_RAW (mach_absolute_time, the app's and Chromium's frame clock) in µs.
fn uptime_us() -> i64 {
    let mut now = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: a valid timespec to write and a valid clock id.
    unsafe { libc::clock_gettime(libc::CLOCK_UPTIME_RAW, &raw mut now) };
    now.tv_sec.saturating_mul(1_000_000).saturating_add(now.tv_nsec / 1000)
}

/// A capture time on the protocol clock (`crate::clock`, CLOCK_MONOTONIC µs) on CLOCK_UPTIME_RAW.
fn protocol_to_uptime_us(protocol_us: u64) -> i64 {
    let now_protocol = i128::from(crate::clock::now_ns() / 1000);
    let now_uptime = i128::from(uptime_us());
    let then = i128::from(protocol_us) - now_protocol + now_uptime;
    i64::try_from(then).unwrap_or(0)
}

/// The control socket's peer: the last process to use the app's end, checked at start and before
/// every line (module doc, SECURITY).
mod peer {
    use std::os::fd::RawFd;

    /// `SOL_LOCAL` and `LOCAL_PEERTOKEN` from `<sys/un.h>`.
    const SOL_LOCAL: libc::c_int = 0;
    const LOCAL_PEERTOKEN: libc::c_int = 0x006;

    /// The accepted process: its pid and pid version (audit token words 5 and 7).
    pub(super) struct Peer {
        pid: u32,
        version: u32,
    }

    fn audit_token(fd: RawFd) -> Result<[u32; 8], String> {
        let mut token = [0u32; 8];
        let mut length = size_of_val(&token) as libc::socklen_t;
        // SAFETY: the out-buffer is valid for `length` bytes.
        let result = unsafe {
            libc::getsockopt(
                fd,
                SOL_LOCAL,
                LOCAL_PEERTOKEN,
                token.as_mut_ptr().cast(),
                &raw mut length,
            )
        };
        if result != 0 || length as usize != size_of_val(&token) {
            return Err(format!(
                "the control channel is not the app's socket (LOCAL_PEERTOKEN: {})",
                std::io::Error::last_os_error()
            ));
        }
        Ok(token)
    }

    fn identity(token: &[u32; 8]) -> (u32, u32) {
        let [_, _, _, _, _, pid, _, version] = *token;
        (pid, version)
    }

    /// The peer is the parent and, for a team-signed helper, a cmux app of this helper's team.
    pub(super) fn verify(fd: RawFd) -> Result<Peer, String> {
        let token = audit_token(fd)?;
        let (pid, version) = identity(&token);
        // SAFETY: no preconditions.
        let parent = unsafe { libc::getppid() };
        if parent <= 1 || u32::try_from(parent).ok() != Some(pid) {
            return Err(format!(
                "the channel's peer (pid {pid}) is not the process that started this one"
            ));
        }
        crate::webrtc_child::check_audit_token_peer(&token)?;
        Ok(Peer { pid, version })
    }

    impl Peer {
        /// The app's end of the pair was last used by the accepted process: `LOCAL_PEERTOKEN` names
        /// the last process to send or receive on it, not the writer of the line just read, so this
        /// refuses a line another process wrote only while the app has not used its end since (a
        /// second line behind close-on-exec; module doc, SECURITY).
        pub(super) fn same(&self, fd: RawFd) -> Result<(), String> {
            let (pid, version) = identity(&audit_token(fd)?);
            if (pid, version) == (self.pid, self.version) {
                Ok(())
            } else {
                Err(format!(
                    "pid {pid}, not the app (pid {}), used the app's end of the channel last",
                    self.pid
                ))
            }
        }
    }
}
