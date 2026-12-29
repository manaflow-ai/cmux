//! C ABI v1 of cmux Computer Use (`include/cmux_computer_use.h`), loaded by
//! the macOS Computer Use worker in cmux Remote.

#![allow(clippy::missing_safety_doc)]

use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::Duration;

use cmux_computer_use::cursor::{CursorEvent, CursorSink};
use cmux_computer_use::desktop::{
    CaptureTarget, DResult, DesktopError, HostServices, Point, RawFrame,
};
use cmux_computer_use::engine::{
    Answer, Approver, CallContext, Engine, EngineParts, PersonActivity, Question,
};
use cmux_computer_use::policy::{OriginKind, PolicyConfig};
use cmux_computer_use::tools;
use serde_json::{Value, json};

pub const ABI_VERSION: u32 = 1;

#[repr(C)]
pub struct CmuxCuBuffer {
    pub data: *mut u8,
    pub len: usize,
}

impl CmuxCuBuffer {
    fn from_vec(bytes: Vec<u8>) -> Self {
        let mut bytes = bytes.into_boxed_slice();
        let out = CmuxCuBuffer { data: bytes.as_mut_ptr(), len: bytes.len() };
        std::mem::forget(bytes);
        out
    }
    fn from_string(s: String) -> Self {
        Self::from_vec(s.into_bytes())
    }
    fn from_bytes(slice: &[u8]) -> Self {
        let mut bytes = slice.to_vec().into_boxed_slice();
        let out = CmuxCuBuffer { data: bytes.as_mut_ptr(), len: bytes.len() };
        std::mem::forget(bytes);
        out
    }
    fn empty() -> Self {
        CmuxCuBuffer { data: std::ptr::null_mut(), len: 0 }
    }
}

#[repr(C)]
pub struct CmuxCuFrame {
    pub width: u32,
    pub height: u32,
    pub rgba: *const u8,
    pub scale: f64,
    pub origin_x: f64,
    pub origin_y: f64,
    pub host_token: *mut std::ffi::c_void,
}

type CaptureFn = unsafe extern "C" fn(
    *mut std::ffi::c_void,
    *const u8,
    usize,
    *mut CmuxCuFrame,
    *mut u8,
    usize,
) -> i32;
type ReleaseFn = unsafe extern "C" fn(*mut std::ffi::c_void, *mut std::ffi::c_void);
type CursorFn = unsafe extern "C" fn(*mut std::ffi::c_void, *const u8, usize);
type AskFn = unsafe extern "C" fn(*mut std::ffi::c_void, *const u8, usize) -> i32;
type WaitIdleFn = unsafe extern "C" fn(*mut std::ffi::c_void, u64) -> bool;
type PermissionFn = unsafe extern "C" fn(*mut std::ffi::c_void, *const u8, usize) -> i32;
type CaptureAppsFn = unsafe extern "C" fn(*mut std::ffi::c_void, *mut u8, usize, *mut usize) -> i32;
type PersonEventsFn = unsafe extern "C" fn(*mut std::ffi::c_void) -> i64;
type PersonKeysEpochFn = unsafe extern "C" fn(*mut std::ffi::c_void) -> i64;
type PreviewFn = unsafe extern "C" fn(*mut std::ffi::c_void, *const u8, usize);

#[repr(C)]
#[derive(Clone, Copy)]
pub struct CmuxCuHost {
    pub struct_size: u32,
    pub context: *mut std::ffi::c_void,
    pub capture: Option<CaptureFn>,
    pub release_frame: Option<ReleaseFn>,
    pub cursor: Option<CursorFn>,
    pub ask: Option<AskFn>,
    pub wait_idle: Option<WaitIdleFn>,
    pub request_permission: Option<PermissionFn>,
    pub capture_apps: Option<CaptureAppsFn>,
    /// Added after the first release of the table: read only when the
    /// host's `struct_size` covers it ([`CmuxCuHost::copy_from`]).
    pub person_events: Option<PersonEventsFn>,
    /// Added with person_events' key coverage: read only when `struct_size`
    /// covers it; absent means the count does not cover keys.
    pub person_keys_epoch: Option<PersonKeysEpochFn>,
    /// The live preview's window streams: read only when `struct_size`
    /// covers it; absent means no preview.
    pub preview: Option<PreviewFn>,
}

impl CmuxCuHost {
    /// Copies the host's table: the fields its `struct_size` covers, the
    /// rest left `None`, so a host built against an older header still works.
    ///
    /// # Safety
    /// `host` is non-null and points to at least `struct_size` readable bytes
    /// (and at least the size of `struct_size` itself).
    unsafe fn copy_from(host: *const CmuxCuHost) -> CmuxCuHost {
        // SAFETY: every field is an integer, a pointer or an Option of a fn
        // pointer, for which all-zero bytes are valid (0, null, None).
        let mut out: CmuxCuHost = unsafe { std::mem::zeroed() };
        // SAFETY: the caller promises struct_size is readable.
        let declared = unsafe { std::ptr::addr_of!((*host).struct_size).read_unaligned() } as usize;
        let len = declared.min(size_of::<CmuxCuHost>());
        // SAFETY: len bytes are readable from host (caller) and writable in out.
        unsafe {
            std::ptr::copy_nonoverlapping(
                host.cast::<u8>(),
                std::ptr::addr_of_mut!(out).cast::<u8>(),
                len,
            );
        }
        out
    }
}

/// Bounded LRU map of session -> target window ID so registering a new session
/// only evicts the stalest entry instead of wiping active sessions.
#[derive(Default)]
struct TargetWindows {
    entries: HashMap<String, (String, u64)>,
    seq: u64,
}

impl TargetWindows {
    const MAX_SESSIONS: usize = 64;

    fn set(&mut self, session: &str, window_id: Option<&str>) {
        match window_id {
            Some(wid) => {
                self.seq = self.seq.wrapping_add(1);
                if let Some((existing_wid, seq)) = self.entries.get_mut(session) {
                    *seq = self.seq;
                    if existing_wid != wid {
                        existing_wid.clear();
                        existing_wid.push_str(wid);
                    }
                    return;
                }
                if self.entries.len() >= Self::MAX_SESSIONS
                    && let Some(oldest) =
                        self.entries.iter().min_by_key(|(_, (_, seq))| *seq).map(|(k, _)| k.clone())
                {
                    self.entries.remove(&oldest);
                }
                self.entries.insert(session.to_string(), (wid.to_string(), self.seq));
            }
            None => {
                self.entries.remove(session);
            }
        }
    }

    fn get(&mut self, session: &str) -> Option<String> {
        let next = self.seq.wrapping_add(1);
        let entry = self.entries.get_mut(session)?;
        self.seq = next;
        entry.1 = next;
        Some(entry.0.clone())
    }

    fn remove(&mut self, session: &str) {
        self.entries.remove(session);
    }
}

/// The host's callbacks. The host promises its context outlives the engine
/// and that the callbacks are thread-safe (header contract).
struct Host {
    raw: CmuxCuHost,
    target_windows: Mutex<TargetWindows>,
}
unsafe impl Send for Host {}
unsafe impl Sync for Host {}

impl Host {
    fn new(raw: CmuxCuHost) -> Self {
        Self { raw, target_windows: Mutex::new(TargetWindows::default()) }
    }
}

/// Appends a JSON-quoted string directly into `out` without building a `serde_json::Value`.
#[inline]
fn push_json_str(out: &mut Vec<u8>, s: &str) {
    let _ = serde_json::to_writer(out, s);
}

fn format_capture_target_json(target: &CaptureTarget) -> Vec<u8> {
    match target {
        CaptureTarget::Window(id) => {
            let mut out = Vec::with_capacity(id.len().saturating_add(16));
            out.extend_from_slice(b"{\"window\":");
            push_json_str(&mut out, id);
            out.push(b'}');
            out
        }
        CaptureTarget::Display(d) => {
            let extra = d.as_deref().map_or(4, str::len);
            let mut out = Vec::with_capacity(extra.saturating_add(18));
            out.extend_from_slice(b"{\"display\":");
            match d.as_deref() {
                Some(s) => push_json_str(&mut out, s),
                None => out.extend_from_slice(b"null"),
            }
            out.push(b'}');
            out
        }
    }
}

fn format_capture_display_excluding_json(display: Option<&str>, exclude_pids: &[u32]) -> Vec<u8> {
    let cap = display
        .map_or(4, str::len)
        .saturating_add(exclude_pids.len().saturating_mul(8))
        .saturating_add(36);
    let mut out = Vec::with_capacity(cap);
    out.extend_from_slice(b"{\"display\":");
    match display {
        Some(s) => push_json_str(&mut out, s),
        None => out.extend_from_slice(b"null"),
    }
    out.extend_from_slice(b",\"exclude_pids\":[");
    for (i, pid) in exclude_pids.iter().enumerate() {
        if i > 0 {
            out.push(b',');
        }
        let _ = std::io::Write::write_fmt(&mut out, format_args!("{pid}"));
    }
    out.extend_from_slice(b"]}");
    out
}

fn format_cursor_event_json(event: &CursorEvent, window_id: Option<&str>) -> Option<Vec<u8>> {
    let mut out = serde_json::to_vec(event).ok()?;
    if let Some(wid) = window_id
        && out.last() == Some(&b'}')
    {
        out.pop();
        if out.last() != Some(&b'{') {
            out.push(b',');
        }
        out.extend_from_slice(b"\"window_id\":");
        push_json_str(&mut out, wid);
        out.push(b'}');
    }
    Some(out)
}

fn format_preview_stream_json(
    windows: &[String],
    long_side: u32,
    fps: u32,
    generation: u64,
) -> Vec<u8> {
    let mut out = Vec::with_capacity(windows.len().saturating_mul(24).saturating_add(72));
    out.extend_from_slice(b"{\"windows\":[");
    for (i, w) in windows.iter().enumerate() {
        if i > 0 {
            out.push(b',');
        }
        push_json_str(&mut out, w);
    }
    out.extend_from_slice(b"],\"long_side\":");
    let _ = std::io::Write::write_fmt(
        &mut out,
        format_args!("{long_side},\"fps\":{fps},\"generation\":{generation}}}"),
    );
    out
}

fn format_ask_json(q: &Question) -> Vec<u8> {
    let mut out = Vec::with_capacity(
        q.session
            .len()
            .saturating_add(q.agent.len())
            .saturating_add(q.app.id.len())
            .saturating_add(q.app.name.len())
            .saturating_add(96),
    );
    out.extend_from_slice(b"{\"session\":");
    push_json_str(&mut out, &q.session);
    out.extend_from_slice(b",\"agent\":");
    push_json_str(&mut out, &q.agent);
    out.extend_from_slice(b",\"app\":{\"id\":");
    push_json_str(&mut out, &q.app.id);
    out.extend_from_slice(b",\"name\":");
    push_json_str(&mut out, &q.app.name);
    out.extend_from_slice(b"},\"remember\":");
    out.extend_from_slice(if q.remember { b"true" } else { b"false" });
    out.extend_from_slice(b",\"from_machine\":");
    match q.from_machine.as_deref() {
        Some(m) => push_json_str(&mut out, m),
        None => out.extend_from_slice(b"null"),
    }
    out.push(b'}');
    out
}

impl HostServices for Host {
    fn capture(&self, target: &CaptureTarget) -> DResult<RawFrame> {
        let request = format_capture_target_json(target);
        self.capture_request(&request)
    }

    fn capture_display_excluding(
        &self,
        display: Option<&str>,
        exclude_pids: &[u32],
    ) -> DResult<RawFrame> {
        let request = format_capture_display_excluding_json(display, exclude_pids);
        self.capture_request(&request)
    }

    fn capture_apps(&self) -> DResult<Vec<cmux_computer_use::desktop::App>> {
        let Some(f) = self.raw.capture_apps else {
            return Err(DesktopError::Unsupported("the worker lists no capture apps".into()));
        };
        let mut buffer = vec![0u8; 64 * 1024];
        for _ in 0..3 {
            let mut len = 0usize;
            // SAFETY: header contract: writes at most `cap` bytes to `out`.
            let status =
                unsafe { f(self.raw.context, buffer.as_mut_ptr(), buffer.len(), &mut len) };
            match status {
                0 => {
                    let bytes = buffer.get(..len.min(buffer.len())).unwrap_or_default();
                    let rows: Vec<Value> = serde_json::from_slice(bytes)
                        .map_err(|e| DesktopError::Failed(format!("capture apps: {e}")))?;
                    return Ok(rows
                        .into_iter()
                        .filter_map(|r| {
                            let Value::Object(mut obj) = r else { return None };
                            let pid = obj
                                .get("pid")?
                                .as_u64()
                                .filter(|p| *p > 0)
                                .and_then(|p| u32::try_from(p).ok())?;
                            let id = match obj.remove("id") {
                                Some(Value::String(s)) => s,
                                _ => String::new(),
                            };
                            let name = match obj.remove("name") {
                                Some(Value::String(s)) => s,
                                _ => String::new(),
                            };
                            Some(cmux_computer_use::desktop::App {
                                id,
                                name,
                                pid,
                                frontmost: false,
                                hidden: false,
                            })
                        })
                        .collect());
                }
                2 if len > buffer.len() && len <= 16 << 20 => buffer.resize(len, 0),
                _ => {
                    return Err(DesktopError::Failed(
                        "the worker could not list the capture's apps".into(),
                    ));
                }
            }
        }
        Err(DesktopError::Failed("the capture's app list kept growing".into()))
    }

    fn request_permission(&self, which: &str) -> DResult<()> {
        self.request_permission_named(which)
    }
}

impl Host {
    fn capture_request(&self, request: &[u8]) -> DResult<RawFrame> {
        let Some(capture) = self.raw.capture else {
            return Err(DesktopError::Unsupported("the worker supplies no capture".into()));
        };
        let mut frame = CmuxCuFrame {
            width: 0,
            height: 0,
            rgba: std::ptr::null(),
            scale: 1.0,
            origin_x: 0.0,
            origin_y: 0.0,
            host_token: std::ptr::null_mut(),
        };
        let mut error = [0u8; 512];
        // SAFETY: the header's contract: valid pointers for the call's duration.
        let status = unsafe {
            capture(
                self.raw.context,
                request.as_ptr(),
                request.len(),
                &mut frame,
                error.as_mut_ptr(),
                error.len(),
            )
        };
        if status != 0 {
            let message_bytes = error.split(|b| *b == 0).next().unwrap_or_default();
            let message = String::from_utf8_lossy(message_bytes).into_owned();
            return Err(if message.contains("permission") {
                DesktopError::PermissionMissing("screen_capture".into())
            } else {
                DesktopError::Failed(message)
            });
        }
        let Some(len) = (frame.width as usize)
            .checked_mul(frame.height as usize)
            .and_then(|pixels| pixels.checked_mul(4))
        else {
            if let Some(release) = self.raw.release_frame {
                // SAFETY: token from this capture.
                unsafe { release(self.raw.context, frame.host_token) };
            }
            return Err(DesktopError::Failed("frame dimensions overflow".into()));
        };
        let rgba = if frame.rgba.is_null() || len == 0 {
            Vec::new()
        } else {
            // SAFETY: the host keeps `len` bytes alive until release_frame.
            unsafe { std::slice::from_raw_parts(frame.rgba, len) }.to_vec()
        };
        if let Some(release) = self.raw.release_frame {
            // SAFETY: token from this capture.
            unsafe { release(self.raw.context, frame.host_token) };
        }
        Ok(RawFrame {
            width: frame.width,
            height: frame.height,
            rgba,
            scale: frame.scale,
            origin: Point { x: frame.origin_x, y: frame.origin_y },
        })
    }

    fn request_permission_named(&self, which: &str) -> DResult<()> {
        let Some(f) = self.raw.request_permission else {
            return Err(DesktopError::Unsupported("no permission prompt here".into()));
        };
        // SAFETY: valid for the call.
        match unsafe { f(self.raw.context, which.as_ptr(), which.len()) } {
            0 => Ok(()),
            _ => Err(DesktopError::Failed(format!("could not ask for {which}"))),
        }
    }
}

impl CursorSink for Host {
    fn show(&self, event: CursorEvent) {
        let clear_target = matches!(
            event,
            CursorEvent::Hide { .. }
                | CursorEvent::Refused { ends: true, .. }
                | CursorEvent::Look { at: None, rect: None, .. }
        );
        let window_id = {
            let session = event.session();
            let mut map = self.target_windows.lock().unwrap_or_else(PoisonError::into_inner);
            if clear_target {
                map.remove(session);
                None
            } else {
                map.get(session)
            }
        };
        if let Some(f) = self.raw.cursor
            && let Some(text) = format_cursor_event_json(&event, window_id.as_deref())
        {
            // SAFETY: valid for the call.
            unsafe { f(self.raw.context, text.as_ptr(), text.len()) };
        }
    }

    fn set_target_window(&self, session: &str, window_id: Option<&str>) {
        let mut map = self.target_windows.lock().unwrap_or_else(PoisonError::into_inner);
        map.set(session, window_id);
    }
}

impl cmux_computer_use::preview::PreviewSource for Host {
    fn stream(&self, windows: &[String], long_side: u32, fps: u32, generation: u64) {
        if let Some(f) = self.raw.preview {
            let text = format_preview_stream_json(windows, long_side, fps, generation);
            // SAFETY: valid for the call; the host returns at once (header contract).
            unsafe { f(self.raw.context, text.as_ptr(), text.len()) };
        }
    }
}

impl Approver for Host {
    fn ask(&self, q: &Question) -> Answer {
        let Some(f) = self.raw.ask else { return Answer::Unavailable };
        let text = format_ask_json(q);
        // SAFETY: valid for the call.
        match unsafe { f(self.raw.context, text.as_ptr(), text.len()) } {
            1 => Answer::AllowOnce,
            2 => Answer::AllowSession,
            3 => Answer::AlwaysAllow,
            4 => Answer::Deny,
            5 => Answer::Never,
            _ => Answer::Unavailable,
        }
    }
}

impl PersonActivity for Host {
    fn wait_idle(&self, limit: Duration) -> bool {
        match self.raw.wait_idle {
            // SAFETY: plain call.
            Some(f) => unsafe {
                f(self.raw.context, u64::try_from(limit.as_millis()).unwrap_or(u64::MAX))
            },
            None => true,
        }
    }

    fn input_count(&self) -> Option<u64> {
        let f = self.raw.person_events?;
        // SAFETY: plain call.
        let n = unsafe { f(self.raw.context) };
        u64::try_from(n).ok()
    }

    fn keys_epoch(&self) -> Option<u64> {
        let f = self.raw.person_keys_epoch?;
        // SAFETY: plain call.
        u64::try_from(unsafe { f(self.raw.context) }).ok()
    }
}

pub struct CmuxCuEngine {
    engine: Arc<Engine>,
}

/// A serving agent socket (`cmux_cu_serve`).
pub struct CmuxCuServer {
    server: Option<cmux_computer_use::server::Server>,
}

unsafe fn bytes<'a>(ptr: *const u8, len: usize) -> &'a [u8] {
    if ptr.is_null() || len == 0 {
        &[]
    } else {
        // SAFETY: caller passes a valid (ptr, len).
        unsafe { std::slice::from_raw_parts(ptr, len) }
    }
}

unsafe fn text<'a>(ptr: *const u8, len: usize) -> &'a str {
    // SAFETY: forwarded.
    std::str::from_utf8(unsafe { bytes(ptr, len) }).unwrap_or("")
}

fn set_error(error: *mut CmuxCuBuffer, message: String) {
    if !error.is_null() {
        // SAFETY: caller-provided out pointer.
        unsafe { *error = CmuxCuBuffer::from_string(message) };
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn cmux_cu_abi_version() -> u32 {
    ABI_VERSION
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_cu_engine_create(
    config_json: *const u8,
    config_len: usize,
    state_dir: *const u8,
    state_dir_len: usize,
    machine_name: *const u8,
    machine_name_len: usize,
    host: *const CmuxCuHost,
    error: *mut CmuxCuBuffer,
) -> *mut CmuxCuEngine {
    // SAFETY: header contract.
    let config_bytes = unsafe { bytes(config_json, config_len) };
    let config: PolicyConfig = if config_bytes.is_empty() {
        PolicyConfig::default()
    } else {
        match serde_json::from_slice(config_bytes) {
            Ok(c) => c,
            Err(e) => {
                set_error(error, format!("bad config: {e}"));
                return std::ptr::null_mut();
            }
        }
    };
    if host.is_null() {
        set_error(error, "host is required".into());
        return std::ptr::null_mut();
    }
    // SAFETY: non-null, caller-provided; the fields its struct_size covers are copied.
    let host = Host::new(unsafe { CmuxCuHost::copy_from(host) });
    let host_arc: Arc<Host> = Arc::new(host);
    #[cfg(target_os = "macos")]
    let desktop: Arc<dyn cmux_computer_use::Desktop> =
        Arc::new(cmux_computer_use::platform::macos::MacDesktop::new(Some(
            host_arc.clone() as Arc<dyn HostServices>
        )));
    #[cfg(not(target_os = "macos"))]
    let desktop: Arc<dyn cmux_computer_use::Desktop> = match cmux_computer_use::platform::open() {
        Ok(d) => d,
        Err(e) => {
            set_error(error, e);
            return std::ptr::null_mut();
        }
    };
    // SAFETY: header contract.
    let dir = unsafe { text(state_dir, state_dir_len) };
    let mut parts = EngineParts::new(desktop);
    parts.config = config;
    parts.state_dir = (!dir.is_empty()).then(|| std::path::PathBuf::from(dir));
    parts.cursor = host_arc.clone();
    parts.approver = host_arc.clone();
    parts.preview = host_arc.clone();
    parts.takeover = host_arc;
    // SAFETY: header contract.
    parts.machine_name = unsafe { text(machine_name, machine_name_len) }.to_string();
    Box::into_raw(Box::new(CmuxCuEngine { engine: Arc::new(Engine::new(parts)) }))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_cu_engine_destroy(engine: *mut CmuxCuEngine) {
    if !engine.is_null() {
        // SAFETY: from cmux_cu_engine_create.
        drop(unsafe { Box::from_raw(engine) });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_cu_engine_set_config(
    engine: *mut CmuxCuEngine,
    config_json: *const u8,
    config_len: usize,
    error: *mut CmuxCuBuffer,
) -> i32 {
    // SAFETY: from create.
    let Some(engine) = (unsafe { engine.as_ref() }) else { return 1 };
    // SAFETY: header contract.
    match serde_json::from_slice::<PolicyConfig>(unsafe { bytes(config_json, config_len) }) {
        Ok(c) => {
            engine.engine.set_config(c);
            0
        }
        Err(e) => {
            set_error(error, format!("bad config: {e}"));
            1
        }
    }
}

/// Parses a call request into its context.
pub fn parse_request(v: &Value) -> Result<(CallContext, String, Value), String> {
    let name = v.get("name").and_then(Value::as_str).ok_or("name is required")?.to_string();
    let session = v.get("session").and_then(Value::as_str).unwrap_or("default").to_string();
    let origin = match v.get("origin") {
        Some(o) if !o.is_null() => {
            serde_json::from_value::<OriginKind>(o.clone()).map_err(|e| e.to_string())?
        }
        _ => OriginKind::Local,
    };
    Ok((
        CallContext {
            session,
            label: v.get("label").and_then(Value::as_str).unwrap_or("Agent").to_string(),
            call_id: v.get("call_id").and_then(Value::as_str).map(str::to_string),
            origin,
            tag: v.get("tag").and_then(Value::as_str).filter(|t| !t.is_empty()).map(str::to_string),
            scope: None,
        },
        name,
        v.get("arguments").cloned().unwrap_or(json!({})),
    ))
}

/// Owned variant of [`parse_request`] used by `cmux_cu_engine_call` to move fields and
/// `arguments` out of the parsed JSON object without cloning.
fn parse_request_owned(v: Value) -> Result<(CallContext, String, Value), String> {
    let Value::Object(mut obj) = v else {
        return Err("name is required".to_owned());
    };
    let name = match obj.remove("name") {
        Some(Value::String(s)) => s,
        _ => return Err("name is required".to_owned()),
    };
    let session = match obj.remove("session") {
        Some(Value::String(s)) => s,
        _ => "default".to_owned(),
    };
    let origin = match obj.remove("origin") {
        Some(o) if !o.is_null() => {
            serde_json::from_value::<OriginKind>(o).map_err(|e| e.to_string())?
        }
        _ => OriginKind::Local,
    };
    let label = match obj.remove("label") {
        Some(Value::String(s)) => s,
        _ => "Agent".to_owned(),
    };
    let call_id = match obj.remove("call_id") {
        Some(Value::String(s)) => Some(s),
        _ => None,
    };
    let tag = match obj.remove("tag") {
        Some(Value::String(s)) if !s.is_empty() => Some(s),
        _ => None,
    };
    let arguments =
        obj.remove("arguments").unwrap_or_else(|| Value::Object(serde_json::Map::new()));
    Ok((CallContext { session, label, call_id, origin, tag, scope: None }, name, arguments))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_cu_engine_call(
    engine: *mut CmuxCuEngine,
    request_json: *const u8,
    request_len: usize,
) -> CmuxCuBuffer {
    // SAFETY: from create.
    let Some(engine) = (unsafe { engine.as_ref() }) else { return CmuxCuBuffer::empty() };
    // SAFETY: header contract.
    let out = match serde_json::from_slice::<Value>(unsafe { bytes(request_json, request_len) })
        .map_err(|e| e.to_string())
        .and_then(parse_request_owned)
    {
        // A panic must not unwind into Swift (undefined behavior) or abort
        // cmux Remote: the call fails instead.
        Ok((ctx, name, args)) => std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            engine.engine.call(&ctx, &name, &args)
        }))
        .unwrap_or_else(|_| {
            cmux_computer_use::ToolOutput::error("failed", "Computer Use failed on this call")
        }),
        Err(e) => cmux_computer_use::ToolOutput::error("invalid_request", e),
    };
    CmuxCuBuffer::from_string(out.to_json().to_string())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_cu_engine_end_session(
    engine: *mut CmuxCuEngine,
    session: *const u8,
    session_len: usize,
) {
    // SAFETY: from create / header contract.
    if let Some(engine) = unsafe { engine.as_ref() } {
        engine.engine.end_session(unsafe { text(session, session_len) });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_cu_engine_preview_frame(
    engine: *mut CmuxCuEngine,
    window: *const u8,
    window_len: usize,
    jpeg: *const u8,
    jpeg_len: usize,
) {
    // SAFETY: from create / header contract.
    if let Some(engine) = unsafe { engine.as_ref() } {
        let window = unsafe { text(window, window_len) };
        let jpeg = unsafe { bytes(jpeg, jpeg_len) };
        engine.engine.preview().frame(window, jpeg);
    }
}

/// A new frame carrying the source generation requested by the preview host.
/// This separate symbol keeps the v1 callback ABI usable by older hosts.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_cu_engine_preview_frame_for_generation(
    engine: *mut CmuxCuEngine,
    window: *const u8,
    window_len: usize,
    generation: u64,
    jpeg: *const u8,
    jpeg_len: usize,
) {
    // SAFETY: from create / header contract.
    if let Some(engine) = unsafe { engine.as_ref() } {
        let window = unsafe { text(window, window_len) };
        let jpeg = unsafe { bytes(jpeg, jpeg_len) };
        engine.engine.preview().frame_for_generation(window, generation, jpeg);
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_cu_engine_preview_closed(
    engine: *mut CmuxCuEngine,
    window: *const u8,
    window_len: usize,
) {
    // SAFETY: from create / header contract.
    if let Some(engine) = unsafe { engine.as_ref() } {
        engine.engine.preview().window_closed(unsafe { text(window, window_len) });
    }
}

/// A stream closure carrying its source generation.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_cu_engine_preview_closed_for_generation(
    engine: *mut CmuxCuEngine,
    window: *const u8,
    window_len: usize,
    generation: u64,
) {
    // SAFETY: from create / header contract.
    if let Some(engine) = unsafe { engine.as_ref() } {
        engine
            .engine
            .preview()
            .window_closed_for_generation(unsafe { text(window, window_len) }, generation);
    }
}

/// The person's Stop and Resume for one agent session (the cmux menu bar):
/// `action` is "stop" or "resume"; `label` names the agent on the cursor's
/// red Stopped chip. Returns 0 when the session's state changed, 2 when it
/// already was so, 1 for a bad call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_cu_engine_session(
    engine: *mut CmuxCuEngine,
    action: *const u8,
    action_len: usize,
    session: *const u8,
    session_len: usize,
    label: *const u8,
    label_len: usize,
) -> i32 {
    // SAFETY: from create / header contract.
    let Some(engine) = (unsafe { engine.as_ref() }) else { return 1 };
    let action = unsafe { text(action, action_len) };
    let session = unsafe { text(session, session_len) };
    let label = unsafe { text(label, label_len) };
    if session.is_empty() {
        return 1;
    }
    let changed = match action {
        "stop" => engine.engine.stop_session(session, label),
        "resume" => engine.engine.resume_session(session),
        _ => return 1,
    };
    if changed { 0 } else { 2 }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_cu_engine_saved_approvals(engine: *mut CmuxCuEngine) -> CmuxCuBuffer {
    // SAFETY: from create.
    let Some(engine) = (unsafe { engine.as_ref() }) else { return CmuxCuBuffer::empty() };
    CmuxCuBuffer::from_string(
        serde_json::to_string(&engine.engine.sessions().saved()).unwrap_or_default(),
    )
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_cu_engine_edit_approvals(
    engine: *mut CmuxCuEngine,
    action: *const u8,
    action_len: usize,
    app_id: *const u8,
    app_id_len: usize,
) -> i32 {
    // SAFETY: from create / header contract.
    let Some(engine) = (unsafe { engine.as_ref() }) else { return 1 };
    let action = unsafe { text(action, action_len) };
    let app = unsafe { text(app_id, app_id_len) };
    let sessions = engine.engine.sessions();
    match action {
        "forget" => sessions.update_saved(|s| s.forget(app)),
        "always" => sessions.update_saved(|s| s.set_always(app)),
        "never" => sessions.update_saved(|s| s.set_never(app)),
        "revoke_sessions" => engine.engine.revoke_sessions(),
        _ => return 1,
    }
    0
}

/// Serves `engine` on the agent socket (`cmux-computer-use-v1`, the same Rust
/// server the Linux and Windows workers run): a Unix socket at
/// `socket_path` (0600, its directory 0700), admitting this user's processes
/// that present `secret_hex` (at least 16 bytes). NULL with error filled on
/// failure. The server keeps the engine alive; stop it before destroying the
/// engine's host context.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_cu_serve(
    engine: *mut CmuxCuEngine,
    socket_path: *const u8,
    socket_path_len: usize,
    secret_hex: *const u8,
    secret_hex_len: usize,
    error: *mut CmuxCuBuffer,
) -> *mut CmuxCuServer {
    // SAFETY: from create.
    let Some(engine) = (unsafe { engine.as_ref() }) else {
        set_error(error, "engine is required".into());
        return std::ptr::null_mut();
    };
    // SAFETY: header contract.
    let path = unsafe { text(socket_path, socket_path_len) };
    // SAFETY: header contract.
    let Some(secret) = cmux_computer_use::wire::unhex(unsafe { text(secret_hex, secret_hex_len) })
    else {
        set_error(error, "the secret is not hex".into());
        return std::ptr::null_mut();
    };
    if path.is_empty() {
        set_error(error, "socket_path is required".into());
        return std::ptr::null_mut();
    }
    match cmux_computer_use::server::serve(Arc::clone(&engine.engine), path, &secret) {
        Ok(server) => Box::into_raw(Box::new(CmuxCuServer { server: Some(server) })),
        Err(e) => {
            set_error(error, format!("cannot serve {path}: {e}"));
            std::ptr::null_mut()
        }
    }
}

/// Stops serving: no new connections, live ones closed, the socket file
/// removed. Calls already running finish first. Frees `server`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_cu_serve_stop(server: *mut CmuxCuServer) {
    if !server.is_null() {
        // SAFETY: from cmux_cu_serve, freed once.
        let mut server = unsafe { Box::from_raw(server) };
        if let Some(server) = server.server.take() {
            server.stop();
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn cmux_cu_tools_list() -> CmuxCuBuffer {
    static CACHED: OnceLock<String> = OnceLock::new();
    let json = CACHED.get_or_init(|| {
        let mut list = tools::mcp_list();
        if let Some(object) = list.as_object_mut() {
            object.insert("instructions".to_owned(), json!(tools::INSTRUCTIONS));
        }
        list.to_string()
    });
    CmuxCuBuffer::from_bytes(json.as_bytes())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_cu_buffer_free(buffer: CmuxCuBuffer) {
    if !buffer.data.is_null() {
        // SAFETY: allocated by from_string as a boxed slice of `len`.
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(buffer.data, buffer.len)) });
    }
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
