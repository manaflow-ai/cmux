//! Bounded launch record consumed by the cmux shell before the app core.
//! The reader owns only the bounded file buffer; fields are views into it.
//!
//! Reading, for a dependent crate: `LaunchRecord::read(path)` validates the
//! whole file, `LaunchRecord::version()` is its format version, and
//! `LaunchRecord::windows()` yields a `WindowView` per window, front first.
//! `LaunchRecord::written_at_ms()` and `WindowView::sidebar_width` (v3) let the shell take the
//! newer of this record and the daemon's launch snapshot: `newer_launch_geometry`.
//! tests/public_api.rs pins that surface.
use std::ffi::{CStr, c_char};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

/// Version 2 adds scale, appearance, full screen and the display frame, and
/// replaces the image path with an image key. Version 3 adds, after the socket path, the
/// daemon registry id the windows belonged to and then `written_at_ms` (u64 LE), and, at the
/// end of each window, `sidebar_width` (f64 LE). Versions 1 and 2 still read, with both 0.
pub const FORMAT_VERSION: u16 = 3;
/// A record file larger than this is rejected unread; the writer never exceeds it.
pub const MAX_BYTES: usize = 64 * 1024;
const MAGIC: &[u8; 8] = b"CMUXLR01";
/// Smallest encoded v3 window: empty strings, no tabs. Bounds FFI counts.
const WINDOW_MIN_BYTES: usize = 111;

/// Startup work is explicitly classified so a new task cannot accidentally
/// move ahead of the first committed frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum LaunchStage {
    Shell = 0,
    Visible = 1,
    Rest = 2,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LaunchTask {
    pub name: &'static str,
    pub stage: LaunchStage,
}

/// The only stage-0 operations permitted by the shell-first design.
pub const STAGE_ZERO_ALLOWLIST: &[&str] = &[
    "read_launch_record",
    "make_window",
    "put_saved_image",
    "commit_first_frame",
    "finish_launching",
];

pub fn stage_zero_task_is_allowed(task: LaunchTask) -> bool {
    task.stage != LaunchStage::Shell || STAGE_ZERO_ALLOWLIST.contains(&task.name)
}

/// A rectangle in AppKit global points: origin `x`, `y`, size `width`, `height`.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct Frame {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}
#[derive(Debug, Clone, PartialEq)]
pub struct WindowRecord {
    pub id: String,
    pub frame: Frame,
    pub display_id: u32,
    pub background_rgba: [u8; 4],
    pub bar_rgba: [u8; 4],
    /// `<build>/<window_id>/<generation>`, relative to the image directory.
    pub image_key: String,
    pub image_pixel_width: u32,
    pub image_pixel_height: u32,
    pub backing_scale: f64,
    /// 0 light, 1 dark.
    pub appearance: u8,
    pub appearance_follows_system: u8,
    pub fullscreen: u8,
    /// The frame of the window's display when the record was written.
    pub screen_frame: Frame,
    pub visible_workspace_id: String,
    pub visible_tab_ids: Vec<String>,
    /// The window's sidebar width in points (v3); 0.0 means unknown.
    pub sidebar_width: f64,
}
#[derive(Debug, Clone, PartialEq)]
pub struct SidebarRow {
    pub id: String,
    pub title: String,
    pub icon_key: String,
}
/// Windows are written in order, front window first.
#[derive(Debug, Clone, PartialEq)]
pub struct LaunchRecordData {
    pub windows: Vec<WindowRecord>,
    pub sidebar_rows: Vec<SidebarRow>,
    pub session_socket_path: String,
    /// The daemon registry id (its session) the windows belonged to; empty when unknown.
    pub session_registry_id: String,
    /// Wall-clock Unix milliseconds when the record was encoded (`unix_now_ms`), the clock of the
    /// daemon launch snapshot's `written_at_ms`. 0 means unknown: older than any snapshot.
    pub written_at_ms: u64,
}

/// A validated record (v1, v2 or v3). See `read`, `windows`, `front_window`.
pub struct LaunchRecord {
    bytes: Vec<u8>,
    version: u16,
    windows: usize,
    sidebar_rows: usize,
    windows_start: usize,
    sidebar_start: usize,
    socket: (usize, usize),
    registry: (usize, usize),
    written_at_ms: u64,
}
impl std::fmt::Debug for LaunchRecord {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("LaunchRecord")
            .field("bytes", &self.bytes.len())
            .field("version", &self.version)
            .field("windows", &self.windows)
            .field("sidebar_rows", &self.sidebar_rows)
            .finish()
    }
}
impl LaunchRecord {
    /// Reads and validates the record at `path`; None when missing, unreadable, over
    /// `MAX_BYTES` or malformed. Fields are views into the one buffer it reads.
    pub fn read(path: impl AsRef<Path>) -> Option<Self> {
        let file = File::open(path).ok()?;
        let max_bytes = u64::try_from(MAX_BYTES).ok()?;
        let length = file.metadata().ok()?.len();
        if length > max_bytes {
            return None;
        }
        let cap = usize::try_from(length).ok()?.saturating_add(1);
        let mut bytes = Vec::with_capacity(cap);
        file.take(max_bytes.saturating_add(1)).read_to_end(&mut bytes).ok()?;
        if bytes.len() > MAX_BYTES {
            return None;
        }
        Self::from_bytes(bytes)
    }
    /// Validates a whole record in memory; None for anything malformed or over `MAX_BYTES`.
    pub fn from_bytes(bytes: Vec<u8>) -> Option<Self> {
        if bytes.len() > MAX_BYTES {
            return None;
        }
        let mut p = Parser::new(&bytes);
        if p.take(8)? != MAGIC {
            return None;
        }
        let version = p.u16()?;
        if !(1..=FORMAT_VERSION).contains(&version) {
            return None;
        };
        let windows = p.u16()? as usize;
        let sidebar_rows = p.u16()? as usize;
        let windows_start = p.position();
        for _ in 0..windows {
            parse_window(&mut p, version)?;
        }
        let sidebar_start = p.position();
        for _ in 0..sidebar_rows {
            parse_sidebar(&mut p)?;
        }
        let socket = p.string_span()?;
        let registry = if version >= 3 { p.string_span()? } else { (0, 0) };
        let written_at_ms = if version >= 3 { p.u64()? } else { 0 };
        if p.position() != bytes.len() {
            return None;
        }
        Some(Self {
            bytes,
            version,
            windows,
            sidebar_rows,
            windows_start,
            sidebar_start,
            socket,
            registry,
            written_at_ms,
        })
    }
    pub fn bytes(&self) -> &[u8] {
        &self.bytes
    }
    /// 1, 2 or 3; older records' windows read with the newer fields defaulted.
    pub fn version(&self) -> u16 {
        self.version
    }
    /// Windows in the record, front included.
    pub fn window_count(&self) -> usize {
        self.windows
    }
    /// Front window first, in the order the writer was given.
    pub fn windows(&self) -> WindowIter<'_> {
        WindowIter { record: self, index: 0, pos: self.windows_start }
    }
    /// Sidebar rows in written order.
    pub fn sidebar_rows(&self) -> SidebarIter<'_> {
        SidebarIter { record: self, index: 0, pos: self.sidebar_start }
    }
    pub fn session_socket_path(&self) -> &str {
        span_str(&self.bytes, self.socket).unwrap_or("")
    }
    /// The daemon registry id the windows belonged to; empty for a v1 or v2 record, or when the
    /// writer did not know it.
    pub fn session_registry_id(&self) -> &str {
        span_str(&self.bytes, self.registry).unwrap_or("")
    }
    /// Wall-clock Unix milliseconds when the record was written, the daemon launch snapshot's
    /// `written_at_ms` clock. 0 (every v1 or v2 record) means unknown: older than any snapshot.
    pub fn written_at_ms(&self) -> u64 {
        self.written_at_ms
    }
    /// The first window, `windows().next()`.
    pub fn front_window(&self) -> Option<WindowView<'_>> {
        self.windows().next()
    }
}
/// One saved window, borrowed from the record's buffer.
///
/// A v1 window reads with `backing_scale` 0.0 (unknown), an empty
/// `image_key`, `appearance` 0, `appearance_follows_system` 0, `fullscreen` 0
/// and a zero `screen_frame`; its image pixel size is what v1 stored. A v1 or
/// v2 window reads with `sidebar_width` 0.0 (unknown).
pub struct WindowView<'a> {
    bytes: &'a [u8],
    pub id: &'a str,
    /// The window's frame when written.
    pub frame: Frame,
    pub display_id: u32,
    pub background_rgba: [u8; 4],
    pub bar_rgba: [u8; 4],
    /// `<build>/<window_id>/<generation>`; empty for v1.
    pub image_key: &'a str,
    pub image_pixel_width: u32,
    pub image_pixel_height: u32,
    /// The display's backing scale when written; 0.0 for v1.
    pub backing_scale: f64,
    /// 0 light, 1 dark.
    pub appearance: u8,
    /// Nonzero when the theme follows the system appearance.
    pub appearance_follows_system: u8,
    /// Nonzero when the window was full screen.
    pub fullscreen: u8,
    /// The frame of the window's display when written.
    pub screen_frame: Frame,
    pub visible_workspace_id: &'a str,
    /// The window's sidebar width in points when written; 0.0 (v1, v2) means unknown.
    pub sidebar_width: f64,
    tabs_start: usize,
    tabs: usize,
}
impl<'a> WindowView<'a> {
    pub fn visible_tab_ids(&self) -> TabIter<'a> {
        TabIter { bytes: self.bytes, pos: self.tabs_start, left: self.tabs }
    }
}
pub struct SidebarView<'a> {
    pub id: &'a str,
    pub title: &'a str,
    pub icon_key: &'a str,
}
pub struct WindowIter<'a> {
    record: &'a LaunchRecord,
    index: usize,
    pos: usize,
}
impl<'a> Iterator for WindowIter<'a> {
    type Item = WindowView<'a>;
    fn next(&mut self) -> Option<Self::Item> {
        if self.index >= self.record.windows {
            return None;
        }
        let (v, end) = decode_window(&self.record.bytes, self.pos, self.record.version)?;
        self.pos = end;
        self.index = self.index.saturating_add(1);
        Some(v)
    }
}
pub struct SidebarIter<'a> {
    record: &'a LaunchRecord,
    index: usize,
    pos: usize,
}
impl<'a> Iterator for SidebarIter<'a> {
    type Item = SidebarView<'a>;
    fn next(&mut self) -> Option<Self::Item> {
        if self.index >= self.record.sidebar_rows {
            return None;
        }
        let (v, end) = decode_sidebar(&self.record.bytes, self.pos)?;
        self.pos = end;
        self.index = self.index.saturating_add(1);
        Some(v)
    }
}
pub struct TabIter<'a> {
    bytes: &'a [u8],
    pos: usize,
    left: usize,
}
impl<'a> Iterator for TabIter<'a> {
    type Item = &'a str;
    fn next(&mut self) -> Option<Self::Item> {
        if self.left == 0 {
            return None;
        }
        let mut p = Parser::at(self.bytes, self.pos);
        let text = p.str()?;
        self.pos = p.position();
        self.left = self.left.saturating_sub(1);
        Some(text)
    }
}

/// Which saved geometry the first frame uses: this launch record's, or the daemon launch
/// snapshot's.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GeometrySource {
    Record,
    Snapshot,
}

/// The newer of the launch record and the daemon launch snapshot, by their `written_at_ms`.
/// The record wins only when strictly newer and known (nonzero); a tie goes to the snapshot.
pub fn newer_launch_geometry(
    record_written_at_ms: u64,
    snapshot_written_at_ms: u64,
) -> GeometrySource {
    if record_written_at_ms != 0 && record_written_at_ms > snapshot_written_at_ms {
        GeometrySource::Record
    } else {
        GeometrySource::Snapshot
    }
}

/// Wall-clock Unix milliseconds, computed as the daemon launch snapshot computes its
/// `written_at_ms`.
pub fn unix_now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or_default()
}

fn frame_is_usable(f: Frame) -> bool {
    [f.x, f.y, f.width, f.height].iter().all(|n| n.is_finite()) && f.width > 0.0 && f.height > 0.0
}

pub fn write_atomic(path: impl AsRef<Path>, record: &LaunchRecordData) -> io::Result<()> {
    let bytes = encode(record).map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e))?;
    write_atomic_bytes(path.as_ref(), &bytes)
}

fn write_atomic_bytes(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent)?;
    let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos();
    let tmp = parent.join(format!(
        ".{}.{}.{}.tmp",
        path.file_name().and_then(|n| n.to_str()).unwrap_or("launch-record"),
        std::process::id(),
        stamp
    ));
    // A failed exclusive create owns no file; never remove another writer's temp.
    let mut f = OpenOptions::new().write(true).create_new(true).open(&tmp)?;
    let result: io::Result<()> = (|| {
        f.write_all(bytes)?;
        f.sync_all()?;
        fs::rename(&tmp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

fn encoded_len(r: &LaunchRecordData) -> Result<usize, &'static str> {
    if r.windows.len() > usize::from(u16::MAX) || r.sidebar_rows.len() > usize::from(u16::MAX) {
        return Err("too many records");
    }
    // Header (14) + socket len (2) + registry len (2) + written_at_ms (8) = 26.
    let mut total = 26usize
        .saturating_add(r.session_socket_path.len())
        .saturating_add(r.session_registry_id.len());
    for w in &r.windows {
        if w.visible_tab_ids.len() > usize::from(u16::MAX) {
            return Err("too many tabs");
        }
        total = total
            .saturating_add(WINDOW_MIN_BYTES)
            .saturating_add(w.id.len())
            .saturating_add(w.image_key.len())
            .saturating_add(w.visible_workspace_id.len());
        for tab in &w.visible_tab_ids {
            total = total.saturating_add(2).saturating_add(tab.len());
        }
        if total > MAX_BYTES {
            return Err("record exceeds 64 KiB");
        }
    }
    for s in &r.sidebar_rows {
        total = total
            .saturating_add(6)
            .saturating_add(s.id.len())
            .saturating_add(s.title.len())
            .saturating_add(s.icon_key.len());
        if total > MAX_BYTES {
            return Err("record exceeds 64 KiB");
        }
    }
    if total > MAX_BYTES {
        return Err("record exceeds 64 KiB");
    }
    Ok(total)
}

fn encode(r: &LaunchRecordData) -> Result<Vec<u8>, &'static str> {
    let exact = encoded_len(r)?;
    let mut o = Vec::with_capacity(exact);
    o.extend_from_slice(MAGIC);
    put_u16(&mut o, usize::from(FORMAT_VERSION))?;
    put_u16(&mut o, r.windows.len())?;
    put_u16(&mut o, r.sidebar_rows.len())?;
    for w in &r.windows {
        put_string(&mut o, &w.id)?;
        put_frame(&mut o, w.frame);
        o.extend_from_slice(&w.display_id.to_le_bytes());
        o.extend_from_slice(&w.background_rgba);
        o.extend_from_slice(&w.bar_rgba);
        put_string(&mut o, &w.image_key)?;
        o.extend_from_slice(&w.image_pixel_width.to_le_bytes());
        o.extend_from_slice(&w.image_pixel_height.to_le_bytes());
        o.extend_from_slice(&w.backing_scale.to_le_bytes());
        put_frame(&mut o, w.screen_frame);
        o.extend_from_slice(&[w.appearance, w.appearance_follows_system, w.fullscreen]);
        put_string(&mut o, &w.visible_workspace_id)?;
        put_u16(&mut o, w.visible_tab_ids.len())?;
        for t in &w.visible_tab_ids {
            put_string(&mut o, t)?;
        }
        o.extend_from_slice(&w.sidebar_width.to_le_bytes());
    }
    for s in &r.sidebar_rows {
        put_string(&mut o, &s.id)?;
        put_string(&mut o, &s.title)?;
        put_string(&mut o, &s.icon_key)?;
    }
    put_string(&mut o, &r.session_socket_path)?;
    put_string(&mut o, &r.session_registry_id)?;
    o.extend_from_slice(&r.written_at_ms.to_le_bytes());
    if o.len() > MAX_BYTES {
        return Err("record exceeds 64 KiB");
    }
    Ok(o)
}
fn put_frame(o: &mut Vec<u8>, f: Frame) {
    for n in [f.x, f.y, f.width, f.height] {
        o.extend_from_slice(&n.to_le_bytes());
    }
}
fn put_u16(o: &mut Vec<u8>, n: usize) -> Result<(), &'static str> {
    let val = u16::try_from(n).map_err(|_| "count exceeds u16")?;
    o.extend_from_slice(&val.to_le_bytes());
    Ok(())
}
fn put_string(o: &mut Vec<u8>, s: &str) -> Result<(), &'static str> {
    if s.len() > usize::from(u16::MAX) {
        return Err("string must be <= 65535 bytes");
    }
    if o.len().saturating_add(2).saturating_add(s.len()) > MAX_BYTES {
        return Err("record exceeds 64 KiB");
    }
    put_u16(o, s.len())?;
    o.extend_from_slice(s.as_bytes());
    Ok(())
}
struct Parser<'a> {
    b: &'a [u8],
    p: usize,
}
impl<'a> Parser<'a> {
    fn new(b: &'a [u8]) -> Self {
        Self { b, p: 0 }
    }
    fn at(b: &'a [u8], p: usize) -> Self {
        Self { b, p }
    }
    fn position(&self) -> usize {
        self.p
    }
    fn take(&mut self, n: usize) -> Option<&'a [u8]> {
        let e = self.p.checked_add(n)?;
        let v = self.b.get(self.p..e)?;
        self.p = e;
        Some(v)
    }
    fn u16(&mut self) -> Option<u16> {
        Some(u16::from_le_bytes(self.take(2)?.try_into().ok()?))
    }
    fn u32(&mut self) -> Option<u32> {
        Some(u32::from_le_bytes(self.take(4)?.try_into().ok()?))
    }
    fn u64(&mut self) -> Option<u64> {
        Some(u64::from_le_bytes(self.take(8)?.try_into().ok()?))
    }
    fn f64(&mut self) -> Option<f64> {
        Some(f64::from_le_bytes(self.take(8)?.try_into().ok()?))
    }
    fn frame(&mut self) -> Option<Frame> {
        Some(Frame { x: self.f64()?, y: self.f64()?, width: self.f64()?, height: self.f64()? })
    }
    fn string_span(&mut self) -> Option<(usize, usize)> {
        let n = usize::from(self.u16()?);
        let s = self.p;
        std::str::from_utf8(self.take(n)?).ok()?;
        Some((s, n))
    }
    fn str(&mut self) -> Option<&'a str> {
        let n = usize::from(self.u16()?);
        std::str::from_utf8(self.take(n)?).ok()
    }
    fn skip_span(&mut self) -> Option<()> {
        let n = usize::from(self.u16()?);
        self.take(n)?;
        Some(())
    }
}
fn parse_window(p: &mut Parser<'_>, version: u16) -> Option<()> {
    p.string_span()?;
    p.take(32 + 4 + 4 + 4)?;
    p.string_span()?;
    p.take(8)?;
    if version >= 2 {
        // Scale, screen frame, appearance, follows system, full screen.
        p.take(8 + 32 + 3)?;
    }
    p.string_span()?;
    let n = usize::from(p.u16()?);
    for _ in 0..n {
        p.string_span()?;
    }
    if version >= 3 {
        // Sidebar width.
        p.take(8)?;
    }
    Some(())
}
fn parse_sidebar(p: &mut Parser<'_>) -> Option<()> {
    p.string_span()?;
    p.string_span()?;
    p.string_span()?;
    Some(())
}
fn span_str(b: &[u8], (s, n): (usize, usize)) -> Option<&str> {
    let end = s.checked_add(n)?;
    std::str::from_utf8(b.get(s..end)?).ok()
}
fn decode_window(b: &[u8], start: usize, version: u16) -> Option<(WindowView<'_>, usize)> {
    let mut p = Parser::at(b, start);
    let id = p.str()?;
    let frame = p.frame()?;
    let display_id = p.u32()?;
    let bg: [u8; 4] = p.take(4)?.try_into().ok()?;
    let bar: [u8; 4] = p.take(4)?.try_into().ok()?;
    let img = p.str()?;
    let iw = p.u32()?;
    let ih = p.u32()?;
    // v1 stored an image path, not a key; it is never shown, so expose no key.
    let (image_key, backing_scale, screen_frame, flags) = if version >= 2 {
        let scale = p.f64()?;
        let screen = p.frame()?;
        let flags: [u8; 3] = p.take(3)?.try_into().ok()?;
        (img, scale, screen, flags)
    } else {
        ("", 0.0, Frame::default(), [0; 3])
    };
    let ws = p.str()?;
    let tabs = usize::from(p.u16()?);
    let ts = p.position();
    for _ in 0..tabs {
        p.skip_span()?;
    }
    let sidebar_width = if version >= 3 { p.f64()? } else { 0.0 };
    Some((
        WindowView {
            bytes: b,
            id,
            frame,
            display_id,
            background_rgba: bg,
            bar_rgba: bar,
            image_key,
            image_pixel_width: iw,
            image_pixel_height: ih,
            backing_scale,
            appearance: flags[0],
            appearance_follows_system: flags[1],
            fullscreen: flags[2],
            screen_frame,
            visible_workspace_id: ws,
            sidebar_width,
            tabs_start: ts,
            tabs,
        },
        p.position(),
    ))
}
fn decode_sidebar(b: &[u8], start: usize) -> Option<(SidebarView<'_>, usize)> {
    let mut p = Parser::at(b, start);
    let id = p.str()?;
    let title = p.str()?;
    let icon_key = p.str()?;
    Some((SidebarView { id, title, icon_key }, p.position()))
}
/// v2 fields follow the v1 fields so their offsets are unchanged.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct CmuxLaunchWindow {
    pub frame_x: f64,
    pub frame_y: f64,
    pub frame_width: f64,
    pub frame_height: f64,
    pub display_id: u32,
    pub background_rgba: [u8; 4],
    pub bar_rgba: [u8; 4],
    pub image_pixel_width: u32,
    pub image_pixel_height: u32,
    pub window_id: [c_char; 65],
    pub image_key: [c_char; 1025],
    pub backing_scale: f64,
    pub screen_frame_x: f64,
    pub screen_frame_y: f64,
    pub screen_frame_width: f64,
    pub screen_frame_height: f64,
    pub appearance: u8,
    pub appearance_follows_system: u8,
    pub fullscreen: u8,
}

/// v2 fields follow the v1 fields, and v3's `sidebar_width` the v2 fields, so earlier offsets
/// are unchanged.
#[repr(C)]
pub struct CmuxLaunchWindowInput {
    pub frame_x: f64,
    pub frame_y: f64,
    pub frame_width: f64,
    pub frame_height: f64,
    pub display_id: u32,
    pub background_rgba: [u8; 4],
    pub bar_rgba: [u8; 4],
    pub image_pixel_width: u32,
    pub image_pixel_height: u32,
    pub window_id: *const c_char,
    pub image_key: *const c_char,
    pub visible_workspace_id: *const c_char,
    pub visible_tab_ids: *const *const c_char,
    pub visible_tab_count: usize,
    pub backing_scale: f64,
    pub screen_frame_x: f64,
    pub screen_frame_y: f64,
    pub screen_frame_width: f64,
    pub screen_frame_height: f64,
    pub appearance: u8,
    pub appearance_follows_system: u8,
    pub fullscreen: u8,
    /// The window's sidebar width in points; 0 when unknown.
    pub sidebar_width: f64,
}

#[repr(C)]
pub struct CmuxLaunchSidebarInput {
    pub id: *const c_char,
    pub title: *const c_char,
    pub icon_key: *const c_char,
}

unsafe fn c_string<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(p).to_str().ok() }
}

/// Encodes FFI inputs directly into the bounded wire buffer without building
/// an intermediate `LaunchRecordData` / `Vec<WindowRecord>` / `String` tree.
unsafe fn encode_ffi(
    windows: *const CmuxLaunchWindowInput,
    window_count: usize,
    sidebars: *const CmuxLaunchSidebarInput,
    sidebar_count: usize,
    socket: *const c_char,
    registry: &str,
    written_at_ms: u64,
) -> Option<Vec<u8>> {
    // A window needs at least WINDOW_MIN_BYTES encoded bytes; a sidebar row needs six.
    // Reject impossible counts before allocating or dereferencing an array.
    if window_count > MAX_BYTES / WINDOW_MIN_BYTES
        || sidebar_count > MAX_BYTES / 6
        || (window_count != 0 && windows.is_null())
        || (sidebar_count != 0 && sidebars.is_null())
    {
        return None;
    }
    let socket = unsafe { c_string(socket)? };
    let est = 26usize
        .saturating_add(window_count.saturating_mul(WINDOW_MIN_BYTES))
        .saturating_add(sidebar_count.saturating_mul(32))
        .saturating_add(socket.len())
        .saturating_add(registry.len())
        .min(MAX_BYTES);
    let mut o = Vec::with_capacity(est);
    o.extend_from_slice(MAGIC);
    put_u16(&mut o, usize::from(FORMAT_VERSION)).ok()?;
    put_u16(&mut o, window_count).ok()?;
    put_u16(&mut o, sidebar_count).ok()?;
    for i in 0..window_count {
        let w = unsafe { &*windows.add(i) };
        let id = unsafe { c_string(w.window_id)? };
        let image_key = unsafe { c_string(w.image_key)? };
        let workspace = unsafe { c_string(w.visible_workspace_id)? };
        if w.visible_tab_count > MAX_BYTES / 2
            || (w.visible_tab_count != 0 && w.visible_tab_ids.is_null())
        {
            return None;
        }
        put_string(&mut o, id).ok()?;
        put_frame(
            &mut o,
            Frame { x: w.frame_x, y: w.frame_y, width: w.frame_width, height: w.frame_height },
        );
        o.extend_from_slice(&w.display_id.to_le_bytes());
        o.extend_from_slice(&w.background_rgba);
        o.extend_from_slice(&w.bar_rgba);
        put_string(&mut o, image_key).ok()?;
        o.extend_from_slice(&w.image_pixel_width.to_le_bytes());
        o.extend_from_slice(&w.image_pixel_height.to_le_bytes());
        o.extend_from_slice(&w.backing_scale.to_le_bytes());
        put_frame(
            &mut o,
            Frame {
                x: w.screen_frame_x,
                y: w.screen_frame_y,
                width: w.screen_frame_width,
                height: w.screen_frame_height,
            },
        );
        o.extend_from_slice(&[w.appearance, w.appearance_follows_system, w.fullscreen]);
        put_string(&mut o, workspace).ok()?;
        put_u16(&mut o, w.visible_tab_count).ok()?;
        for j in 0..w.visible_tab_count {
            let tab = unsafe { c_string(*w.visible_tab_ids.add(j))? };
            put_string(&mut o, tab).ok()?;
        }
        o.extend_from_slice(&w.sidebar_width.to_le_bytes());
        if o.len() > MAX_BYTES {
            return None;
        }
    }
    for i in 0..sidebar_count {
        let s = unsafe { &*sidebars.add(i) };
        put_string(&mut o, unsafe { c_string(s.id)? }).ok()?;
        put_string(&mut o, unsafe { c_string(s.title)? }).ok()?;
        put_string(&mut o, unsafe { c_string(s.icon_key)? }).ok()?;
    }
    put_string(&mut o, socket).ok()?;
    put_string(&mut o, registry).ok()?;
    o.extend_from_slice(&written_at_ms.to_le_bytes());
    if o.len() > MAX_BYTES {
        return None;
    }
    Some(o)
}

/// Writes a bounded launch record through the app FFI. Null pointers, invalid UTF-8,
/// impossible counts and records over 64 KiB return false without touching the destination.
/// `windows[0]` is the front window. It records no registry id and stamps `written_at_ms` now.
///
/// # Safety
/// Non-null pointers must reference readable, NUL-terminated strings or arrays
/// of the supplied lengths for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_launch_record_write(
    path: *const c_char,
    windows: *const CmuxLaunchWindowInput,
    window_count: usize,
    sidebars: *const CmuxLaunchSidebarInput,
    sidebar_count: usize,
    socket: *const c_char,
) -> bool {
    unsafe {
        cmux_launch_record_write_registry(
            path,
            windows,
            window_count,
            sidebars,
            sidebar_count,
            socket,
            c"".as_ptr(),
            unix_now_ms(),
        )
    }
}

/// `cmux_launch_record_write` that also records the daemon registry id the windows belong to
/// (`registry_id`, the handshake's): stage 0 draws no image of another session's windows. It
/// writes `written_at_ms` as given: wall-clock Unix milliseconds (`unix_now_ms`, the daemon
/// launch snapshot's clock) when the caller built the record; 0 means unknown.
///
/// # Safety
/// As `cmux_launch_record_write`; `registry_id` is a readable NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_launch_record_write_registry(
    path: *const c_char,
    windows: *const CmuxLaunchWindowInput,
    window_count: usize,
    sidebars: *const CmuxLaunchSidebarInput,
    sidebar_count: usize,
    socket: *const c_char,
    registry_id: *const c_char,
    written_at_ms: u64,
) -> bool {
    let (Some(path), Some(registry)) =
        (unsafe { c_string(path) }, unsafe { c_string(registry_id) })
    else {
        return false;
    };
    let Some(bytes) = (unsafe {
        encode_ffi(windows, window_count, sidebars, sidebar_count, socket, registry, written_at_ms)
    }) else {
        return false;
    };
    write_atomic_bytes(Path::new(path), &bytes).is_ok()
}
impl Default for CmuxLaunchWindow {
    fn default() -> Self {
        unsafe { std::mem::zeroed() }
    }
}
fn copy_c(dst: &mut [c_char], s: &str) {
    // The caller has validated capacity and embedded NULs.
    for (d, b) in dst.iter_mut().zip(s.bytes()) {
        *d = b as c_char;
    }
    if let Some(nul) = dst.get_mut(s.len()) {
        *nul = 0;
    }
}

fn window_fits_ffi(w: &WindowView<'_>) -> bool {
    w.id.len() < 65
        && w.image_key.len() < 1025
        && !w.id.contains('\0')
        && !w.image_key.contains('\0')
        && frame_is_usable(w.frame)
}

/// Fills `o` from `w`; false when a string does not fit or the frame is unusable.
fn fill_window(w: &WindowView<'_>, o: &mut CmuxLaunchWindow) -> bool {
    if !window_fits_ffi(w) {
        return false;
    }
    *o = CmuxLaunchWindow {
        frame_x: w.frame.x,
        frame_y: w.frame.y,
        frame_width: w.frame.width,
        frame_height: w.frame.height,
        display_id: w.display_id,
        background_rgba: w.background_rgba,
        bar_rgba: w.bar_rgba,
        image_pixel_width: w.image_pixel_width,
        image_pixel_height: w.image_pixel_height,
        backing_scale: w.backing_scale,
        screen_frame_x: w.screen_frame.x,
        screen_frame_y: w.screen_frame.y,
        screen_frame_width: w.screen_frame.width,
        screen_frame_height: w.screen_frame.height,
        appearance: w.appearance,
        appearance_follows_system: w.appearance_follows_system,
        fullscreen: w.fullscreen,
        ..Default::default()
    };
    copy_c(&mut o.window_id, w.id);
    copy_c(&mut o.image_key, w.image_key);
    true
}
unsafe fn read_at(path: *const c_char) -> Option<LaunchRecord> {
    LaunchRecord::read(unsafe { c_string(path)? })
}
/// Returns false with a zeroed output when the record is unusable.
///
/// # Safety
/// `out`, if non-null, must be writable and aligned. `path`, if non-null,
/// must point to a readable NUL-terminated string for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_launch_record_front_window(
    path: *const c_char,
    out: *mut CmuxLaunchWindow,
) -> bool {
    if out.is_null() {
        return false;
    }
    let o = unsafe { &mut *out };
    *o = CmuxLaunchWindow::default();
    let Some(record) = (unsafe { read_at(path) }) else { return false };
    let Some(w) = record.front_window() else { return false };
    if !fill_window(&w, o) {
        *o = CmuxLaunchWindow::default();
        return false;
    }
    true
}
/// Returns the record's window count and fills the first `min(count, cap)`
/// entries, front window first. Returns 0 when the record or any window is
/// unusable, with the entries it wrote zeroed.
///
/// # Safety
/// `out` must be writable for `cap` entries unless `cap` is 0. `path`, if
/// non-null, must point to a readable NUL-terminated string for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_launch_record_windows(
    path: *const c_char,
    out: *mut CmuxLaunchWindow,
    cap: usize,
) -> usize {
    if cap != 0 && out.is_null() {
        return 0;
    }
    let Some(record) = (unsafe { read_at(path) }) else { return 0 };
    let count = record.window_count();
    let filled = cap.min(count);
    let out = if filled == 0 {
        &mut [][..]
    } else {
        unsafe { std::slice::from_raw_parts_mut(out, filled) }
    };
    for (i, w) in record.windows().enumerate() {
        if let Some(slot) = out.get_mut(i) {
            if !fill_window(&w, slot) {
                out.fill(CmuxLaunchWindow::default());
                return 0;
            }
        } else if !window_fits_ffi(&w) {
            out.fill(CmuxLaunchWindow::default());
            return 0;
        }
    }
    count
}
#[cfg(test)]
#[path = "tests.rs"]
mod tests;
