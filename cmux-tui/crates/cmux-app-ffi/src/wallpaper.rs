//! C ABI of cmux-wallpaper (`include/cmux_wallpaper_ffi.h`), live wallpapers
//! (plans/cmux-next/live-wallpapers.md): first-party set (Metal translated at build),
//! manifest check, scheduler, `Frame` packer, pointer smoothing, trail.
//! `BackdropLiveView` keeps only layer, display link, events. Motion scenes
//! (plans/cmux-next/motion-scenes.md): `cmux_wallpaper_scene_*` packs the
//! 2048-byte Scene block and reports rest. No panic crosses (`catch_unwind`);
//! nulls get defined values.

use cmux_wallpaper::frame::{ActivityState, FrameInput, PointerState};
use cmux_wallpaper::schedule::{Decision, ScheduleInput};
use cmux_wallpaper::{Manifest, Player, SCENE_FLOATS, TrailPoint, TrailState};
use std::ffi::{CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};

/// Bump on any header change. 6: `cmux_wallpaper_scene_*`, `at_rest`, hold 13.
const ABI_VERSION: u32 = 6;

/// Frame uniform floats (4 bytes); size buffers from this.
pub const CMUX_WALLPAPER_FRAME_FLOATS: usize = 108;
/// Points in a `CmuxWallpaperTrail`, and rows in `Frame.trail`.
pub const CMUX_WALLPAPER_TRAIL_POINTS: usize = 16;
/// Floats `cmux_wallpaper_trail_rows` writes: 4 per point (x, y, age, valid).
pub const CMUX_WALLPAPER_TRAIL_FLOATS: usize = 64;

// The header's numbers are cmux-wallpaper's: a mismatch does not compile.
const _: () = assert!(CMUX_WALLPAPER_FRAME_FLOATS == cmux_wallpaper::FRAME_FLOATS);
const _: () = assert!(CMUX_WALLPAPER_TRAIL_POINTS == cmux_wallpaper::TRAIL_POINTS);
const _: () = assert!(CMUX_WALLPAPER_TRAIL_FLOATS == CMUX_WALLPAPER_TRAIL_POINTS * 4);

/// Free with `cmux_wallpaper_manifest_result_free`. Ok: `json` with optional
/// keys filled; else `error` and JSON `pointer` ("" whole doc).
#[repr(C)]
#[derive(Debug)]
pub struct CmuxWallpaperManifestResult {
    pub ok: bool,
    pub json: *mut c_char,
    pub error: *mut c_char,
    pub pointer: *mut c_char,
}

/// What the host knows when it asks the scheduler (`ScheduleInput`).
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct CmuxWallpaperScheduleInput {
    /// Seconds since the last key press in the window, size or theme change.
    pub seconds_since_activity: f64,
    /// Seconds since the pointer last moved over the window.
    pub seconds_since_pointer: f64,
    /// Since an agent's last output/state change.
    pub seconds_since_agent_event: f64,
    /// `appearance.liveWallpaperFrameRate` (15, 30, 60); 0 means 30.
    pub settings_fps_cap: u32,
    /// The manifest's `fps`.
    pub manifest_fps: u32,
    /// GPU frames over 4 ms in a row (`cmux_wallpaper_gpu_strikes`).
    pub gpu_strikes: u32,
    /// The backing scale the view draws at now (starts at the manifest's `scale`).
    pub scale: f32,
    /// The window is on screen (not occluded).
    pub visible: bool,
    /// `BackdropCoverage`: nearly all covered, and resting.
    pub coverage_resting: bool,
    pub minimized: bool,
    pub app_hidden: bool,
    pub screens_asleep: bool,
    pub session_inactive: bool,
    pub low_power: bool,
    /// Thermal state serious or critical.
    pub thermal_serious: bool,
    pub reduce_motion: bool,
    pub animations_off: bool,
    /// The manifest's `interactive`.
    pub interactive: bool,
    /// The manifest's `agents`.
    pub agents: bool,
    /// The view has drawn at least one frame.
    pub has_frame: bool,
    /// The manifest's `idle_after` in seconds; 0 means the default (20).
    pub idle_after_s: f64,
    /// Scene at rest; false for programs.
    pub at_rest: bool,
}

/// `run` false: hold (stop link) for `hold_reason`: 1 occluded, 2 covered,
/// 3 minimized, 4 hidden, 5 screens asleep, 6 inactive, 7 Low Power, 8 thermal,
/// 9 Reduce Motion, 10 animations off, 11 too heavy (mark in picker), 12 idle,
/// 13 scene at rest (re-ask after `cmux_wallpaper_scene_evaluate`); `draw_one`:
/// one frame first. `run` true: every `interval_s` (`fps`) at `scale`, reason 0.
/// Scale changed: zero strikes.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct CmuxWallpaperDecision {
    pub interval_s: f64,
    pub scale: f32,
    pub fps: u32,
    pub run: bool,
    pub draw_one: bool,
    pub hold_reason: u8,
}

/// `FrameInput` for `cmux_wallpaper_frame_pack`. Colors linear
/// (`cmux_wallpaper_srgb_to_linear`); non-finite become 0.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct CmuxWallpaperFrameInput {
    /// Seconds since shown (continues across holds).
    pub time: f32,
    /// Seconds since the last frame.
    pub delta: f32,
    pub frame_number: f32,
    /// Backdrop size in rendered pixels.
    pub width: f32,
    pub height: f32,
    pub backing_scale: f32,
    /// 0..1, per window.
    pub seed: f32,
    /// Backing pixels, top left origin (`CmuxWallpaperPointer.x`, `.y`).
    pub pointer_x: f32,
    pub pointer_y: f32,
    /// Backing pixels per second, smoothed (`CmuxWallpaperPointer.vx`, `.vy`).
    pub velocity_x: f32,
    pub velocity_y: f32,
    /// 0..1, eased (`CmuxWallpaperPointer.presence`).
    pub presence: f32,
    /// `cmux_wallpaper_pointer_since_moved`.
    pub since_moved: f32,
    /// 0..1, eased (`CmuxWallpaperActivity.level`).
    pub activity: f32,
    /// `cmux_wallpaper_activity_since_event`.
    pub since_agent_event: f32,
    /// `CmuxWallpaperActivity.count`.
    pub agent_events: f32,
    /// Tritone grade 0..1 (`appearance.liveWallpaperGrade`): dark ink/paper→accent→light.
    pub grade: f32,
    pub ink: [f32; 3],
    pub paper: [f32; 3],
    pub accent: [f32; 3],
    /// The manifest's params in order, then 0.
    pub params: [f32; 8],
    /// A still (thumbnail, light field, cover), not a live frame.
    pub still: bool,
    pub button_down: bool,
    /// Dark appearance.
    pub dark: bool,
    /// From `cmux_wallpaper_trail_rows`: (x, y, age, valid), newest first.
    pub trail: [f32; CMUX_WALLPAPER_TRAIL_FLOATS],
}

impl Default for CmuxWallpaperFrameInput {
    fn default() -> Self {
        Self {
            time: 0.0,
            delta: 0.0,
            frame_number: 0.0,
            width: 0.0,
            height: 0.0,
            backing_scale: 0.0,
            seed: 0.0,
            pointer_x: 0.0,
            pointer_y: 0.0,
            velocity_x: 0.0,
            velocity_y: 0.0,
            presence: 0.0,
            since_moved: 0.0,
            activity: 0.0,
            since_agent_event: 0.0,
            agent_events: 0.0,
            grade: 0.0,
            ink: [0.0; 3],
            paper: [0.0; 3],
            accent: [0.0; 3],
            params: [0.0; 8],
            still: false,
            button_down: false,
            dark: false,
            trail: [0.0; CMUX_WALLPAPER_TRAIL_FLOATS],
        }
    }
}

/// `TrailState` ring, newest first. Zero (or `cmux_wallpaper_trail_reset`) once;
/// `update` per move (as `cmux_wallpaper_pointer_update`), `rows` per frame.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct CmuxWallpaperTrail {
    /// Seconds, the host's monotonic clock.
    pub t: [f64; CMUX_WALLPAPER_TRAIL_POINTS],
    pub x: [f32; CMUX_WALLPAPER_TRAIL_POINTS],
    pub y: [f32; CMUX_WALLPAPER_TRAIL_POINTS],
    /// Points set, 0..=`CMUX_WALLPAPER_TRAIL_POINTS`.
    pub len: u32,
}

impl From<&CmuxWallpaperTrail> for TrailState {
    fn from(c: &CmuxWallpaperTrail) -> Self {
        let mut s = Self {
            len: usize::try_from(c.len).unwrap_or(usize::MAX).min(CMUX_WALLPAPER_TRAIL_POINTS),
            ..Self::default()
        };
        for (i, p) in s.points.iter_mut().enumerate() {
            let (Some(&t), Some(&x), Some(&y)) = (c.t.get(i), c.x.get(i), c.y.get(i)) else {
                continue;
            };
            *p = TrailPoint { x, y, t };
        }
        s
    }
}

impl From<&TrailState> for CmuxWallpaperTrail {
    fn from(s: &TrailState) -> Self {
        Self {
            t: s.points.map(|p| p.t),
            x: s.points.map(|p| p.x),
            y: s.points.map(|p| p.y),
            len: u32::try_from(s.len.min(CMUX_WALLPAPER_TRAIL_POINTS)).unwrap_or(0),
        }
    }
}

/// `PointerState`: zero (`cmux_wallpaper_pointer_reset`) once; `update` per move,
/// `leave` on exit, `advance` per frame; `CACurrentMediaTime`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct CmuxWallpaperPointer {
    pub last_sample: f64,
    pub last_advance: f64,
    pub x: f32,
    pub y: f32,
    pub vx: f32,
    pub vy: f32,
    pub presence: f32,
    pub inside: bool,
    pub has_sample: bool,
}

impl From<CmuxWallpaperPointer> for PointerState {
    fn from(p: CmuxWallpaperPointer) -> Self {
        Self {
            x: p.x,
            y: p.y,
            vx: p.vx,
            vy: p.vy,
            presence: p.presence,
            inside: p.inside,
            last_sample: p.last_sample,
            last_advance: p.last_advance,
            has_sample: p.has_sample,
        }
    }
}

impl From<PointerState> for CmuxWallpaperPointer {
    fn from(p: PointerState) -> Self {
        Self {
            last_sample: p.last_sample,
            last_advance: p.last_advance,
            x: p.x,
            y: p.y,
            vx: p.vx,
            vy: p.vy,
            presence: p.presence,
            inside: p.inside,
            has_sample: p.has_sample,
        }
    }
}

impl From<&CmuxWallpaperFrameInput> for FrameInput {
    fn from(i: &CmuxWallpaperFrameInput) -> Self {
        Self {
            time: i.time,
            delta: i.delta,
            frame_number: i.frame_number,
            still: i.still,
            width: i.width,
            height: i.height,
            backing_scale: i.backing_scale,
            seed: i.seed,
            pointer_x: i.pointer_x,
            pointer_y: i.pointer_y,
            velocity_x: i.velocity_x,
            velocity_y: i.velocity_y,
            presence: i.presence,
            since_moved: i.since_moved,
            activity: i.activity,
            since_agent_event: i.since_agent_event,
            agent_events: i.agent_events,
            grade: i.grade,
            button_down: i.button_down,
            dark: i.dark,
            ink: i.ink,
            paper: i.paper,
            accent: i.accent,
            params: i.params,
            trail: std::array::from_fn(|r| {
                let at = |c: usize| i.trail.get(r * 4 + c).copied().unwrap_or(0.0);
                [at(0), at(1), at(2), at(3)]
            }),
        }
    }
}

impl From<&CmuxWallpaperScheduleInput> for ScheduleInput {
    fn from(i: &CmuxWallpaperScheduleInput) -> Self {
        Self {
            visible: i.visible,
            coverage_resting: i.coverage_resting,
            minimized: i.minimized,
            app_hidden: i.app_hidden,
            screens_asleep: i.screens_asleep,
            session_inactive: i.session_inactive,
            low_power: i.low_power,
            thermal_serious: i.thermal_serious,
            reduce_motion: i.reduce_motion,
            animations_off: i.animations_off,
            seconds_since_activity: i.seconds_since_activity,
            seconds_since_pointer: i.seconds_since_pointer,
            seconds_since_agent_event: i.seconds_since_agent_event,
            interactive: i.interactive,
            agents: i.agents,
            settings_fps_cap: i.settings_fps_cap,
            manifest_fps: i.manifest_fps,
            gpu_strikes: i.gpu_strikes,
            scale: i.scale,
            has_frame: i.has_frame,
            idle_after_s: i.idle_after_s,
            at_rest: i.at_rest,
        }
    }
}

fn owned(s: &str) -> *mut c_char {
    let bytes: Vec<u8> = s.bytes().filter(|b| *b != 0).collect();
    CString::new(bytes).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

fn release(p: *mut c_char) {
    if !p.is_null() {
        // SAFETY: every non-null string in a result came from `owned` (CString::into_raw)
        // and is released once, by the result's free function.
        drop(unsafe { CString::from_raw(p) });
    }
}

/// # Safety
/// `ptr` is null or has `len` readable bytes.
unsafe fn bytes<'a>(ptr: *const u8, len: usize) -> &'a [u8] {
    if ptr.is_null() || len == 0 {
        &[]
    } else {
        // SAFETY: non-null and `len` readable bytes per the caller's contract.
        unsafe { std::slice::from_raw_parts(ptr, len) }
    }
}

/// The ABI version this library implements.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_wallpaper_abi_version() -> u32 {
    ABI_VERSION
}

/// Shipped set size, sorted by id; excludes `smoke` test sample.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_wallpaper_first_party_count() -> usize {
    cmux_wallpaper::first_party().len()
}

fn static_text(text: Option<&'static str>, len: *mut usize) -> *const u8 {
    let text = text.unwrap_or("");
    if !len.is_null() {
        // SAFETY: `len` is non-null and writable per the callers' contracts.
        unsafe { len.write(text.len()) };
    }
    if text.is_empty() { std::ptr::null() } else { text.as_ptr() }
}

/// Static UTF-8 (no NUL), length in `*len`; null and 0 past the count.
/// # Safety
/// `len`: null or writable `size_t`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_first_party_manifest_json(
    index: usize,
    len: *mut usize,
) -> *const u8 {
    static_text(cmux_wallpaper::first_party_at(index).map(|w| w.manifest_json), len)
}

/// `wallpaper.wgsl`, ditto.
/// # Safety
/// `len`: null or writable `size_t`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_first_party_source(
    index: usize,
    len: *mut usize,
) -> *const u8 {
    static_text(cmux_wallpaper::first_party_at(index).map(|w| w.source), len)
}

/// `vertex vs_main` (3-vertex full-screen), `fragment fs_main`, prebuilt MSL 2.1;
/// Frame (`CMUX_WALLPAPER_FRAME_FLOATS`) at buffer 0. Static, as above.
/// # Safety
/// `len`: null or writable `size_t`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_first_party_msl(
    index: usize,
    len: *mut usize,
) -> *const u8 {
    static_text(cmux_wallpaper::first_party_at(index).map(|w| w.msl), len)
}

fn manifest_result(json: &[u8]) -> CmuxWallpaperManifestResult {
    match Manifest::parse(json) {
        Ok(m) => CmuxWallpaperManifestResult {
            ok: true,
            json: owned(&m.to_json().to_string()),
            error: std::ptr::null_mut(),
            pointer: std::ptr::null_mut(),
        },
        Err(e) => CmuxWallpaperManifestResult {
            ok: false,
            json: std::ptr::null_mut(),
            error: owned(&e.message),
            pointer: owned(&e.pointer),
        },
    }
}

/// Free: `cmux_wallpaper_manifest_result_free`.
/// # Safety
/// `json`: null or `len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_validate_manifest(
    json: *const u8,
    len: usize,
) -> *mut CmuxWallpaperManifestResult {
    // SAFETY: per this function's contract.
    let json = unsafe { bytes(json, len) };
    let result = catch_unwind(AssertUnwindSafe(|| manifest_result(json))).unwrap_or_else(|_| {
        CmuxWallpaperManifestResult {
            ok: false,
            json: std::ptr::null_mut(),
            error: owned("the manifest check failed"),
            pointer: owned(""),
        }
    });
    Box::into_raw(Box::new(result))
}

/// # Safety
/// `result`: null or an unfreed `cmux_wallpaper_validate_manifest` result.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_manifest_result_free(
    result: *mut CmuxWallpaperManifestResult,
) {
    if result.is_null() {
        return;
    }
    // SAFETY: `result` came from Box::into_raw in cmux_wallpaper_validate_manifest and is freed once.
    let r = unsafe { Box::from_raw(result) };
    release(r.json);
    release(r.error);
    release(r.pointer);
}

/// Whether/how it draws (spec "When it draws"); ask per event and frame.
/// # Safety
/// `input`: null (occluded) or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_schedule(
    input: *const CmuxWallpaperScheduleInput,
) -> CmuxWallpaperDecision {
    let held = |reason: u8, draw_one: bool, scale: f32| CmuxWallpaperDecision {
        interval_s: 0.0,
        scale,
        fps: 0,
        run: false,
        draw_one,
        hold_reason: reason,
    };
    if input.is_null() {
        return held(1, false, 1.0);
    }
    // SAFETY: non-null and valid per this function's contract.
    let input = ScheduleInput::from(unsafe { &*input });
    match cmux_wallpaper::schedule(&input) {
        Decision::Hold { reason, draw_one, scale } => held(reason as u8, draw_one, scale),
        Decision::Run { fps, interval_s, scale } => CmuxWallpaperDecision {
            interval_s,
            scale,
            fps,
            run: true,
            draw_one: false,
            hold_reason: 0,
        },
    }
}

/// `strikes`+1 if `gpu_ms` > 4, else 0; NaN/negative: unchanged.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_wallpaper_gpu_strikes(strikes: u32, gpu_ms: f32) -> u32 {
    cmux_wallpaper::gpu_strikes(strikes, gpu_ms)
}

/// Frame uniform floats; hosts size buffers from this, so a grown Frame can't overrun.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_wallpaper_frame_floats() -> usize {
    CMUX_WALLPAPER_FRAME_FLOATS
}

/// Packs the Frame into `out`; false, no write, if either is null.
/// # Safety
/// `input`: null or valid; `out`: null or `CMUX_WALLPAPER_FRAME_FLOATS` floats.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_frame_pack(
    input: *const CmuxWallpaperFrameInput,
    out: *mut f32,
) -> bool {
    if input.is_null() || out.is_null() {
        return false;
    }
    // SAFETY: non-null and valid per this function's contract.
    let floats: [f32; CMUX_WALLPAPER_FRAME_FLOATS] =
        cmux_wallpaper::pack_frame(&FrameInput::from(unsafe { &*input }));
    // SAFETY: `out` has room for CMUX_WALLPAPER_FRAME_FLOATS floats per this function's contract.
    unsafe { std::ptr::copy_nonoverlapping(floats.as_ptr(), out, CMUX_WALLPAPER_FRAME_FLOATS) };
    true
}

/// One sRGB channel (0..1) in linear light, for the theme colors.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_wallpaper_srgb_to_linear(c: f32) -> f32 {
    cmux_wallpaper::srgb_to_linear(c)
}

fn with_pointer(state: *mut CmuxWallpaperPointer, f: impl FnOnce(&mut PointerState)) {
    if state.is_null() {
        return;
    }
    // SAFETY: callers pass `state` from their own contract: null (handled) or valid and writable.
    let s = unsafe { &mut *state };
    let mut p = PointerState::from(*s);
    f(&mut p);
    *s = p.into();
}

/// Unsampled, outside.
/// # Safety
/// `state`: null or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_pointer_reset(state: *mut CmuxWallpaperPointer) {
    if state.is_null() {
        return;
    }
    // A write, never a read: the storage may be uninitialized (this call stands in for zeroing
    // the struct), and reading it first would read uninitialized `bool`s.
    // SAFETY: `state` is non-null and points to writable `CmuxWallpaperPointer` storage (contract above).
    unsafe { state.write(PointerState::default().into()) };
}

/// Move to (`x`,`y`) px (top-left origin) at `t` s; presence → 1.
/// # Safety
/// `state`: null or valid, writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_pointer_update(
    state: *mut CmuxWallpaperPointer,
    x: f32,
    y: f32,
    t: f64,
) {
    with_pointer(state, |p| p.moved(x, y, t));
}

/// Presence → 0.
/// # Safety
/// `state`: null or valid, writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_pointer_leave(state: *mut CmuxWallpaperPointer) {
    with_pointer(state, PointerState::left);
}

/// Per drawn frame.
/// # Safety
/// `state`: null or valid, writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_pointer_advance(state: *mut CmuxWallpaperPointer, t: f64) {
    with_pointer(state, |p| p.advance(t));
}

/// `Frame.presence.y`; 10000 cap (never moved or null).
/// # Safety
/// `state`: null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_pointer_since_moved(
    state: *const CmuxWallpaperPointer,
    t: f64,
) -> f32 {
    if state.is_null() {
        return cmux_wallpaper::frame::MAX_SINCE_MOVED;
    }
    // SAFETY: non-null and valid per this function's contract.
    PointerState::from(unsafe { *state }).since_moved(t)
}

/// Needs no frames: presence at target, velocity 0. True for null.
/// # Safety
/// `state`: null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_pointer_settled(
    state: *const CmuxWallpaperPointer,
) -> bool {
    if state.is_null() {
        return true;
    }
    // SAFETY: non-null and valid per this function's contract.
    PointerState::from(unsafe { *state }).settled()
}

/// # Safety
/// `state`: null or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_trail_reset(state: *mut CmuxWallpaperTrail) {
    if state.is_null() {
        return;
    }
    // SAFETY: non-null and writable per this function's contract.
    unsafe { state.write(CmuxWallpaperTrail::default()) };
}

/// As `cmux_wallpaper_pointer_update`; head follows; 50+ ms past the last
/// commit adds one; NaN/inf ignored.
/// # Safety
/// `state`: null or valid, writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_trail_update(
    state: *mut CmuxWallpaperTrail,
    x: f32,
    y: f32,
    t: f64,
) {
    if state.is_null() {
        return;
    }
    // SAFETY: non-null, valid and writable per this function's contract.
    let s = unsafe { &mut *state };
    let mut trail = TrailState::from(&*s);
    trail.moved(x, y, t);
    *s = CmuxWallpaperTrail::from(&trail);
}

/// `Frame.trail` at `now`: (x, y, age s, valid 0/1), newest first; x, y times
/// `scale` (to rendered px). Unset or >1 s old: zeros. False if a pointer is null.
/// # Safety
/// `state`: null or valid; `out`: null or `CMUX_WALLPAPER_TRAIL_FLOATS` floats.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_trail_rows(
    state: *const CmuxWallpaperTrail,
    now: f64,
    scale: f32,
    out: *mut f32,
) -> bool {
    if state.is_null() || out.is_null() {
        return false;
    }
    // SAFETY: non-null and valid per this function's contract.
    let rows = TrailState::from(unsafe { &*state }).rows(now, scale);
    let mut flat = [0.0f32; CMUX_WALLPAPER_TRAIL_FLOATS];
    for (slot, v) in flat.iter_mut().zip(rows.iter().flatten()) {
        *slot = *v;
    }
    // SAFETY: `out` has room for CMUX_WALLPAPER_TRAIL_FLOATS floats per this function's contract.
    unsafe { std::ptr::copy_nonoverlapping(flat.as_ptr(), out, CMUX_WALLPAPER_TRAIL_FLOATS) };
    true
}

/// `ActivityState`: zero (`cmux_wallpaper_activity_reset`) once; `event` on agent
/// output/state change, `advance` per frame; pointer's clock.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct CmuxWallpaperActivity {
    pub last_event: f64,
    pub last_advance: f64,
    /// 0..1, eased: `Frame.activity.x`.
    pub level: f32,
    /// Counted events, mod 1024: `Frame.activity.z`.
    pub count: u16,
    pub has_event: bool,
}

impl From<CmuxWallpaperActivity> for ActivityState {
    fn from(a: CmuxWallpaperActivity) -> Self {
        Self {
            level: a.level,
            count: a.count,
            last_event: a.last_event,
            last_advance: a.last_advance,
            has_event: a.has_event,
        }
    }
}

impl From<ActivityState> for CmuxWallpaperActivity {
    fn from(a: ActivityState) -> Self {
        Self {
            last_event: a.last_event,
            last_advance: a.last_advance,
            level: a.level,
            count: a.count,
            has_event: a.has_event,
        }
    }
}

fn with_activity(state: *mut CmuxWallpaperActivity, f: impl FnOnce(&mut ActivityState)) {
    if state.is_null() {
        return;
    }
    // SAFETY: callers pass `state` from their own contract: null (handled) or valid and writable.
    let s = unsafe { &mut *state };
    let mut a = ActivityState::from(*s);
    f(&mut a);
    *s = a.into();
}

/// # Safety
/// `state`: null or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_activity_reset(state: *mut CmuxWallpaperActivity) {
    with_activity(state, |a| *a = ActivityState::default());
}

/// Raises level; counts if >0.4 s after the last count (bursts once).
/// # Safety
/// `state`: null or valid, writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_activity_event(state: *mut CmuxWallpaperActivity, t: f64) {
    with_activity(state, |a| a.event(t));
}

/// Decay; per frame.
/// # Safety
/// `state`: null or valid, writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_activity_advance(
    state: *mut CmuxWallpaperActivity,
    t: f64,
) {
    with_activity(state, |a| a.advance(t));
}

/// `Frame.activity.y`, scheduler's `seconds_since_agent_event`; 10000 cap (none/null).
/// # Safety
/// `state`: null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_activity_since_event(
    state: *const CmuxWallpaperActivity,
    t: f64,
) -> f32 {
    if state.is_null() {
        return cmux_wallpaper::frame::MAX_SINCE_MOVED;
    }
    // SAFETY: non-null and valid per this function's contract.
    ActivityState::from(unsafe { *state }).since_event(t)
}

/// Needs no frames at `t`: level 0, 4 s flash over; true for null.
/// # Safety
/// `state`: null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_activity_settled(
    state: *const CmuxWallpaperActivity,
    t: f64,
) -> bool {
    if state.is_null() {
        return true;
    }
    // SAFETY: non-null and valid per this function's contract.
    ActivityState::from(unsafe { *state }).settled(t)
}

// MARK: Motion scenes (plans/cmux-next/motion-scenes.md)

/// One backdrop's scene (keyframes, physics); freed by `cmux_wallpaper_scene_free`.
/// Not thread-safe: use from the view's main thread.
#[derive(Debug)]
pub struct CmuxWallpaperScene {
    player: Player,
}

fn scene_from(manifest_json: &[u8], scene: &[u8]) -> Result<CmuxWallpaperScene, String> {
    let manifest = Manifest::parse(manifest_json).map_err(|e| pointed(&e.pointer, &e.message))?;
    if manifest.scene.is_none() && manifest.lottie.is_none() {
        return Err("the wallpaper names no scene or lottie file".to_string());
    }
    let scene = cmux_wallpaper::scene::load(&manifest, scene)
        .map_err(|e| pointed(&e.pointer, &format!("scene: {}", e.message)))?;
    Ok(CmuxWallpaperScene { player: Player::new(scene) })
}

fn pointed(pointer: &str, message: &str) -> String {
    if pointer.is_empty() { message.to_string() } else { format!("{pointer}: {message}") }
}

fn set_error(error: *mut *mut c_char, text: &str) {
    if !error.is_null() {
        // SAFETY: `error` is non-null and writable per the callers' contracts.
        unsafe { error.write(owned(text)) };
    }
}

/// `scene`/`lottie` player; null if refused, `*error` = "JSON pointer: message" (free:
/// `cmux_wallpaper_string_free`), else null. Free: `cmux_wallpaper_scene_free`.
/// # Safety
/// `manifest_json`, `scene`: null or readable; `error`: null or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_scene_new(
    manifest_json: *const u8,
    manifest_len: usize,
    scene: *const u8,
    scene_len: usize,
    error: *mut *mut c_char,
) -> *mut CmuxWallpaperScene {
    // SAFETY: per this function's contract.
    let (manifest_json, scene) =
        unsafe { (bytes(manifest_json, manifest_len), bytes(scene, scene_len)) };
    if !error.is_null() {
        // SAFETY: `error` is non-null and writable per this function's contract.
        unsafe { error.write(std::ptr::null_mut()) };
    }
    match catch_unwind(AssertUnwindSafe(|| scene_from(manifest_json, scene))) {
        Ok(Ok(s)) => Box::into_raw(Box::new(s)),
        Ok(Err(why)) => {
            set_error(error, &why);
            std::ptr::null_mut()
        }
        Err(_) => {
            set_error(error, "the scene check failed");
            std::ptr::null_mut()
        }
    }
}

/// Embedded first-party `index`'s player; null if not a scene or out of range.
/// Free with `cmux_wallpaper_scene_free`.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_wallpaper_scene_new_first_party(index: usize) -> *mut CmuxWallpaperScene {
    let Some(w) = cmux_wallpaper::first_party_at(index) else { return std::ptr::null_mut() };
    let Some(scene) = w.scene_json else { return std::ptr::null_mut() };
    match catch_unwind(AssertUnwindSafe(|| {
        scene_from(w.manifest_json.as_bytes(), scene.as_bytes())
    })) {
        Ok(Ok(s)) => Box::into_raw(Box::new(s)),
        _ => std::ptr::null_mut(),
    }
}

/// # Safety
/// Null or unfreed `cmux_wallpaper_scene_new*` result.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_scene_free(scene: *mut CmuxWallpaperScene) {
    if !scene.is_null() {
        // SAFETY: `scene` came from Box::into_raw in cmux_wallpaper_scene_new* and is freed once.
        drop(unsafe { Box::from_raw(scene) });
    }
}

/// For `cmux_wallpaper_scene_new`'s `error`.
/// # Safety
/// Null or such, unfreed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_string_free(text: *mut c_char) {
    release(text);
}

/// 512 Scene floats (fragment buffer 1); size the buffer from this.
#[unsafe(no_mangle)]
pub extern "C" fn cmux_wallpaper_scene_floats() -> u32 {
    u32::try_from(SCENE_FLOATS).unwrap_or(0)
}

/// Steps physics to `now` (pointer's clock, a double: exact fixed step for hours) and
/// writes the Scene block to `out`. Per drawn frame, with `cmux_wallpaper_frame_pack`'s
/// `input`; at rest, also per press, release, move (button edges and drag wakes are
/// seen only here), then re-ask `cmux_wallpaper_scene_at_rest`. False if a pointer is
/// null or `out_len` is short.
/// # Safety
/// `scene`: null or live, one thread; `input`: null or valid; `out`: null or `out_len` floats.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_scene_evaluate(
    scene: *mut CmuxWallpaperScene,
    input: *const CmuxWallpaperFrameInput,
    now: f64,
    out: *mut f32,
    out_len: usize,
) -> bool {
    if scene.is_null() || input.is_null() || out.is_null() || out_len < SCENE_FLOATS {
        return false;
    }
    // SAFETY: non-null and valid per this function's contract; no other reference to them lives.
    let (scene, input) = unsafe { (&mut *scene, FrameInput::from(&*input)) };
    let mut block = [0.0_f32; SCENE_FLOATS];
    let ok = catch_unwind(AssertUnwindSafe(|| scene.player.evaluate_at(&input, now, &mut block)))
        .is_ok();
    if ok {
        // SAFETY: `out` has room for `out_len` >= SCENE_FLOATS floats per this function's contract.
        unsafe { std::ptr::copy_nonoverlapping(block.as_ptr(), out, SCENE_FLOATS) };
    }
    ok
}

/// No keyframes, physics asleep: `at_rest`. Null: true.
/// # Safety
/// `scene`: null or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_scene_at_rest(scene: *const CmuxWallpaperScene) -> bool {
    if scene.is_null() {
        return true;
    }
    // SAFETY: non-null and live per this function's contract.
    unsafe { &*scene }.player.at_rest()
}

/// Uses `badge` (avatar): bind at fragment texture 0.
/// # Safety
/// `scene`: null or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_scene_has_image(scene: *const CmuxWallpaperScene) -> bool {
    if scene.is_null() {
        return false;
    }
    // SAFETY: non-null and live per this function's contract.
    unsafe { &*scene }.player.scene().image().is_some()
}

/// Prebuilt MSL 2.1 drawing every scene: `vertex vs_main`, `fragment fs_main`; Frame
/// at buffer 0; fragment buffer 1 Scene, texture 0 image, sampler 0. Static, no
/// NUL; null/0 if absent.
/// # Safety
/// `len`: null or writable `size_t`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cmux_wallpaper_scene_engine_msl(len: *mut usize) -> *const u8 {
    static_text(Some(cmux_wallpaper::first_party::SCENE_ENGINE_MSL), len)
}

#[cfg(test)]
mod tests;
