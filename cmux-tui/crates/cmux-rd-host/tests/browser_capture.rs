//! `cmux-rd __browser-capture` (src/browser_capture.rs) driven as the cmux app drives the Screen
//! Sharing helper: this test is the app. It makes the control socket pair, checks in the frame
//! port's bootstrap name, starts the real binary on the socket, signs consent tokens with the key
//! it gave, and receives frames as Mach messages with the kernel's audit trailer, reading each
//! IOSurface back. The synthetic source (bench builds) stands in for ScreenCaptureKit, which needs
//! a Screen Recording grant no test runner holds, the synthetic location
//! (`CMUX_RD_SYNTHETIC_LOCATION=1`, bench builds) for CoreLocation, which needs a Location Services
//! grant, and the synthetic camera and microphone (`camera:synthetic`, `microphone:synthetic`,
//! bench builds) for AVFoundation's devices, which fleet Macs lack, as they lack their grants. The
//! microphone's audio arrives on a second port the test checks in, as the app does; everything else
//! is the shipping path.
//!
//! Run: `cargo test --features bench,browser-capture --test browser_capture` (macOS).

#![cfg(all(target_os = "macos", feature = "browser-capture", feature = "bench"))]

use hmac::{Hmac, Mac};
use serde_json::{json, Value};
use sha2::Sha256;
use std::ffi::{c_char, c_void, CString};
use std::io::{BufRead, BufReader, Write};
use std::os::fd::OwnedFd;
use std::os::unix::net::UnixStream;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::mpsc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const HELLO_ID: i32 = 0x636d_7800;
const FRAME_ID: i32 = 0x636d_7801;
/// `CmuxCaptureAudio`'s message id ('caud'): one 10 ms quantum of a page's microphone.
const AUDIO_ID: i32 = 0x6361_7564;
/// The audio port's queue limit: 200 ms of quanta (the app's receiver contract).
const AUDIO_QUEUE: i32 = 20;
const MACH_RCV_MSG: i32 = 0x0000_0002;
const MACH_RCV_TIMEOUT: i32 = 0x0000_0100;
/// `MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT)`: the sender's audit token in the trailer.
const MACH_RCV_TRAILER_AUDIT: i32 = 3 << 24;
const MACH_RCV_TIMED_OUT: i32 = 0x1000_4003;
const MACH_PORT_RIGHT_RECEIVE: u32 = 1;
/// `MACH_PORT_LIMITS_INFO`: the receiver's contract (src/mac/frame_port.rs) is a queue limit of 1.
const MACH_PORT_LIMITS_INFO: i32 = 1;
/// How long any one answer may take before the test fails instead of hanging.
const ANSWER: Duration = Duration::from_secs(20);

unsafe extern "C" {
    static mach_task_self_: u32;
    static bootstrap_port: u32;
    fn bootstrap_check_in(bootstrap: u32, name: *const c_char, port: *mut u32) -> i32;
    fn mach_msg(
        message: *mut c_void,
        option: i32,
        send_size: u32,
        receive_size: u32,
        receive_name: u32,
        timeout: u32,
        notify: u32,
    ) -> i32;
    fn mach_port_deallocate(task: u32, name: u32) -> i32;
    fn mach_port_mod_refs(task: u32, name: u32, right: u32, delta: i32) -> i32;
    fn mach_port_set_attributes(
        task: u32,
        name: u32,
        flavor: i32,
        info: *const i32,
        count: u32,
    ) -> i32;
}

#[link(name = "IOSurface", kind = "framework")]
unsafe extern "C" {
    fn IOSurfaceLookupFromMachPort(port: u32) -> *mut c_void;
    fn IOSurfaceGetWidth(surface: *mut c_void) -> usize;
    fn IOSurfaceGetHeight(surface: *mut c_void) -> usize;
    fn IOSurfaceLock(surface: *mut c_void, options: u32, seed: *mut u32) -> i32;
    fn IOSurfaceUnlock(surface: *mut c_void, options: u32, seed: *mut u32) -> i32;
    fn IOSurfaceGetBaseAddressOfPlane(surface: *mut c_void, plane: usize) -> *mut c_void;
    fn IOSurfaceGetBytesPerRowOfPlane(surface: *mut c_void, plane: usize) -> usize;
    fn IOSurfaceIncrementUseCount(surface: *mut c_void);
    fn IOSurfaceDecrementUseCount(surface: *mut c_void);
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFRelease(object: *const c_void);
}

/// The app's frame port (or its audio port): a receive right checked in under a fresh name,
/// destroyed on drop.
struct FramePort {
    port: u32,
    name: String,
}

impl FramePort {
    fn check_in() -> Self {
        Self::check_in_with(1)
    }

    /// A port whose queue holds at most `limit` messages.
    fn check_in_with(limit: i32) -> Self {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let name = format!(
            "com.cmuxterm.test.browser-capture.{}.{nanos:x}.{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        );
        let text = CString::new(name.clone()).unwrap();
        let mut port = 0u32;
        // SAFETY: the process's bootstrap port, a NUL-terminated name, a valid out-pointer.
        let result = unsafe { bootstrap_check_in(bootstrap_port, text.as_ptr(), &raw mut port) };
        assert_eq!(result, 0, "bootstrap_check_in {name}");
        // SAFETY: our own receive right; one mach_port_limits_t (its queue limit).
        let result = unsafe {
            mach_port_set_attributes(
                mach_task_self_,
                port,
                MACH_PORT_LIMITS_INFO,
                &raw const limit,
                1,
            )
        };
        assert_eq!(result, 0, "queue limit {limit}");
        Self { port, name }
    }

    /// The next message within `timeout`: (id, sender pid, sender pid version, the bytes up to
    /// the trailer).
    fn receive(&self, timeout: Duration) -> Option<Received> {
        #[repr(C, align(8))]
        struct Buffer([u8; 8192]);
        let mut buffer = Buffer([0; 8192]);
        // SAFETY: a receive into our own buffer of the size given, from our own receive right.
        let result = unsafe {
            mach_msg(
                buffer.0.as_mut_ptr().cast(),
                MACH_RCV_MSG | MACH_RCV_TIMEOUT | MACH_RCV_TRAILER_AUDIT,
                0,
                buffer.0.len() as u32,
                self.port,
                timeout.as_millis() as u32,
                0,
            )
        };
        if result == MACH_RCV_TIMED_OUT {
            return None;
        }
        assert_eq!(result, 0, "mach_msg receive returned {result:#x}");
        let bytes = buffer.0;
        let word = |at: usize| u32::from_le_bytes(bytes[at..at + 4].try_into().unwrap());
        let size = word(4) as usize;
        let id = word(20) as i32;
        // mach_msg_audit_trailer_t after the message: type, size, seqno, sender[2], audit[8].
        let trailer = size.div_ceil(4) * 4;
        let audit: Vec<u32> = (0..8).map(|i| word(trailer + 20 + 4 * i)).collect();
        Some(Received { id, pid: audit[5], pid_version: audit[7], body: bytes[..size].to_vec() })
    }
}

impl Drop for FramePort {
    fn drop(&mut self) {
        // SAFETY: our own receive right, destroyed once.
        unsafe { mach_port_mod_refs(mach_task_self_, self.port, MACH_PORT_RIGHT_RECEIVE, -1) };
    }
}

struct Received {
    id: i32,
    pid: u32,
    pid_version: u32,
    body: Vec<u8>,
}

/// One received frame message, its surface read back.
#[derive(Debug)]
struct Frame {
    stream: u64,
    sequence: u64,
    size: (usize, usize),
    /// The marker counter the synthetic source painted (bits of cells 0..15), when the guard reads.
    marker: Option<u32>,
}

impl Received {
    fn frame(&self) -> Frame {
        assert_eq!(self.id, FRAME_ID, "a frame message");
        assert_eq!(self.body.len(), 104, "CmuxCaptureFrame is 104 bytes");
        let bits = u32::from_le_bytes(self.body[0..4].try_into().unwrap());
        assert_ne!(bits & 0x8000_0000, 0, "complex: it carries the surface's port");
        let u64_at = |at: usize| u64::from_le_bytes(self.body[at..at + 8].try_into().unwrap());
        let port = u32::from_le_bytes(self.body[28..32].try_into().unwrap());
        // SAFETY: the send right this message moved to us; the surface lookup takes its own
        // reference, then the right is released.
        let surface = unsafe { IOSurfaceLookupFromMachPort(port) };
        // SAFETY: our own send right, released once.
        unsafe { mach_port_deallocate(mach_task_self_, port) };
        assert!(!surface.is_null(), "the port names an IOSurface");
        // SAFETY: a live surface we hold a reference to: in use while read (the receiver's
        // contract), locked read-only around the reads.
        let (size, marker) = unsafe {
            IOSurfaceIncrementUseCount(surface);
            let size = (IOSurfaceGetWidth(surface), IOSurfaceGetHeight(surface));
            IOSurfaceLock(surface, 1, std::ptr::null_mut());
            let base = IOSurfaceGetBaseAddressOfPlane(surface, 0).cast::<u8>();
            let stride = IOSurfaceGetBytesPerRowOfPlane(surface, 0);
            let luma = |x: usize, y: usize| *base.add(y * stride + x);
            let cell = |i: usize| luma(i * 32 + 16, 16) > 125;
            let guard = cell(16) && !cell(17) && cell(18) && !cell(19);
            let marker =
                guard.then(|| (0..16).filter(|&i| cell(i)).map(|i| 1u32 << i).sum::<u32>());
            IOSurfaceUnlock(surface, 1, std::ptr::null_mut());
            IOSurfaceDecrementUseCount(surface);
            CFRelease(surface);
            (size, marker)
        };
        Frame { stream: u64_at(40), sequence: u64_at(48), size, marker }
    }

    fn quantum(&self) -> Quantum {
        assert_eq!(self.id, AUDIO_ID, "an audio message");
        let bits = u32::from_le_bytes(self.body[0..4].try_into().unwrap());
        assert_eq!(bits & 0x8000_0000, 0, "not complex: the samples are inline");
        let u32_at = |at: usize| u32::from_le_bytes(self.body[at..at + 4].try_into().unwrap());
        let u64_at = |at: usize| u64::from_le_bytes(self.body[at..at + 8].try_into().unwrap());
        let (frames, channels) = (u32_at(40), u32_at(44));
        assert_eq!(u32_at(52), 0, "reserved");
        let samples: Vec<f32> = self.body[64..]
            .chunks_exact(4)
            .map(|bytes| f32::from_le_bytes(bytes.try_into().unwrap()))
            .collect();
        assert_eq!(samples.len(), (frames * channels) as usize, "frames x channels samples");
        Quantum {
            stream: u64_at(24),
            sequence: u64_at(32),
            frames,
            channels,
            rate: u32_at(48),
            timestamp_us: u64_at(56) as i64,
            samples,
        }
    }
}

/// One received audio message (`CmuxCaptureAudio`, src/mac/frame_port.rs): a 24-byte header, then
/// stream, sequence, frames, channels, rate, reserved and timestamp_us, then the samples.
#[derive(Debug)]
struct Quantum {
    stream: u64,
    sequence: u64,
    frames: u32,
    channels: u32,
    rate: u32,
    timestamp_us: i64,
    samples: Vec<f32>,
}

/// The worker as the app runs it, and the app's ends of both channels.
struct App {
    child: Child,
    lines: BufReader<UnixStream>,
    control: UnixStream,
    frames: FramePort,
    /// The audio port, when the app named one in hello (its pages' microphones).
    audio: Option<FramePort>,
    key: [u8; 32],
}

fn worker() -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_cmux-rd"));
    command.arg("__browser-capture");
    command
}

impl App {
    /// Starts the worker on a fresh socket pair (as `SignedHelperLaunch` does, without the
    /// disclaim: the responsible process is a test's concern on the capture Mac, not here).
    fn start() -> Self {
        Self::start_with(worker())
    }

    fn start_with(mut command: Command) -> Self {
        let (control, theirs) = UnixStream::pair().unwrap();
        let theirs_out = theirs.try_clone().unwrap();
        control.set_read_timeout(Some(ANSWER)).unwrap();
        let child = command
            .stdin(Stdio::from(OwnedFd::from(theirs)))
            .stdout(Stdio::from(OwnedFd::from(theirs_out)))
            .stderr(Stdio::inherit())
            .spawn()
            .unwrap();
        let lines = BufReader::new(control.try_clone().unwrap());
        let key: [u8; 32] = std::array::from_fn(|i| (i as u8).wrapping_mul(37).wrapping_add(11));
        Self { child, lines, control, frames: FramePort::check_in(), audio: None, key }
    }

    /// The app checks in an audio port too, and names it in hello.
    fn with_audio(mut self) -> Self {
        self.audio = Some(FramePort::check_in_with(AUDIO_QUEUE));
        self
    }

    fn send(&mut self, line: &Value) {
        let mut text = line.to_string();
        text.push('\n');
        self.control.write_all(text.as_bytes()).unwrap();
    }

    fn line(&mut self) -> Value {
        let mut text = String::new();
        let read = self.lines.read_line(&mut text).expect("a line within the answer time");
        assert!(read > 0, "the worker closed the channel");
        serde_json::from_str(&text).unwrap_or_else(|e| panic!("not JSON ({e}): {text:?}"))
    }

    /// The next line that is not about another capture (`ended` of an earlier one).
    fn answer(&mut self) -> Value {
        loop {
            let line = self.line();
            if line.get("ended").is_none() {
                return line;
            }
        }
    }

    fn hello(&mut self) -> u32 {
        let key = hex(&self.key);
        let name = self.frames.name.clone();
        let mut hello = json!({ "version": 1, "key": key, "frames": name });
        if let Some(audio) = &self.audio {
            hello["audio"] = json!(audio.name);
        }
        self.send(&json!({ "hello": hello }));
        let ready = self.answer();
        let pid = ready["ready"]["pid"].as_u64().unwrap_or_else(|| panic!("ready: {ready}")) as u32;
        assert_eq!(pid, self.child.id(), "ready names the worker");
        let hello = self.frames.receive(ANSWER).expect("the frame port's hello");
        assert_eq!(hello.id, HELLO_ID);
        assert_eq!(hello.pid, pid, "the kernel's audit trailer names the worker");
        // The audio port's first message is the same hello, so the app pins each port's sender.
        if let Some(audio) = &self.audio {
            let hello = audio.receive(ANSWER).expect("the audio port's hello");
            assert_eq!((hello.id, hello.pid), (HELLO_ID, pid), "the audio port's hello");
        }
        pid
    }

    /// Exit status within the answer time (never waits forever).
    fn exit_code(self) -> Option<i32> {
        self.exit().0
    }

    /// Waits for the worker to exit, then hands back its lines: nothing reads this end meanwhile,
    /// so this process is not the end's last user while the worker reads.
    fn exit(self) -> (Option<i32>, BufReader<UnixStream>) {
        let App { mut child, lines, .. } = self;
        let (tx, rx) = mpsc::channel();
        std::thread::spawn(move || {
            let _ = tx.send(child.wait());
        });
        match rx.recv_timeout(ANSWER) {
            Ok(status) => (status.ok().and_then(|status| status.code()), lines),
            Err(_) => panic!("the worker did not exit"),
        }
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_millis() as u64
}

/// A grant id: 32 lowercase hex digits, fresh per call.
fn grant() -> String {
    static NEXT: AtomicU32 = AtomicU32::new(1);
    format!(
        "{:032x}",
        (u128::from(std::process::id()) << 64) | u128::from(NEXT.fetch_add(1, Ordering::Relaxed))
    )
}

/// What the app signs for one start, and the start line itself.
#[derive(Clone)]
struct Ask {
    id: u64,
    kind: &'static str,
    source: &'static str,
    grant: String,
    browser: i64,
    origin: &'static str,
    not_after_ms: u64,
}

impl Ask {
    fn synthetic(id: u64) -> Self {
        Self {
            id,
            kind: "display",
            source: "synthetic",
            grant: grant(),
            browser: 7,
            origin: "https://example.com",
            not_after_ms: now_ms() + 60_000,
        }
    }

    fn token(&self, key: &[u8; 32]) -> String {
        let message = format!(
            "cmux-capture-v1\n{}\n{}\n{}\n{}\n{}\n{}",
            self.kind, self.source, self.grant, self.browser, self.origin, self.not_after_ms
        );
        let mut mac = Hmac::<Sha256>::new_from_slice(key).unwrap();
        mac.update(message.as_bytes());
        hex(&mac.finalize().into_bytes())
    }

    fn line(&self, token: &str) -> Value {
        json!({ "start": {
            "id": self.id, "kind": self.kind, "source": self.source, "grant": self.grant,
            "browser": self.browser, "origin": self.origin, "not_after_ms": self.not_after_ms,
            "token": token, "fps": 30, "max_width": 640,
        } })
    }
}

fn error_code(line: &Value) -> &str {
    line["error"]["code"].as_str().unwrap_or_else(|| panic!("an error line: {line}"))
}

#[test]
fn browser_capture_refuses_a_peer_that_is_not_the_process_that_started_it() {
    // The socket's other end is this test, but the worker's parent is a shell in between: the
    // descriptor reached a process that is not the app.
    let mut shell = Command::new("/bin/sh");
    shell
        .arg("-c")
        .arg("\"$0\" __browser-capture; status=$?; exit $status")
        .arg(env!("CARGO_BIN_EXE_cmux-rd"));
    let mut app = App::start_with(shell);
    let line = app.line();
    assert_eq!(error_code(&line), "peer_refused", "{line}");
    assert_eq!(app.exit_code(), Some(3));
}

#[test]
fn browser_capture_answers_nothing_before_hello() {
    let mut app = App::start();
    app.send(&json!({ "sources": { "id": 1 } }));
    let line = app.answer();
    assert_eq!(error_code(&line), "hello_required", "{line}");
    assert_eq!(line["error"]["of"], "sources", "{line}");
    assert_eq!(app.exit_code(), Some(2));
}

/// `LOCAL_PEERTOKEN` names the last process to use the app's end of the pair, not the one that
/// made it: a line another process wrote there (one that got hold of the descriptor) is refused
/// and the worker ends, after a start-up check the app passed.
#[test]
fn browser_capture_refuses_a_line_another_process_wrote() {
    let mut app = App::start();
    app.hello();
    let theirs = app.control.try_clone().unwrap();
    let wrote = Command::new("/bin/sh")
        .arg("-c")
        .arg("printf '%s\\n' \"$0\"")
        .arg(json!({ "permissions": {} }).to_string())
        .stdout(Stdio::from(OwnedFd::from(theirs)))
        .status()
        .unwrap();
    assert!(wrote.success());
    let (code, mut lines) = app.exit();
    let mut text = String::new();
    lines.read_line(&mut text).unwrap();
    let line: Value = serde_json::from_str(&text).unwrap_or_else(|e| panic!("{e}: {text:?}"));
    assert_eq!(error_code(&line), "peer_refused", "{line}");
    assert_eq!(code, Some(3));
}

/// The app numbers `sources` and `start` with two counters of its own, so the same id can be a
/// listing and a capture at once: an error says which request it answers, and the app never
/// reads a failed listing as the end of capture 1, nor a refused capture as listing 1's answer.
#[test]
fn browser_capture_errors_name_the_request_they_answer() {
    let mut app = App::start();
    app.hello();
    let refused = Ask::synthetic(1);
    app.send(&refused.line("not-a-token"));
    let line = app.answer();
    assert_eq!(
        (error_code(&line), &line["error"]["id"], &line["error"]["of"]),
        ("consent_refused", &json!(1), &json!("start")),
        "{line}"
    );
    app.send(&json!({ "request_permission": { "id": 1, "kind": "contacts" } }));
    let line = app.answer();
    assert_eq!(
        (error_code(&line), &line["error"]["id"], &line["error"]["of"]),
        ("bad_request", &json!(1), &json!("request_permission")),
        "{line}"
    );
    app.send(&json!({ "nonsense": { "id": 1 } }));
    let line = app.answer();
    assert_eq!(
        (error_code(&line), &line["error"]["of"]),
        ("bad_request", &json!("nonsense")),
        "{line}"
    );
    // A line with no id answers no request: no `of` either.
    app.send(&json!({ "stop": {} }));
    let line = app.answer();
    assert_eq!(error_code(&line), "bad_request", "{line}");
    assert!(line["error"].get("id").is_none() && line["error"].get("of").is_none(), "{line}");
}

#[test]
fn browser_capture_starts_only_with_the_apps_consent_for_that_capture() {
    let mut app = App::start();
    app.hello();
    let key = app.key;

    // No valid token: made with another key, or not hex at all.
    let ask = Ask::synthetic(1);
    let forged = ask.token(&[9u8; 32]);
    app.send(&ask.line(&forged));
    assert_eq!(error_code(&app.answer()), "consent_refused");
    app.send(&ask.line("not-a-token"));
    assert_eq!(error_code(&app.answer()), "consent_refused");

    // A token for another page: signed for one origin, sent with another.
    let mut other = Ask::synthetic(2);
    let token = other.token(&key);
    other.origin = "https://evil.example";
    app.send(&other.line(&token));
    assert_eq!(error_code(&app.answer()), "consent_refused");

    // A token for another source: signed for the synthetic display, sent for a window.
    let mut window = Ask::synthetic(3);
    let token = window.token(&key);
    window.kind = "window";
    window.source = "window:1";
    app.send(&window.line(&token));
    assert_eq!(error_code(&app.answer()), "consent_refused");

    // Expired, and one that claims to live too long.
    let mut expired = Ask::synthetic(4);
    expired.not_after_ms = now_ms() - 1;
    app.send(&expired.line(&expired.token(&key)));
    assert_eq!(error_code(&app.answer()), "consent_refused");
    let mut forever = Ask::synthetic(5);
    forever.not_after_ms = now_ms() + 61_000;
    app.send(&forever.line(&forever.token(&key)));
    assert_eq!(error_code(&app.answer()), "consent_refused");

    // The app's own token for this capture starts it, once.
    let ask = Ask::synthetic(6);
    let token = ask.token(&key);
    app.send(&ask.line(&token));
    let started = app.answer();
    assert_eq!(started["started"]["id"], 6, "{started}");
    let replay = Ask { id: 7, ..ask };
    app.send(&replay.line(&token));
    assert_eq!(error_code(&app.answer()), "consent_refused", "a grant starts one capture");
}

#[test]
fn browser_capture_sends_each_frame_as_a_surface_from_the_worker_and_stops_on_stop() {
    let mut app = App::start();
    let pid = app.hello();
    let ask = Ask::synthetic(11);
    let token = ask.token(&app.key);
    app.send(&ask.line(&token));
    let started = app.answer();
    let size = (
        started["started"]["width"].as_u64().unwrap() as usize,
        started["started"]["height"].as_u64().unwrap() as usize,
    );
    assert_eq!(size, (640, 360), "{started}");

    let mut last = 0;
    let mut version = None;
    // More frames than the worker's ring has surfaces (5): a surface the app let go is painted
    // again, with that later frame's picture.
    for _ in 0..12 {
        let message = app.frames.receive(ANSWER).expect("a frame");
        assert_eq!(message.pid, pid, "every frame's audit trailer names the worker");
        assert_eq!(*version.get_or_insert(message.pid_version), message.pid_version);
        let frame = message.frame();
        assert_eq!(frame.stream, 11);
        assert!(frame.sequence > last, "frames arrive in order: {frame:?} after {last}");
        last = frame.sequence;
        assert_eq!(frame.size, size, "the surface is the started size");
        assert_eq!(
            frame.marker,
            Some((frame.sequence & 0xffff) as u32),
            "the surface holds that frame's picture"
        );
    }

    app.send(&json!({ "stop": { "id": 11 } }));
    assert_eq!(app.answer()["stopped"]["id"], 11);
    // Frames sent before the stop may still be queued; after them, nothing more comes.
    while app.frames.receive(Duration::ZERO).is_some() {}
    assert!(app.frames.receive(Duration::from_millis(500)).is_none(), "no frame after stop");
}

/// A frame waiting on the frame port is not painted over until the app takes it: the app, busy
/// for three turns of the worker's ring (5 surfaces at 30 fps), still reads each frame's own
/// picture.
#[test]
fn browser_capture_never_paints_over_a_frame_still_on_its_way() {
    let mut app = App::start();
    app.hello();
    let ask = Ask::synthetic(31);
    let token = ask.token(&app.key);
    app.send(&ask.line(&token));
    assert!(app.answer()["started"].is_object());
    // The app is busy: the first frame waits on the port, and every later one finds it full.
    std::thread::sleep(Duration::from_millis(500));
    for _ in 0..3 {
        let frame = app.frames.receive(ANSWER).expect("a frame").frame();
        assert_eq!(
            frame.marker,
            Some((frame.sequence & 0xffff) as u32),
            "frame {}'s surface holds its own picture",
            frame.sequence
        );
    }
}

#[test]
fn browser_capture_ends_with_the_apps_channel() {
    let mut app = App::start();
    app.hello();
    let ask = Ask::synthetic(21);
    let token = ask.token(&app.key);
    app.send(&ask.line(&token));
    assert!(app.answer()["started"].is_object());
    assert!(app.frames.receive(ANSWER).is_some(), "streaming");
    // The app ends: both of its ends of the control socket close.
    app.control.shutdown(std::net::Shutdown::Both).unwrap();
    assert_eq!(app.exit_code(), Some(0));
}

/// The worker with the synthetic location (bench builds) in place of CoreLocation.
fn located() -> App {
    let mut command = worker();
    command.env("CMUX_RD_SYNTHETIC_LOCATION", "1");
    App::start_with(command)
}

impl Ask {
    /// A page's location session: kind and source `location`, the person's Allow in one tab
    /// (`browser`) of `https://maps.example`.
    fn location(id: u64, browser: i64) -> Self {
        Self::location_at(id, browser, "https://maps.example")
    }

    /// The same for a page of `origin`.
    fn location_at(id: u64, browser: i64, origin: &'static str) -> Self {
        Self {
            id,
            kind: "location",
            source: "location",
            grant: grant(),
            browser,
            origin,
            not_after_ms: now_ms() + 60_000,
        }
    }

    fn open_line(&self, token: &str) -> Value {
        json!({ "location_open": {
            "id": self.id, "grant": self.grant, "browser": self.browser, "origin": self.origin,
            "not_after_ms": self.not_after_ms, "token": token,
        } })
    }
}

/// Opens `https://maps.example`'s session for the person's Allow in `browser`, with the app's own
/// token; the worker's answer.
fn open_location(app: &mut App, id: u64, browser: i64) -> Value {
    open_location_at(app, id, browser, "https://maps.example")
}

/// The same for `origin`.
fn open_location_at(app: &mut App, id: u64, browser: i64, origin: &'static str) -> Value {
    let ask = Ask::location_at(id, browser, origin);
    let token = ask.token(&app.key);
    app.send(&ask.open_line(&token));
    app.answer()
}

fn close_location(app: &mut App, origin: &str) {
    app.send(&json!({ "location_close": { "origin": origin } }));
}

fn refused(line: &Value) -> u64 {
    line["location_refused"]["id"].as_u64().unwrap_or_else(|| panic!("a refusal: {line}"))
}

fn watch(app: &mut App, high_accuracy: bool) -> Value {
    app.send(&json!({ "location_watch": { "high_accuracy": high_accuracy } }));
    app.answer()
}

#[test]
fn browser_location_opens_only_with_the_apps_consent_for_that_page() {
    let mut app = located();
    app.hello();
    let key = app.key;

    // A token made with another key.
    let ask = Ask::location(1, 7);
    app.send(&ask.open_line(&ask.token(&[9u8; 32])));
    assert_eq!(refused(&app.answer()), 1);

    // A screen capture's token: signed for the synthetic display, sent as location.
    let screen = Ask::synthetic(2);
    let token = screen.token(&key);
    let as_location = Ask { kind: "location", source: "location", ..screen };
    app.send(&as_location.open_line(&token));
    assert_eq!(refused(&app.answer()), 2);

    // A token for another page (origin) and for another tab (browser).
    let mut other = Ask::location(3, 7);
    let token = other.token(&key);
    other.origin = "https://evil.example";
    app.send(&other.open_line(&token));
    assert_eq!(refused(&app.answer()), 3);
    let mut tab = Ask::location(4, 7);
    let token = tab.token(&key);
    tab.browser = 8;
    app.send(&tab.open_line(&token));
    let refusal = app.answer();
    assert_eq!(refused(&refusal), 4);
    // The refusal names the tab the open was for: the app tells that page, not another one waiting.
    assert_eq!(refusal["location_refused"]["browser"], 8, "{refusal}");

    // Expired.
    let mut expired = Ask::location(5, 7);
    expired.not_after_ms = now_ms() - 1;
    app.send(&expired.open_line(&expired.token(&key)));
    assert_eq!(refused(&app.answer()), 5);

    // A location token never starts a screen capture.
    let location = Ask::location(6, 7);
    app.send(&location.line(&location.token(&key)));
    assert_eq!(error_code(&app.answer()), "bad_request");

    // The app's own token for this page opens it, once; the answer is the helper's status.
    let ask = Ask::location(7, 7);
    let token = ask.token(&key);
    app.send(&ask.open_line(&token));
    let status = app.answer();
    assert_eq!(status["location"], json!({ "status": 2, "services": true }), "{status}");
    let replay = Ask { id: 8, ..ask };
    app.send(&replay.open_line(&token));
    assert_eq!(refused(&app.answer()), 8, "a grant opens one session");
}

#[test]
fn browser_location_reaches_pages_only_while_one_the_person_allowed_is_open() {
    let mut app = located();
    app.hello();

    // No page holds a grant: Chromium's watch gets a denial, and macOS's prompt is not shown.
    assert_eq!(watch(&mut app, true)["location_error"]["code"], 1);
    app.send(&json!({ "request_permission": { "kind": "location" } }));
    assert!(app.answer()["location_refused"].is_object(), "no prompt without a page's grant");

    // The person allowed two sites.
    assert_eq!(open_location(&mut app, 1, 7)["location"]["status"], 2);
    assert_eq!(open_location_at(&mut app, 2, 8, "https://news.example")["location"]["status"], 2);
    let fix = watch(&mut app, true);
    assert_eq!(fix["position"]["latitude"], 59.3293, "{fix}");
    assert_eq!(fix["position"]["accuracy"], 5.0, "a high-accuracy watch: {fix}");
    assert_eq!(watch(&mut app, false)["position"]["accuracy"], 100.0);

    // One site's session ends: the other still gets positions. The last ends: denial again.
    close_location(&mut app, "https://maps.example");
    assert!(watch(&mut app, false)["position"].is_object(), "news.example still holds its grant");
    close_location(&mut app, "https://news.example");
    assert_eq!(watch(&mut app, false)["location_error"]["code"], 1);

    // A session open when the app's channel ends: the worker ends cleanly.
    assert_eq!(open_location(&mut app, 3, 9)["location"]["status"], 2);
    app.control.shutdown(std::net::Shutdown::Both).unwrap();
    assert_eq!(app.exit_code(), Some(0));
}

impl Ask {
    /// A page's camera: kind `camera`, source `camera:<Chromium's device id>`.
    fn camera(id: u64, source: &'static str) -> Self {
        Self {
            id,
            kind: "camera",
            source,
            grant: grant(),
            browser: 7,
            origin: "https://meet.example",
            not_after_ms: now_ms() + 60_000,
        }
    }

    /// A page's microphone: kind `microphone`, source `microphone:<CoreAudio UID or default>`.
    fn microphone(id: u64, source: &'static str) -> Self {
        Self { kind: "microphone", ..Self::camera(id, source) }
    }

    /// A camera start: the page asked for at most 640x480 at 30 fps.
    fn camera_line(&self, token: &str) -> Value {
        json!({ "start": {
            "id": self.id, "kind": self.kind, "source": self.source, "grant": self.grant,
            "browser": self.browser, "origin": self.origin, "not_after_ms": self.not_after_ms,
            "token": token, "fps": 30, "max_width": 640, "max_height": 480,
        } })
    }

    /// A microphone start: 48 kHz with `channels` channels.
    fn microphone_line(&self, token: &str, channels: u32) -> Value {
        self.microphone_line_at(token, 48_000, channels)
    }

    /// A microphone start at `rate` Hz: the device's rate, which the page's stream runs at.
    fn microphone_line_at(&self, token: &str, rate: u32, channels: u32) -> Value {
        json!({ "start": {
            "id": self.id, "kind": self.kind, "source": self.source, "grant": self.grant,
            "browser": self.browser, "origin": self.origin, "not_after_ms": self.not_after_ms,
            "token": token, "rate": rate, "channels": channels,
        } })
    }
}

/// The worker as the app runs it for pages' cameras and microphones: hello names an audio port.
fn with_devices() -> App {
    App::start().with_audio()
}

/// The synthetic microphone's ramp starts each quantum at its sequence (mod 4096) / 4096.
fn first_sample(sequence: u64) -> f32 {
    (sequence % 4096) as f32 / 4096.0
}

#[test]
fn browser_camera_and_microphone_start_only_with_the_apps_consent_for_that_device() {
    let mut app = with_devices();
    app.hello();
    let key = app.key;

    // No token at all, one that is not a token, and one made with another key.
    let ask = Ask::camera(1, "camera:synthetic");
    let mut tokenless = ask.camera_line("");
    tokenless["start"].as_object_mut().unwrap().remove("token");
    app.send(&tokenless);
    assert_eq!(error_code(&app.answer()), "bad_request");
    app.send(&ask.camera_line("not-a-token"));
    assert_eq!(error_code(&app.answer()), "consent_refused");
    app.send(&ask.camera_line(&ask.token(&[9u8; 32])));
    assert_eq!(error_code(&app.answer()), "consent_refused");

    // A screen's, a location's or the other device's token never starts a camera or a microphone.
    let screen = Ask::synthetic(2);
    let token = screen.token(&key);
    let as_camera = Ask { kind: "camera", source: "camera:synthetic", ..screen.clone() };
    app.send(&as_camera.camera_line(&token));
    assert_eq!(error_code(&app.answer()), "consent_refused", "a screen token starts no camera");
    let as_microphone = Ask { kind: "microphone", source: "microphone:synthetic", ..screen };
    app.send(&as_microphone.microphone_line(&token, 1));
    assert_eq!(error_code(&app.answer()), "consent_refused", "a screen token starts no microphone");
    let location = Ask::location(3, 7);
    let token = location.token(&key);
    let as_camera = Ask { kind: "camera", source: "camera:synthetic", ..location };
    app.send(&as_camera.camera_line(&token));
    assert_eq!(error_code(&app.answer()), "consent_refused", "a location token starts no camera");
    let microphone = Ask::microphone(4, "microphone:synthetic");
    let token = microphone.token(&key);
    let as_camera = Ask { kind: "camera", source: "camera:synthetic", ..microphone };
    app.send(&as_camera.camera_line(&token));
    assert_eq!(error_code(&app.answer()), "consent_refused", "a microphone token starts no camera");

    // And the reverse: a camera's token starts no screen capture, location session or microphone.
    let camera = Ask::camera(5, "camera:synthetic");
    let token = camera.token(&key);
    let as_screen = Ask { kind: "display", source: "synthetic", ..camera.clone() };
    app.send(&as_screen.line(&token));
    assert_eq!(error_code(&app.answer()), "consent_refused", "a camera token starts no screen");
    app.send(&camera.open_line(&token));
    assert_eq!(refused(&app.answer()), 5, "a camera token opens no location session");
    let as_microphone =
        Ask { kind: "microphone", source: "microphone:synthetic", ..camera.clone() };
    app.send(&as_microphone.microphone_line(&token, 1));
    assert_eq!(error_code(&app.answer()), "consent_refused", "a camera token starts no microphone");

    // The app's own token for this camera starts it, once.
    app.send(&camera.camera_line(&token));
    let started = app.answer();
    assert_eq!(started["started"]["id"], 5, "{started}");
    let replay = Ask { id: 6, ..camera };
    app.send(&replay.camera_line(&token));
    assert_eq!(error_code(&app.answer()), "consent_refused", "a grant starts one camera");

    // The same for a microphone.
    let microphone = Ask::microphone(7, "microphone:synthetic");
    let token = microphone.token(&key);
    app.send(&microphone.microphone_line(&token, 1));
    let started = app.answer();
    assert_eq!(started["started"], json!({ "id": 7, "rate": 48_000, "channels": 1 }), "{started}");
    let replay = Ask { id: 8, ..microphone };
    app.send(&replay.microphone_line(&token, 1));
    assert_eq!(error_code(&app.answer()), "consent_refused", "a grant starts one microphone");
}

#[test]
fn browser_camera_sends_each_frame_as_a_surface_from_the_worker_and_stops_on_stop() {
    let mut app = with_devices();
    let pid = app.hello();
    let ask = Ask::camera(41, "camera:synthetic");
    app.send(&ask.camera_line(&ask.token(&app.key)));
    let started = app.answer();
    assert_eq!(started["started"], json!({ "id": 41, "width": 640, "height": 480 }), "{started}");

    let mut last = 0;
    // More frames than the worker's ring has surfaces: reused surfaces carry their own frame.
    for _ in 0..12 {
        let message = app.frames.receive(ANSWER).expect("a camera frame");
        assert_eq!(message.pid, pid, "every frame's audit trailer names the worker");
        let frame = message.frame();
        assert_eq!(frame.stream, 41);
        assert!(frame.sequence > last, "frames arrive in order: {frame:?} after {last}");
        last = frame.sequence;
        assert_eq!(frame.size, (640, 480), "at most the size the page asked for");
        assert_eq!(
            frame.marker,
            Some((frame.sequence & 0xffff) as u32),
            "the surface holds that frame's picture"
        );
    }

    app.send(&json!({ "stop": { "id": 41 } }));
    assert_eq!(app.answer()["stopped"]["id"], 41);
    while app.frames.receive(Duration::ZERO).is_some() {}
    assert!(app.frames.receive(Duration::from_millis(500)).is_none(), "no frame after stop");
}

/// At exactly the rate and channels the start asked (the device's rate: 48 kHz mostly, 44.1 kHz
/// on some, 22.05 or 11.025 kHz on a few), never another. A quantum is Chromium's own 10 ms input
/// buffer, `rate / 100` frames, which lasts a little under 10 ms at a rate that is not a multiple
/// of 100 Hz.
#[test]
fn browser_microphone_sends_each_10_ms_quantum_on_the_audio_port_in_sequence() {
    for (rate, channels) in [(48_000u32, 1u32), (48_000, 2), (44_100, 2), (22_050, 1), (11_025, 2)]
    {
        let mut app = with_devices();
        let pid = app.hello();
        let ask = Ask::microphone(51, "microphone:synthetic");
        app.send(&ask.microphone_line_at(&ask.token(&app.key), rate, channels));
        let started = app.answer();
        assert_eq!(
            started["started"],
            json!({ "id": 51, "rate": rate, "channels": channels }),
            "{started}"
        );
        let audio = app.audio.as_ref().unwrap();
        let mut last: Option<(u64, i64)> = None;
        for _ in 0..30 {
            let message = audio.receive(ANSWER).expect("a quantum");
            assert_eq!(message.pid, pid, "every quantum's audit trailer names the worker");
            let quantum = message.quantum();
            assert_eq!(
                (quantum.stream, quantum.frames, quantum.channels, quantum.rate),
                (51, rate / 100, channels, rate),
                "one 10 ms quantum of the started stream"
            );
            assert!(quantum.timestamp_us > 0, "a capture time");
            assert_eq!(
                quantum.samples[0],
                first_sample(quantum.sequence),
                "quantum {}'s own samples",
                quantum.sequence
            );
            for frame in quantum.samples.chunks_exact(channels as usize) {
                assert!(frame.iter().all(|&sample| sample == frame[0]), "channels match");
            }
            assert!(quantum.samples.last() > quantum.samples.first(), "a ramp");
            if let Some((sequence, timestamp_us)) = last {
                assert!(quantum.sequence > sequence, "quanta arrive in order");
                let quantum_us = i64::from(rate / 100) * 1_000_000 / i64::from(rate);
                assert_eq!(
                    quantum.timestamp_us - timestamp_us,
                    quantum_us * (quantum.sequence - sequence) as i64,
                    "each quantum starts one quantum's time after the one before it ({rate} Hz)"
                );
            }
            last = Some((quantum.sequence, quantum.timestamp_us));
        }

        app.send(&json!({ "stop": { "id": 51 } }));
        assert_eq!(app.answer()["stopped"]["id"], 51);
        let audio = app.audio.as_ref().unwrap();
        while audio.receive(Duration::ZERO).is_some() {}
        assert!(audio.receive(Duration::from_millis(500)).is_none(), "no quantum after stop");
    }
}

/// The worker never waits on the app's audio port: while its queue is full (the app busy for
/// 500 ms, the queue 200 ms long), each quantum is dropped and counted, and the next one taken
/// shows the gap, which the app fills with silence.
#[test]
fn browser_microphone_drops_quanta_while_the_apps_queue_is_full() {
    let mut app = with_devices();
    app.hello();
    let ask = Ask::microphone(61, "microphone:synthetic");
    app.send(&ask.microphone_line(&ask.token(&app.key), 1));
    assert!(app.answer()["started"].is_object());
    std::thread::sleep(Duration::from_millis(500));
    let audio = app.audio.as_ref().unwrap();
    let queued: Vec<u64> = (0..AUDIO_QUEUE)
        .map(|_| audio.receive(ANSWER).expect("a queued quantum").quantum().sequence)
        .collect();
    let limit = AUDIO_QUEUE as u64;
    assert_eq!(queued, (1..=limit).collect::<Vec<_>>(), "the first quanta waited in order");
    let next = audio.receive(ANSWER).expect("a quantum once the app is back").quantum();
    assert!(next.sequence > limit + 1, "a full queue's quanta were dropped: {}", next.sequence);
}

#[test]
fn browser_microphone_needs_the_apps_audio_port() {
    let mut app = App::start();
    app.hello();
    let ask = Ask::microphone(71, "microphone:synthetic");
    app.send(&ask.microphone_line(&ask.token(&app.key), 1));
    let line = app.answer();
    assert_eq!(
        (error_code(&line), &line["error"]["id"], &line["error"]["of"]),
        ("frames_unavailable", &json!(71), &json!("start")),
        "{line}"
    );
    assert_eq!(line["error"]["message"], "no audio port", "{line}");
    // A camera needs only the frame port.
    let camera = Ask::camera(72, "camera:synthetic");
    app.send(&camera.camera_line(&camera.token(&app.key)));
    assert_eq!(app.answer()["started"]["id"], 72);
}

/// A device that is not connected fails its start: the worker never opens another camera or
/// microphone in its place.
#[test]
fn browser_camera_and_microphone_open_only_the_device_the_page_was_allowed() {
    let mut app = with_devices();
    app.hello();
    let camera = Ask::camera(81, "camera:0x-no-such-camera");
    app.send(&camera.camera_line(&camera.token(&app.key)));
    let line = app.answer();
    assert_eq!(
        (error_code(&line), &line["error"]["id"], &line["error"]["of"]),
        ("capture_failed", &json!(81), &json!("start")),
        "{line}"
    );
    assert_eq!(line["error"]["message"], "camera 0x-no-such-camera is no longer connected");
    let microphone = Ask::microphone(82, "microphone:no-such-microphone");
    app.send(&microphone.microphone_line(&microphone.token(&app.key), 1));
    let line = app.answer();
    assert_eq!(
        (error_code(&line), &line["error"]["id"], &line["error"]["of"]),
        ("capture_failed", &json!(82), &json!("start")),
        "{line}"
    );
    assert_eq!(line["error"]["message"], "microphone no-such-microphone is no longer connected");
    assert!(app.frames.receive(Duration::from_millis(300)).is_none(), "no other camera's frames");
    let audio = app.audio.as_ref().unwrap();
    assert!(audio.receive(Duration::from_millis(300)).is_none(), "no other microphone's audio");
}

#[test]
fn browser_camera_and_microphone_end_with_the_apps_channel() {
    let mut app = with_devices();
    app.hello();
    let camera = Ask::camera(91, "camera:synthetic");
    app.send(&camera.camera_line(&camera.token(&app.key)));
    assert!(app.answer()["started"].is_object());
    let microphone = Ask::microphone(92, "microphone:synthetic");
    app.send(&microphone.microphone_line(&microphone.token(&app.key), 2));
    assert!(app.answer()["started"].is_object());
    assert!(app.frames.receive(ANSWER).is_some(), "the camera streams");
    assert!(app.audio.as_ref().unwrap().receive(ANSWER).is_some(), "the microphone streams");
    // The app ends: both of its ends of the control socket close.
    app.control.shutdown(std::net::Shutdown::Both).unwrap();
    assert_eq!(app.exit_code(), Some(0));
}

/// The `permissions` line names the helper's Location, Camera and Microphone access beside Screen
/// Recording, read from macOS without asking (no test runner holds these grants, so any answer may
/// come).
#[test]
fn browser_capture_reports_the_helpers_location_camera_and_microphone_access() {
    let mut app = App::start();
    app.hello();
    app.send(&json!({ "permissions": {} }));
    let line = app.answer();
    assert!(line["permissions"]["screen_recording"].is_boolean(), "{line}");
    for kind in ["location", "camera", "microphone"] {
        let access = line["permissions"][kind].as_str().unwrap_or_else(|| panic!("{kind}: {line}"));
        assert!(["granted", "denied", "not_determined"].contains(&access), "{kind}: {line}");
    }
}

/// Chromium's Allow of location is a one-time grant for the page's origin: it lasts while any tab
/// shows the origin. So the worker keeps one session per origin, which the app ends when the
/// origin's last tab closes or navigates away, not with the tab that asked.
#[test]
fn browser_location_keeps_one_session_per_origin_the_person_allowed() {
    let mut app = located();
    app.hello();

    // Tab 7 asked; tab 8 of the same site asked too (its own Allow, its own consent): one session.
    assert_eq!(open_location(&mut app, 1, 7)["location"]["status"], 2);
    assert_eq!(
        open_location(&mut app, 2, 8)["location"]["status"],
        2,
        "an open site answers its status"
    );
    assert!(watch(&mut app, true)["position"].is_object());

    // A close names the site: closing another site's session leaves this one.
    close_location(&mut app, "https://news.example");
    assert!(watch(&mut app, true)["position"].is_object(), "maps.example still holds its grant");

    // The site's one close ends it, however many tabs asked.
    close_location(&mut app, "https://maps.example");
    assert_eq!(watch(&mut app, true)["location_error"]["code"], 1, "one session per site");

    // A close with no site is refused, and opens nothing.
    app.send(&json!({ "location_close": { "browser": 7 } }));
    assert!(app.answer()["location_refused"].is_object(), "a close names its site");
    assert_eq!(watch(&mut app, true)["location_error"]["code"], 1);
}
