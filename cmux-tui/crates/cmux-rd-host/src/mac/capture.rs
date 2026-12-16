//! ScreenCaptureKit capture, bound at run time (`super::sys`). Each changed frame replaces
//! the newest buffer, adds dirty rects, and wakes poll(2) via a pipe. Zero-copy (IOSurface).

use super::sys::{
    self, block, cf, cg, cm, cv, msg, objc, sck, sel, AutoreleasePool, Block, CGRect,
    CMSampleBufferRef, CMTime, Class, Id, Retained, Sel, CF_NUMBER_SINT64, CM_TIME_VALID,
};
use crate::fdwait::wait_readable;
use crate::Res;
use cmux_rd_core::flow::Rect;
use std::ffi::{c_long, c_void, CStr};
use std::os::fd::RawFd;
use std::ptr::null_mut;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{sync_channel, SyncSender};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

#[cfg(feature = "bench")]
const PRESENTED_QUEUE_CAPACITY: usize = 4096;

/// H.264 level 5.2's 60 fps limit; larger displays are GPU-scaled, aspect kept.
const MAX_SIZE: (f64, f64) = (3840.0, 2160.0);
const QUEUE_DEPTH: c_long = 4;
const QUEUE_DEPTH_HIGH_FPS: c_long = 6;
const QUEUE_DEPTH_RANGE: std::ops::RangeInclusive<c_long> = 3..=8;
/// The frame rate when the display's refresh rate cannot be read.
pub const FALLBACK_FPS: u32 = 60;
/// Mode refresh cap (viewer allows up to 240).
const MAX_REFRESH_FPS: u32 = 240;
/// kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange.
const PIXEL_420V: u32 = u32::from_be_bytes(*b"420v");
/// SCStreamOutputTypeScreen and SCFrameStatusComplete.
const OUTPUT_SCREEN: c_long = 0;
const FRAME_COMPLETE: i64 = 0;
/// How long a session end waits for ScreenCaptureKit to confirm the stop.
const STOP_TIMEOUT: Duration = Duration::from_secs(2);
/// Wait in [`Capture::ready`] for a fresh-list frame before restart.
const FRESH_FRAME: Duration = Duration::from_millis(250);
/// How long ScreenCaptureKit may take to answer (it asks the window server).
const ANSWER_TIMEOUT: Duration = Duration::from_secs(10);
/// SCStreamErrorUserStopped: Stop Sharing from the menu bar; ends the session, no restart.
const STOPPED_BY_PERSON: c_long = -3817;
/// Other stops (recording, display change, sleep) restart this often per [`RESTART_WINDOW`],
/// then end with the reason.
const MAX_RESTARTS: usize = 3;
const RESTART_WINDOW: Duration = Duration::from_secs(30);
/// Retries for a window SCK doesn't list yet (ids come as it first shows).
const MISSING_WINDOW_RETRIES: u32 = 8;
const MISSING_WINDOW_RETRY: Duration = Duration::from_millis(250);

/// The streamed display in global points (CGEvent coordinates).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Bounds {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// A captured frame: a retained CVPixelBuffer.
#[derive(Clone)]
pub struct PixelBuffer(Retained);

impl PixelBuffer {
    /// Reads the marker zero-copy; unlocks on every return.
    #[cfg(feature = "bench")]
    pub fn marker(&self, origin: (usize, usize), cell: usize) -> Option<u16> {
        struct Unlock(sys::CVPixelBufferRef);
        impl Drop for Unlock {
            fn drop(&mut self) {
                // SAFETY: this guard owns a successful read-only lock.
                unsafe {
                    cv::CVPixelBufferUnlockBaseAddress(self.0, 1);
                }
            }
        }
        let buffer = self.0.as_ptr().cast_mut();
        // SAFETY: retained NV12 pixel buffer from our ScreenCaptureKit stream;
        // its luma allocation stays locked for the slice's entire lifetime.
        unsafe {
            if cv::CVPixelBufferLockBaseAddress(buffer, 1) != 0 {
                return None;
            }
            let _unlock = Unlock(buffer);
            let base = cv::CVPixelBufferGetBaseAddressOfPlane(buffer, 0);
            let stride = cv::CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
            let length = stride.checked_mul(cv::CVPixelBufferGetHeightOfPlane(buffer, 0))?;
            if base.is_null() || length > isize::MAX as usize {
                return None;
            }
            crate::observe::read_marker(
                std::slice::from_raw_parts(base, length),
                stride,
                origin,
                cell,
            )
        }
    }

    #[cfg(feature = "bench")]
    pub fn marker_nonce(&self, origin: (usize, usize), cell: usize) -> Option<(u16, [u8; 16])> {
        struct Unlock(sys::CVPixelBufferRef);
        impl Drop for Unlock {
            fn drop(&mut self) {
                // SAFETY: this guard owns a successful read-only lock.
                unsafe { cv::CVPixelBufferUnlockBaseAddress(self.0, 1) };
            }
        }
        let buffer = self.0.as_ptr().cast_mut();
        // SAFETY: retained NV12 pixel buffer from our ScreenCaptureKit stream.
        unsafe {
            if cv::CVPixelBufferLockBaseAddress(buffer, 1) != 0 {
                return None;
            }
            let _unlock = Unlock(buffer);
            let base = cv::CVPixelBufferGetBaseAddressOfPlane(buffer, 0);
            let stride = cv::CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
            let length = stride.checked_mul(cv::CVPixelBufferGetHeightOfPlane(buffer, 0))?;
            if base.is_null() || length > isize::MAX as usize {
                return None;
            }
            crate::observe::read_marker_nonce(
                std::slice::from_raw_parts(base, length),
                stride,
                origin,
                cell,
            )
        }
    }

    /// Luma sample for local bench quality.
    #[cfg(feature = "bench")]
    pub fn eval_roi(&self) -> Option<Vec<u8>> {
        let buffer = self.0.as_ptr().cast_mut();
        // SAFETY: the retained ScreenCaptureKit NV12 image remains locked while copied.
        unsafe {
            if cv::CVPixelBufferLockBaseAddress(buffer, 1) != 0 {
                return None;
            }
            let base = cv::CVPixelBufferGetBaseAddressOfPlane(buffer, 0);
            let stride = cv::CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
            let length = stride.checked_mul(cv::CVPixelBufferGetHeightOfPlane(buffer, 0));
            let result = match length {
                Some(length) if !base.is_null() && length <= isize::MAX as usize => {
                    crate::eval::roi(std::slice::from_raw_parts(base, length), stride)
                }
                _ => None,
            };
            cv::CVPixelBufferUnlockBaseAddress(buffer, 1);
            result
        }
    }

    /// The buffer's IOSurface (owned by the buffer).
    pub fn io_surface(&self) -> Option<*mut c_void> {
        // SAFETY: a live CVPixelBuffer.
        let surface = unsafe { cv::CVPixelBufferGetIOSurface(self.0.as_ptr().cast_mut()) };
        (!surface.is_null()).then_some(surface)
    }
}

#[derive(Default)]
struct Shared {
    newest: Option<PixelBuffer>,
    /// Newest (shown, arrived), protocol µs.
    newest_times: Option<(u64, u64)>,
    /// The exclusion list generation `newest` was filtered with.
    newest_generation: u64,
    /// Dropped a stale-list frame since `newest`.
    dropped: bool,
    dirty: Vec<Rect>,
    /// `stream:didStopWithError:` code and text.
    stopped: Option<(c_long, String)>,
    /// `window.rs` news; [`Capture::window_news`].
    window: WindowNews,
    #[cfg(feature = "bench")]
    presented: Option<crate::observe::PresentedSampleQueue>,
}

/// What happened to a shared window since the last [`Capture::window_news`].
#[derive(Debug, Default, Clone, PartialEq)]
pub struct WindowNews {
    /// Its newest frame after a move, in global points.
    pub moved: Option<Bounds>,
    /// It was closed or resized: the session ends with this sentence.
    pub ended: Option<String>,
}

#[cfg(feature = "bench")]
#[derive(Clone, Copy)]
pub struct MarkerConfig {
    pub origin: (usize, usize),
    pub cell: usize,
    pub expected_nonce: Option<[u8; 16]>,
}

#[cfg(feature = "bench")]
pub struct PresentedBatch {
    pub samples: Vec<crate::observe::PresentedMarkerSample>,
    pub queue_overflow: bool,
}

/// One end of the wake pipe, closed on drop.
struct Fd(RawFd);

impl Fd {
    /// A full pipe already holds a wake-up.
    fn wake(&self) {
        // SAFETY: writing one byte from a local to the pipe end this value owns.
        unsafe { libc::write(self.0, [1u8].as_ptr().cast(), 1) };
    }
}

impl Drop for Fd {
    fn drop(&mut self) {
        // SAFETY: closing a descriptor this value owns, once.
        unsafe { libc::close(self.0) };
    }
}

/// What the output object's sample handler writes into (one per stream).
struct Sink {
    shared: Arc<Mutex<Shared>>,
    wake: Fd,
    /// Stream pixels per display point, and the stream size.
    scale: f64,
    size: (u32, u32),
    /// Whole-frame damage; window rects aren't display points.
    whole_frames: bool,
    /// Which exclusion list the stream feeding this sink filters with.
    filter: Arc<FilterGen>,
    #[cfg(feature = "bench")]
    marker: Option<MarkerConfig>,
}

/// SECURITY: a filter's exclusion list generation and its mach start time. Only frames from
/// the newest list composited after it count, so none predates the newest `exclude_windows`
/// line (e.g. a handshake stream).
#[derive(Default)]
struct FilterGen {
    generation: AtomicU64,
    since_mach: AtomicU64,
}

impl FilterGen {
    fn new(generation: u64, since_mach: u64) -> Arc<Self> {
        Arc::new(Self {
            generation: AtomicU64::new(generation),
            since_mach: AtomicU64::new(since_mach),
        })
    }

    /// Never lets an older list replace a newer.
    fn applied(&self, generation: u64, at: u64) {
        if self.generation.fetch_max(generation, Ordering::AcqRel) <= generation {
            self.since_mach.fetch_max(at, Ordering::AcqRel);
        }
    }

    /// Frame at `shown` (or untimed) has the newest list.
    fn current(&self, shown: Option<u64>) -> bool {
        frame_current(
            self.generation.load(Ordering::Acquire),
            self.since_mach.load(Ordering::Acquire),
            requested_generation(),
            shown,
        )
    }
}

/// The generation of the newest exclusion list the app sent (0: none yet).
static REQUESTED_GENERATION: AtomicU64 = AtomicU64::new(0);

fn requested_generation() -> u64 {
    REQUESTED_GENERATION.load(Ordering::Acquire)
}

fn frame_current(generation: u64, since: u64, requested: u64, shown: Option<u64>) -> bool {
    generation >= requested && shown.is_none_or(|shown| shown >= since)
}

fn filtered_with_newest_list(shared: &Shared) -> bool {
    shared.newest.is_some() && shared.newest_generation >= requested_generation()
}

/// The live output objects (by address) and their sinks.
type SinkList = Mutex<Vec<(usize, Arc<Sink>)>>;

/// Live outputs' sinks by address: the handler gets only the pointer.
fn sinks() -> &'static SinkList {
    static SINKS: OnceLock<SinkList> = OnceLock::new();
    SINKS.get_or_init(Mutex::default)
}

/// SECURITY: window ids (`NSWindow.windowNumber`) every capture omits: local-only prompts (join
/// consent, revealed password); `sharingType = .none` fails since macOS 15.4. From
/// `exclude_windows`; sorted, unique, no 0.
fn excluded_ids() -> &'static Mutex<Vec<u32>> {
    static IDS: OnceLock<Mutex<Vec<u32>>> = OnceLock::new();
    IDS.get_or_init(Mutex::default)
}

/// The newest exclusion list and its generation, read together.
fn current_exclusions() -> (u64, Vec<u32>) {
    let ids = excluded_ids().lock().unwrap_or_else(|p| p.into_inner());
    (requested_generation(), ids.clone())
}

/// (SCStream address, display id, filter list).
type LiveStream = (usize, u32, Arc<FilterGen>);

/// Held over start, restart and list updates: new streams get the newest list; a stream
/// leaves before release.
fn live_streams() -> &'static Mutex<Vec<LiveStream>> {
    static STREAMS: OnceLock<Mutex<Vec<LiveStream>>> = OnceLock::new();
    STREAMS.get_or_init(Mutex::default)
}

/// No window has id 0.
fn exclusion_list(ids: impl IntoIterator<Item = u32>) -> Vec<u32> {
    let mut ids: Vec<u32> = ids.into_iter().filter(|&id| id != 0).collect();
    ids.sort_unstable();
    ids.dedup();
    ids
}

/// Excludes `ids` from all captures; running ones refilter on a thread (SCK refetch is slow).
/// Returns at once. Only `serve` (`link`).
#[cfg_attr(not(feature = "link"), allow(dead_code))]
pub fn set_excluded_windows(ids: impl IntoIterator<Item = u32>) {
    let ids = exclusion_list(ids);
    {
        let mut current = excluded_ids().lock().unwrap_or_else(|p| p.into_inner());
        if *current == ids {
            return;
        }
        *current = ids;
        // Under the list lock: generation matches list. Frames drop until refiltered.
        REQUESTED_GENERATION.fetch_add(1, Ordering::AcqRel);
    }
    spawn_apply_exclusions();
}

/// Passes apply the newest list under the streams lock; overlaps end on the last.
fn spawn_apply_exclusions() {
    let spawned =
        std::thread::Builder::new().name("cmux-rd-exclude".into()).spawn(apply_exclusions);
    if let Err(e) = spawned {
        eprintln!("cmux-rd host: could not update the excluded windows: {e}");
    }
}

/// Refilters every live stream with the newest list, retrying a not-yet-listed new window.
fn apply_exclusions() {
    for attempt in 0..=MISSING_WINDOW_RETRIES {
        if attempt > 0 {
            std::thread::sleep(MISSING_WINDOW_RETRY);
        }
        if apply_exclusions_once(attempt == MISSING_WINDOW_RETRIES) {
            return;
        }
    }
    eprintln!("cmux-rd host: an excluded window is not in ScreenCaptureKit's window list");
}

/// One pass; false if an excluded window is missing. Frames count again once all are out, or
/// after the `last` pass (SCK doesn't show the rest).
fn apply_exclusions_once(last: bool) -> bool {
    // Retained copies, so slow SCK answers never block start, restart or end.
    let streams: Vec<LiveStream> = {
        let live = live_streams().lock().unwrap_or_else(|p| p.into_inner());
        live.iter()
            .map(|(stream, display_id, filter)| {
                // SAFETY: -[NSObject retain] on a stream still in the list (Drop takes it out under
                // this lock before releasing it); balanced by the release after its update below.
                unsafe {
                    msg::<unsafe extern "C" fn(Id, Sel) -> Id>()(*stream as Id, sel(c"retain"))
                };
                (*stream, *display_id, filter.clone())
            })
            .collect()
    };
    if streams.is_empty() {
        return true;
    }
    let release_streams = |streams: &[LiveStream]| {
        for (stream, _, _) in streams {
            sys::release(*stream as Id);
        }
    };
    let (generation, excluded) = current_exclusions();
    let (content, displays) = match shareable_displays() {
        Ok(found) => found,
        Err(e) => {
            eprintln!("cmux-rd host: excluded windows not updated: {e}");
            release_streams(&streams);
            return false;
        }
    };
    let _pool = AutoreleasePool::new();
    let mut all_found = true;
    for (stream, display_id, gen) in streams.iter() {
        let (stream, display_id) = (*stream, *display_id);
        let Some(&(display, _)) = displays.iter().find(|d| d.1 == display_id) else { continue };
        // SAFETY: a display and the content it came from, both retained until release_all below,
        // under the pool above.
        let (filter, found) = unsafe { display_filter(content, display, &excluded) };
        let stream_found = found == excluded.len();
        all_found &= stream_found;
        if filter.is_null() {
            eprintln!("cmux-rd host: excluded windows not updated: no filter");
            continue;
        }
        let (tx, rx) = sync_channel::<StartAnswer>(1);
        let updated = block(capture_started as *const c_void, c"v@?@", tx);
        // SAFETY: -[SCStream updateContentFilter:completionHandler:] on a live stream (this thread
        // holds its own reference until release_streams below), with a block of the (NSError *)
        // handler type. A stream its capture stopped meanwhile answers with an error, which is logged.
        unsafe {
            msg::<unsafe extern "C" fn(Id, Sel, Id, *mut c_void)>()(
                stream as Id,
                sel(c"updateContentFilter:completionHandler:"),
                filter,
                updated.cast(),
            );
        }
        sys::release(filter);
        match rx.recv_timeout(ANSWER_TIMEOUT) {
            Ok(Ok(())) => {
                // Frames composited from now on use the new filter.
                if stream_found || last {
                    gen.applied(generation, mach_now());
                }
                eprintln!(
                    "cmux-rd host: display {display_id} now leaves out {found} of {} window(s)",
                    excluded.len()
                )
            }
            Ok(Err(e)) => eprintln!("cmux-rd host: excluded windows not updated: {e}"),
            Err(_) => eprintln!("cmux-rd host: excluded windows not updated: no answer"),
        }
    }
    release_all(content, &displays);
    release_streams(&streams);
    all_found
}

/// Filter (+1/null) omitting `excluded`; count found.
///
/// # Safety
/// `display` from live `content`; pool in place.
unsafe fn display_filter(content: Id, display: Id, excluded: &[u32]) -> (Id, usize) {
    let mut found = 0;
    let windows = sys::send_id(sys::class(c"NSMutableArray"), c"array");
    // SAFETY: -[NSArray count] and -objectAtIndex: (an index below count) on the content's
    // windows, -[SCWindow windowID] (a CGWindowID), -[NSMutableArray addObject:] with a live
    // window, and -[SCContentFilter initWithDisplay:excludingWindows:] with the caller's display.
    unsafe {
        if !excluded.is_empty() {
            let list = sys::send_id(content, c"windows");
            let count = msg::<unsafe extern "C" fn(Id, Sel) -> usize>()(list, sel(c"count"));
            for index in 0..count {
                let window = msg::<unsafe extern "C" fn(Id, Sel, usize) -> Id>()(
                    list,
                    sel(c"objectAtIndex:"),
                    index,
                );
                let id = msg::<unsafe extern "C" fn(Id, Sel) -> u32>()(window, sel(c"windowID"));
                if excluded.binary_search(&id).is_ok() {
                    found += 1;
                    msg::<unsafe extern "C" fn(Id, Sel, Id)>()(windows, sel(c"addObject:"), window);
                }
            }
        }
        let filter = msg::<unsafe extern "C" fn(Id, Sel, Id, Id) -> Id>()(
            sys::send_id(sys::class(c"SCContentFilter"), c"alloc"),
            sel(c"initWithDisplay:excludingWindows:"),
            display,
            windows,
        );
        (filter, found)
    }
}

pub struct Capture {
    stream: Id,
    /// Added (removed before stream release).
    added: bool,
    output: Id,
    queue: sys::DispatchQueue,
    shared: Arc<Mutex<Shared>>,
    wake_read: Fd,
    size: (u32, u32),
    bounds: Bounds,
    restart: Restart,
    /// Exclusion generation, shared with sink.
    filter: Arc<FilterGen>,
    /// In [`live_streams`]; only started captures are.
    registered: bool,
    /// A shared window's watcher, stopped first on drop.
    watch: Option<super::window::Watch>,
}

/// SCDisplay + id, or SCWindow + CGWindowID, global frame, pixel size.
#[derive(Clone, Copy)]
enum Source {
    Display(Id, u32),
    Window(Id, u32, Bounds, (u32, u32)),
}

/// What a restart needs to make the same stream again, and when it last did.
struct Restart {
    display: u32,
    /// CGWindowID when sharing one window.
    window: Option<u32>,
    /// Fit width, reused on refit.
    max_width: Option<u32>,
    fps: u32,
    shows_cursor: bool,
    /// The restarts within the last [`RESTART_WINDOW`].
    at: Vec<Instant>,
}

/// Restart OK? `at`: restarts in [`RESTART_WINDOW`] (+`now` if OK); Err: why it ends.
fn restart_allowed(code: c_long, reason: &str, at: &mut Vec<Instant>, now: Instant) -> Res<()> {
    if code == STOPPED_BY_PERSON {
        return Err("sharing was stopped from the macOS menu bar".into());
    }
    at.retain(|then| now.duration_since(*then) < RESTART_WINDOW);
    if at.len() >= MAX_RESTARTS {
        return Err(format!("the screen capture keeps stopping ({reason})").into());
    }
    at.push(now);
    Ok(())
}

/// Filter (+1): display minus `excluded` (all found?), or one window.
///
/// # Safety
/// `source` from live `content`; pool in place.
unsafe fn source_filter(content: Id, source: Source, excluded: &[u32]) -> (Id, bool) {
    match source {
        Source::Display(display, _) => {
            // SAFETY: the caller's content, display and pool.
            let (filter, found) = unsafe { display_filter(content, display, excluded) };
            (filter, found == excluded.len())
        }
        // A window's own capture shows nothing else: there is nothing to leave out.
        Source::Window(window, ..) => (super::window::window_filter(window), true),
    }
}

/// Stream of `filter` (+1, consumed) at `size`; `delegate` hears stops.
///
/// # Safety
/// `filter`: SCContentFilter/null; live `delegate`; pool.
unsafe fn new_stream(
    filter: Id,
    size: (u32, u32),
    fps: u32,
    shows_cursor: bool,
    whole_frames: bool,
    delegate: Id,
) -> Res<Id> {
    // SAFETY: each message is sent with its documented C signature to the object just created
    // (alloc/init pairs return +1 references released here or by the caller).
    unsafe {
        let config = sys::send_id(sys::class(c"SCStreamConfiguration"), c"new");
        if filter.is_null() || config.is_null() {
            sys::release(filter);
            sys::release(config);
            return Err("ScreenCaptureKit did not make a filter and configuration".into());
        }
        let set_size = msg::<unsafe extern "C" fn(Id, Sel, usize)>();
        set_size(config, sel(c"setWidth:"), size.0 as usize);
        set_size(config, sel(c"setHeight:"), size.1 as usize);
        // A window fills the picture (macOS 14 and later; before, it already does).
        if whole_frames && super::window::responds(config, c"setScalesToFit:") {
            msg::<unsafe extern "C" fn(Id, Sel, bool)>()(config, sel(c"setScalesToFit:"), true);
        }
        msg::<unsafe extern "C" fn(Id, Sel, CMTime)>()(
            config,
            sel(c"setMinimumFrameInterval:"),
            min_frame_interval(fps),
        );
        msg::<unsafe extern "C" fn(Id, Sel, u32)>()(config, sel(c"setPixelFormat:"), PIXEL_420V);
        msg::<unsafe extern "C" fn(Id, Sel, c_long)>()(
            config,
            sel(c"setQueueDepth:"),
            queue_depth(std::env::var("CMUX_RD_SCK_QUEUE_DEPTH").ok().as_deref(), fps),
        );
        // Viewer draws the cursor (cap `cursor`): avoid a double cursor.
        msg::<unsafe extern "C" fn(Id, Sel, bool)>()(config, sel(c"setShowsCursor:"), shows_cursor);
        msg::<unsafe extern "C" fn(Id, Sel, *const c_void)>()(
            config,
            sel(c"setColorSpaceName:"),
            cg::kCGColorSpaceSRGB(),
        );
        // Delegate hears stops; else a stopped stream froze the viewer silently.
        let stream = msg::<unsafe extern "C" fn(Id, Sel, Id, Id, Id) -> Id>()(
            sys::send_id(sys::class(c"SCStream"), c"alloc"),
            sel(c"initWithFilter:configuration:delegate:"),
            filter,
            config,
            delegate,
        );
        sys::release(filter);
        sys::release(config);
        if stream.is_null() {
            return Err("ScreenCaptureKit did not make a stream".into());
        }
        Ok(stream)
    }
}

/// Adds the capture's output to `stream`, its samples handled on `queue`.
fn add_output(stream: Id, output: Id, queue: sys::DispatchQueue) -> Res<()> {
    let mut error: Id = null_mut();
    // SAFETY: -[SCStream addStreamOutput:type:sampleHandlerQueue:error:] on live objects.
    let added = unsafe {
        msg::<unsafe extern "C" fn(Id, Sel, Id, c_long, sys::DispatchQueue, *mut Id) -> bool>()(
            stream,
            sel(c"addStreamOutput:type:sampleHandlerQueue:error:"),
            output,
            OUTPUT_SCREEN,
            queue,
            &raw mut error,
        )
    };
    if added {
        Ok(())
    } else {
        Err(format!("capture output handler: {}", sys::error_text(error)).into())
    }
}

/// Starts `stream` and waits (bounded) for ScreenCaptureKit's answer.
fn start_stream(stream: Id) -> Res<()> {
    let (tx, rx) = sync_channel::<StartAnswer>(1);
    let started = block(capture_started as *const c_void, c"v@?@", tx);
    // SAFETY: -[SCStream startCaptureWithCompletionHandler:] with a block of the handler's type.
    unsafe {
        msg::<unsafe extern "C" fn(Id, Sel, *mut c_void)>()(
            stream,
            sel(c"startCaptureWithCompletionHandler:"),
            started.cast(),
        );
    }
    rx.recv_timeout(ANSWER_TIMEOUT)
        .map_err(|_| "capture did not start (no answer from ScreenCaptureKit)")?
        .map_err(|e| format!("capture did not start: {e}"))?;
    Ok(())
}

// SAFETY: the stream, output and queue are Objective-C objects used through thread-safe
// messages (stop, release); the session owns the capture on one thread.
unsafe impl Send for Capture {}

/// Fit to [`MAX_SIZE`]/`max_width`, aspect kept, even (4:2:0); halved when
/// `CMUX_RD_CAPTURE_HALF=1` (off by default, see [`capture_half_asked`]).
pub(super) fn fit(width: u32, height: u32, max_width: Option<u32>) -> (u32, u32) {
    fit_scaled(width, height, max_width, capture_half())
}

/// [`fit`] with the half-size choice passed in. Half size is asked of ScreenCaptureKit itself
/// (the stream's width and height), so the GPU scales on capture and the encoder takes the
/// smaller surface with no CPU rescale; the pointer maps through size / bounds as with
/// `max_width`, and the viewer scales the picture to its view.
fn fit_scaled(width: u32, height: u32, max_width: Option<u32>, half: bool) -> (u32, u32) {
    let limit = max_width.map_or(MAX_SIZE.0, |w| f64::from(w).min(MAX_SIZE.0));
    let mut scale = (limit / f64::from(width)).min(MAX_SIZE.1 / f64::from(height)).min(1.0);
    if half {
        scale = scale.min(0.5);
    }
    let even = |value: f64| (value.round() as u32) & !1;
    let size = (even(f64::from(width) * scale), even(f64::from(height) * scale));
    (size.0.max(2), size.1.max(2))
}

/// Whether `CMUX_RD_CAPTURE_HALF` asks for half-size capture (`1` only; off by default).
fn capture_half_asked(env: Option<&std::ffi::OsStr>) -> bool {
    env.is_some_and(|v| v == "1")
}

/// [`capture_half_asked`] read once per process, so every size this process picks agrees.
fn capture_half() -> bool {
    static HALF: OnceLock<bool> = OnceLock::new();
    *HALF.get_or_init(|| capture_half_asked(std::env::var_os("CMUX_RD_CAPTURE_HALF").as_deref()))
}

/// Dirty rectangles arrive in display points; the stream is in pixels.
fn to_pixels(rect: (f64, f64, f64, f64), scale: f64, size: (u32, u32)) -> Option<Rect> {
    let (x0, y0) = ((rect.0 * scale).floor().max(0.0), (rect.1 * scale).floor().max(0.0));
    let x1 = ((rect.0 + rect.2) * scale).ceil().min(f64::from(size.0));
    let y1 = ((rect.1 + rect.3) * scale).ceil().min(f64::from(size.1));
    (x1 > x0 && y1 > y0).then_some(Rect {
        x: x0 as u32,
        y: y0 as u32,
        width: (x1 - x0) as u32,
        height: (y1 - y0) as u32,
    })
}

fn wake_pipe() -> Res<(Fd, Fd)> {
    let mut fds = [0; 2];
    // SAFETY: pipe(2) fills the two-element array we own.
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    let (read, write) = (Fd(fds[0]), Fd(fds[1]));
    for fd in fds {
        // SAFETY: fcntl on descriptors we just created.
        unsafe {
            libc::fcntl(fd, libc::F_SETFL, libc::fcntl(fd, libc::F_GETFL) | libc::O_NONBLOCK);
            libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
        }
    }
    Ok((read, write))
}

/// The native pixel size of a display (its mode), else its point size.
pub(super) fn native_size(display: u32) -> (u32, u32) {
    // SAFETY: a display id; the copied mode is released here.
    unsafe {
        let mode = cg::CGDisplayCopyDisplayMode(display);
        if mode.is_null() {
            let bounds = cg::CGDisplayBounds(display);
            return (bounds.size.width as u32, bounds.size.height as u32);
        }
        let size = (
            cg::CGDisplayModeGetPixelWidth(mode) as u32,
            cg::CGDisplayModeGetPixelHeight(mode) as u32,
        );
        cg::CGDisplayModeRelease(mode);
        size
    }
}

/// Current mode Hz, rounded; None for no mode or 0 (some built-in panels).
fn refresh_rate(display: u32) -> Option<u32> {
    // SAFETY: a display id; the copied mode is released here.
    let hz = unsafe {
        let mode = cg::CGDisplayCopyDisplayMode(display);
        if mode.is_null() {
            return None;
        }
        let hz = cg::CGDisplayModeGetRefreshRate(mode);
        cg::CGDisplayModeRelease(mode);
        hz
    };
    hz_to_fps(hz)
}

/// 90% of 1/fps: SCK drops frames arriving under the minimum after the last. At exactly 1/fps, a
/// cap dividing the refresh (60 fps on 120 Hz, the 0 Hz fallback) sits on the display cadence, so
/// rounding drops random frames, delaying changes a refresh. SCK never beats the display; the
/// session's frame gate holds the cap.
fn min_frame_interval(fps: u32) -> CMTime {
    let fps = fps.clamp(1, MAX_REFRESH_FPS);
    CMTime { value: 9, timescale: (fps * 10) as i32, flags: CM_TIME_VALID, epoch: 0 }
}

fn hz_to_fps(hz: f64) -> Option<u32> {
    (hz.is_finite() && hz >= 1.0).then(|| (hz.round() as u32).min(MAX_REFRESH_FPS))
}

/// Refresh of display `which` (as [`Capture::start`]), else [`FALLBACK_FPS`].
pub fn refresh_fps(which: &str) -> u32 {
    let Ok((content, displays)) = shareable_displays() else { return FALLBACK_FPS };
    let rate = pick(&displays, which).ok().and_then(|(_, id)| {
        raise_refresh_if_asked(id);
        refresh_rate(id)
    });
    release_all(content, &displays);
    rate.unwrap_or(FALLBACK_FPS)
}

/// `CMUX_RD_SCK_QUEUE_DEPTH` clamped, else 6 above 60 fps or 4.
fn queue_depth(asked: Option<&str>, fps: u32) -> c_long {
    let base = if fps > FALLBACK_FPS { QUEUE_DEPTH_HIGH_FPS } else { QUEUE_DEPTH };
    asked
        .and_then(|v| v.trim().parse::<c_long>().ok())
        .map_or(base, |d| d.clamp(*QUEUE_DEPTH_RANGE.start(), *QUEUE_DEPTH_RANGE.end()))
}

/// Mode shape for the refresh raise.
#[derive(Debug, Clone, Copy, PartialEq)]
struct ModeShape {
    pixels: (usize, usize),
    points: (usize, usize),
    hz: f64,
}

/// Fastest same-size mode, if faster beyond rounding (59.94 vs 60 isn't).
fn faster_mode(current: ModeShape, modes: &[ModeShape]) -> Option<usize> {
    modes
        .iter()
        .enumerate()
        .filter(|(_, m)| m.pixels == current.pixels && m.points == current.points)
        .filter(|(_, m)| m.hz.is_finite() && m.hz > current.hz + 1.0)
        .max_by(|a, b| a.1.hz.total_cmp(&b.1.hz))
        .map(|(index, _)| index)
}

/// Setup line `raise_refresh` (opt-in, default off); set by `cmux rd serve` pre-capture.
static RAISE_REFRESH: AtomicBool = AtomicBool::new(false);

/// `cmux rd serve`: opt-in for this session.
pub(crate) fn set_raise_refresh(on: bool) {
    RAISE_REFRESH.store(on, Ordering::Relaxed);
}

/// Opt-in or `CMUX_RD_MAC_MAX_REFRESH=1`.
fn raise_refresh_asked(setup_on: bool, env: Option<&std::ffi::OsStr>) -> bool {
    setup_on || env.is_some_and(|v| v == "1")
}

/// If asked, switch to the fastest same-size mode for this process. Input waits ~1.5 refreshes
/// (compositor, frame); 120 Hz halves that. kCGConfigureForAppOnly restores on exit. Once per
/// display; offered rates always logged.
fn raise_refresh_if_asked(display: u32) {
    let env = std::env::var_os("CMUX_RD_MAC_MAX_REFRESH");
    if !raise_refresh_asked(RAISE_REFRESH.load(Ordering::Relaxed), env.as_deref()) {
        return;
    }
    static DONE: Mutex<Vec<u32>> = Mutex::new(Vec::new());
    {
        let mut done = DONE.lock().unwrap_or_else(|p| p.into_inner());
        if done.contains(&display) {
            return;
        }
        done.push(display);
    }
    let tag = "cmux-rd host: CMUX_RD_MAC_MAX_REFRESH:";
    // SAFETY: a display id; the copied mode and the mode list are released here, and the modes
    // in the list are borrowed from it while it lives.
    unsafe {
        let shape = |mode: sys::CGDisplayModeRef| ModeShape {
            pixels: (cg::CGDisplayModeGetPixelWidth(mode), cg::CGDisplayModeGetPixelHeight(mode)),
            points: (cg::CGDisplayModeGetWidth(mode), cg::CGDisplayModeGetHeight(mode)),
            hz: cg::CGDisplayModeGetRefreshRate(mode),
        };
        let current_mode = cg::CGDisplayCopyDisplayMode(display);
        if current_mode.is_null() {
            eprintln!("{tag} display {display} has no mode");
            return;
        }
        let current = shape(current_mode);
        cg::CGDisplayModeRelease(current_mode);
        let list = cg::CGDisplayCopyAllDisplayModes(display, std::ptr::null());
        if list.is_null() {
            eprintln!("{tag} display {display} lists no modes");
            return;
        }
        let mut refs = Vec::new();
        let mut shapes = Vec::new();
        for index in 0..cf::CFArrayGetCount(list) {
            let mode = cf::CFArrayGetValueAtIndex(list, index) as sys::CGDisplayModeRef;
            if !mode.is_null() && cg::CGDisplayModeIsUsableForDesktopGUI(mode) {
                refs.push(mode);
                shapes.push(shape(mode));
            }
        }
        let rates: Vec<f64> = shapes
            .iter()
            .filter(|m| m.pixels == current.pixels && m.points == current.points)
            .map(|m| m.hz)
            .collect();
        eprintln!(
            "{tag} display {display} at {:?} px {:?} pt {} Hz; rates at this size: {rates:?}",
            current.pixels, current.points, current.hz
        );
        match faster_mode(current, &shapes) {
            Some(index) => {
                let mut config: sys::CGDisplayConfigRef = null_mut();
                let mut status = cg::CGBeginDisplayConfiguration(&raw mut config);
                if status == 0 {
                    status = cg::CGConfigureDisplayWithDisplayMode(
                        config,
                        display,
                        refs[index],
                        std::ptr::null(),
                    );
                    status = if status == 0 {
                        cg::CGCompleteDisplayConfiguration(config, sys::CONFIGURE_FOR_APP_ONLY)
                    } else {
                        cg::CGCancelDisplayConfiguration(config);
                        status
                    };
                }
                if status == 0 {
                    let hz = shapes[index].hz;
                    eprintln!("{tag} display {display} now {hz} Hz (until this host exits)");
                } else {
                    eprintln!("{tag} display {display} mode switch failed (CGError {status})");
                }
            }
            None => eprintln!("{tag} display {display} has no faster mode at this size"),
        }
        cf::CFRelease(list);
    }
}

type ContentAnswer = Result<Id, String>;

extern "C" fn shareable_content_done(
    block: *mut Block<SyncSender<ContentAnswer>>,
    content: Id,
    error: Id,
) {
    let answer = if content.is_null() {
        Err(sys::error_text(error))
    } else {
        // Retained, so it outlives the handler's autorelease pool.
        Ok(sys::send_id(content, c"retain"))
    };
    // SAFETY: the block this handler was built with (leaked, never freed).
    if let Err(late) = unsafe { &(*block).context }.send(answer) {
        // The caller gave up waiting: the retained content is nobody's.
        if let Ok(content) = late.0 {
            sys::release(content);
        }
    }
}

/// Retained SCShareableContent (caller releases; also `super::cu_host`); errors without Screen
/// Recording.
pub(super) fn shareable_content() -> Res<Id> {
    sys::load()?;
    let _pool = AutoreleasePool::new();
    let (tx, rx) = sync_channel::<ContentAnswer>(1);
    let done = block(shareable_content_done as *const c_void, c"v@?@@", tx);
    // SAFETY: +[SCShareableContent getShareableContentWithCompletionHandler:] with a block of
    // the (SCShareableContent *, NSError *) handler type.
    unsafe {
        msg::<unsafe extern "C" fn(Class, Sel, *mut c_void)>()(
            sys::class(c"SCShareableContent"),
            sel(c"getShareableContentWithCompletionHandler:"),
            done.cast(),
        );
    }
    let content = rx
        .recv_timeout(ANSWER_TIMEOUT)
        .map_err(|_| unanswered(crate::permissions::screen_recording_granted().ok()))?
        .map_err(|e| format!("screen capture is not allowed or failed: {e}"))?;
    Ok(content)
}

/// Why ScreenCaptureKit gave no answer. With Screen Recording granted the grant is not the
/// reason: this user's replayd, which answers for ScreenCaptureKit, is stuck (a Mac on
/// 2026-12-16: in CoreMediaIO for 2 h, every host leg 0 frames under a hint to check the grant).
fn unanswered(granted: Option<bool>) -> String {
    let secs = ANSWER_TIMEOUT.as_secs();
    match granted {
        Some(true) => format!(
            "screen capture did not answer within {secs} s with Screen Recording granted: \
             this user's replayd is stuck (`sample replayd`; a reboot clears it)"
        ),
        Some(false) => {
            format!(
                "screen capture did not answer within {secs} s: Screen Recording is not granted"
            )
        }
        None => {
            format!("screen capture did not answer within {secs} s (is Screen Recording allowed?)")
        }
    }
}

/// (retained SCDisplay, id) left to right; none without Screen Recording.
fn shareable_displays() -> Res<(Id, Vec<(Id, u32)>)> {
    let content = shareable_content()?;
    let _pool = AutoreleasePool::new();
    let list = sys::send_id(content, c"displays");
    // SAFETY: -[NSArray count] and -objectAtIndex: on the displays array.
    let count = unsafe { msg::<unsafe extern "C" fn(Id, Sel) -> usize>()(list, sel(c"count")) };
    let mut displays = Vec::with_capacity(count);
    for index in 0..count {
        // SAFETY: an index below count.
        let display = unsafe {
            msg::<unsafe extern "C" fn(Id, Sel, usize) -> Id>()(list, sel(c"objectAtIndex:"), index)
        };
        // SAFETY: -[SCDisplay displayID] returns a CGDirectDisplayID.
        let id =
            unsafe { msg::<unsafe extern "C" fn(Id, Sel) -> u32>()(display, sel(c"displayID")) };
        displays.push((sys::send_id(display, c"retain"), id));
    }
    // SAFETY: display ids from ScreenCaptureKit.
    displays.sort_by(|a, b| unsafe {
        cg::CGDisplayBounds(a.1).origin.x.total_cmp(&cg::CGDisplayBounds(b.1).origin.x)
    });
    Ok((content, displays))
}

fn release_all(content: Id, displays: &[(Id, u32)]) {
    for (display, _) in displays {
        sys::release(*display);
    }
    sys::release(content);
}

/// Streamed sizes, picked index, display ids.
pub type Displays = (Vec<(u32, u32)>, usize, Vec<u32>);

/// Streamed sizes (as sessions fit them) left to right, `which`'s index (per
/// [`Capture::start`]), ids. Only `serve` (`link`).
#[cfg_attr(not(feature = "link"), allow(dead_code))]
pub fn displays(which: &str) -> Res<Displays> {
    let (content, displays) = shareable_displays()?;
    let ids: Vec<u32> = displays.iter().map(|d| d.1).collect();
    // SAFETY: CGMainDisplayID has no preconditions.
    let main = unsafe { cg::CGMainDisplayID() };
    let current = super::display_pick::pick_index(&ids, main, which).unwrap_or(0);
    let sizes = displays
        .iter()
        .map(|&(_, id)| {
            let native = native_size(id);
            fit(native.0, native.1, None)
        })
        .collect();
    release_all(content, &displays);
    Ok((sizes, current, ids))
}

/// [`Capture::start_for_session`]'s `main` size via CoreGraphics, so the encoder starts early;
/// None otherwise (SCK order). Check vs [`Capture::size`].
pub fn expected_size(which: &str, max_width: Option<u32>) -> Option<(u32, u32)> {
    (which == "main").then(|| {
        // SAFETY: CGMainDisplayID has no preconditions.
        let (width, height) = native_size(unsafe { cg::CGMainDisplayID() });
        fit(width, height, max_width)
    })
}

/// `main` (menu bar), an index, `id:<n>` (else main) or `only:<n>` (else an error): display_pick.rs.
fn pick(displays: &[(Id, u32)], which: &str) -> Res<(Id, u32)> {
    if displays.is_empty() {
        return Err(crate::permissions::no_display_here().into());
    }
    let ids: Vec<u32> = displays.iter().map(|d| d.1).collect();
    // SAFETY: CGMainDisplayID has no preconditions.
    let main = unsafe { cg::CGMainDisplayID() };
    let index = super::display_pick::pick_index(&ids, main, which)?;
    Ok(displays[index])
}

/// (numer, denom): ns per tick. Deprecated for `mach2`, which we don't depend on; not broken.
#[allow(deprecated)]
fn mach_timebase() -> (u32, u32) {
    static BASE: OnceLock<(u32, u32)> = OnceLock::new();
    *BASE.get_or_init(|| {
        let mut base = libc::mach_timebase_info { numer: 1, denom: 1 };
        // SAFETY: mach_timebase_info writes into a valid struct.
        unsafe { libc::mach_timebase_info(&mut base) };
        (base.numer, base.denom.max(1))
    })
}

/// The mach clock now (see [`mach_timebase`] for the deprecation).
#[allow(deprecated)]
fn mach_now() -> u64 {
    // SAFETY: mach_absolute_time has no preconditions.
    unsafe { libc::mach_absolute_time() }
}

/// The CoreFoundation number at `key` in `dictionary`, as an i64.
fn number(dictionary: *const c_void, key: *const c_void) -> Option<i64> {
    // SAFETY: a frame-info dictionary and one of its keys.
    let value = unsafe { cf::CFDictionaryGetValue(dictionary, key) };
    if value.is_null() {
        return None;
    }
    let mut out = 0i64;
    // SAFETY: the value is a CFNumber (ScreenCaptureKit's frame status).
    let ok = unsafe { cf::CFNumberGetValue(value, CF_NUMBER_SINT64, (&raw mut out).cast()) };
    (ok != 0).then_some(out)
}

/// SCStreamOutput callback, capture queue.
extern "C" fn did_output(
    this: Id,
    _cmd: Sel,
    _stream: Id,
    sample: CMSampleBufferRef,
    kind: c_long,
) {
    if kind != OUTPUT_SCREEN || sample.is_null() {
        return;
    }
    let sink = {
        let sinks = sinks().lock().unwrap_or_else(|p| p.into_inner());
        sinks.iter().find(|(object, _)| *object == this as usize).map(|(_, sink)| sink.clone())
    };
    let Some(sink) = sink else { return };
    // SAFETY: the sample buffer ScreenCaptureKit handed this method; its attachments array
    // and image buffer are borrowed from it for the length of the call.
    unsafe {
        let attachments = cm::CMSampleBufferGetSampleAttachmentsArray(sample, 0);
        if attachments.is_null() || cf::CFArrayGetCount(attachments) == 0 {
            return;
        }
        let info = cf::CFArrayGetValueAtIndex(attachments, 0);
        if number(info, sck::SCStreamFrameInfoStatus()) != Some(FRAME_COMPLETE) {
            return;
        }
        let buffer = cm::CMSampleBufferGetImageBuffer(sample);
        let mut rects = Vec::new();
        let dirty = cf::CFDictionaryGetValue(info, sck::SCStreamFrameInfoDirtyRects());
        if !dirty.is_null() && !sink.whole_frames {
            for index in 0..cf::CFArrayGetCount(dirty) {
                let mut rect = CGRect::default();
                let item = cf::CFArrayGetValueAtIndex(dirty, index);
                if cg::CGRectMakeWithDictionaryRepresentation(item, &raw mut rect) != 0 {
                    rects.extend(to_pixels(
                        (rect.origin.x, rect.origin.y, rect.size.width, rect.size.height),
                        sink.scale,
                        sink.size,
                    ));
                }
            }
        }
        // Read together: the display time (mach vsync, often ahead) maps to the protocol clock by
        // its offset from `mach`.
        let mach = mach_now();
        let arrived = crate::clock::now_ns() / 1000;
        let display_mach = number(info, sck::SCStreamFrameInfoDisplayTime()).map(|d| d as u64);
        let shown = display_mach.map(|display| {
            let (numer, denom) = mach_timebase();
            crate::clock::mach_to_protocol_us(arrived, mach, display, numer, denom)
        });
        let frame = (!buffer.is_null()).then(|| PixelBuffer(Retained::retain(buffer.cast_const())));
        // SECURITY: drop frames composited before the newest list took effect.
        let current = sink.filter.current(display_mach);
        #[cfg(feature = "bench")]
        let (counter, nonce) = sink.marker.map_or((None, None), |marker| {
            frame.as_ref().map_or((None, None), |pixels| {
                if marker.expected_nonce.is_some() {
                    pixels
                        .marker_nonce(marker.origin, marker.cell)
                        .map_or((None, None), |(counter, nonce)| (Some(counter), Some(nonce)))
                } else {
                    (pixels.marker(marker.origin, marker.cell), None)
                }
            })
        });
        {
            let mut shared = sink.shared.lock().unwrap_or_else(|p| p.into_inner());
            #[cfg(feature = "bench")]
            {
                if let Some(presented) = shared.presented.as_mut() {
                    presented.push(crate::observe::PresentedMarkerSample {
                        counter,
                        nonce,
                        display_us: shown,
                        arrived_us: arrived,
                    });
                }
            }
            if frame.is_some() && !current {
                shared.dropped = true;
            }
            if let Some(frame) = frame.filter(|_| current) {
                shared.newest = Some(frame);
                shared.newest_times = shown.map(|shown| (shown, arrived));
                shared.newest_generation = sink.filter.generation.load(Ordering::Acquire);
                // No rects, or after drops: damage the whole picture.
                if rects.is_empty() || std::mem::take(&mut shared.dropped) {
                    rects.clear();
                    rects.push(Rect { x: 0, y: 0, width: sink.size.0, height: sink.size.1 });
                }
                shared.dirty.append(&mut rects);
            }
        }
    }
    sink.wake.wake();
}

/// SCStreamDelegate stop: records why, wakes the session to restart or end.
extern "C" fn did_stop(this: Id, _cmd: Sel, _stream: Id, error: Id) {
    let sink = {
        let sinks = sinks().lock().unwrap_or_else(|p| p.into_inner());
        sinks.iter().find(|(object, _)| *object == this as usize).map(|(_, sink)| sink.clone())
    };
    let Some(sink) = sink else { return };
    let stopped = if error.is_null() {
        (0, "no reason given".to_string())
    } else {
        // SAFETY: -[NSError code] on the error ScreenCaptureKit passed in.
        let code = unsafe { msg::<unsafe extern "C" fn(Id, Sel) -> c_long>()(error, sel(c"code")) };
        (code, sys::error_text(error))
    };
    eprintln!("cmux-rd host: the screen capture stopped ({}: {})", stopped.0, stopped.1);
    sink.shared.lock().unwrap_or_else(|p| p.into_inner()).stopped = Some(stopped);
    sink.wake.wake();
}

/// Registered once: NSObject, SCStreamOutput + SCStreamDelegate.
fn output_class() -> Res<Class> {
    static CLASS: OnceLock<Result<usize, String>> = OnceLock::new();
    let class = CLASS.get_or_init(|| {
        // SAFETY: registers a new NSObject subclass with one method, once per process.
        unsafe {
            let class = objc::objc_allocateClassPair(
                sys::class(c"NSObject"),
                c"CmuxRdCaptureOutput".as_ptr(),
                0,
            );
            if class.is_null() {
                return Err("could not create the capture output class".to_string());
            }
            let protocol = objc::objc_getProtocol(c"SCStreamOutput".as_ptr());
            if !protocol.is_null() {
                objc::class_addProtocol(class, protocol);
            }
            let delegate = objc::objc_getProtocol(c"SCStreamDelegate".as_ptr());
            if !delegate.is_null() {
                objc::class_addProtocol(class, delegate);
            }
            let stop_types: &CStr = c"v@:@@";
            objc::class_addMethod(
                class,
                sel(c"stream:didStopWithError:"),
                did_stop as *const c_void,
                stop_types.as_ptr(),
            );
            let types: &CStr = c"v@:@^vq";
            objc::class_addMethod(
                class,
                sel(c"stream:didOutputSampleBuffer:ofType:"),
                did_output as *const c_void,
                types.as_ptr(),
            );
            objc::objc_registerClassPair(class);
            Ok(class as usize)
        }
    });
    class.clone().map(|c| c as Class).map_err(Into::into)
}

type StartAnswer = Result<(), String>;

extern "C" fn capture_started(block: *mut Block<SyncSender<StartAnswer>>, error: Id) {
    let answer = if error.is_null() { Ok(()) } else { Err(sys::error_text(error)) };
    // SAFETY: the block this handler was built with (leaked, never freed).
    let _ = unsafe { &(*block).context }.send(answer);
}

extern "C" fn capture_stopped(block: *mut Block<SyncSender<()>>, _error: Id) {
    // SAFETY: the block this handler was built with (leaked, never freed).
    let _ = unsafe { &(*block).context }.send(());
}

impl Capture {
    /// Cursor drawn; for bench `observe.rs` only.
    #[cfg(feature = "bench")]
    pub fn start(which: &str, fps: u32, max_width: Option<u32>) -> Res<Self> {
        Self::start_with_marker(which, fps, max_width, true, None)
    }

    /// `shows_cursor` false: viewer draws it (cap `cursor`).
    pub fn start_for_session(
        which: &str,
        fps: u32,
        max_width: Option<u32>,
        shows_cursor: bool,
    ) -> Res<Self> {
        Self::start_with_marker(which, fps, max_width, shows_cursor, None)
    }

    #[cfg(feature = "bench")]
    pub fn start_observing(
        which: &str,
        fps: u32,
        max_width: Option<u32>,
        marker: MarkerConfig,
    ) -> Res<Self> {
        Self::start_with_marker(which, fps, max_width, true, Some(marker))
    }

    fn start_with_marker(
        which: &str,
        fps: u32,
        max_width: Option<u32>,
        shows_cursor: bool,
        #[cfg(feature = "bench")] marker: Option<MarkerConfig>,
        #[cfg(not(feature = "bench"))] marker: Option<()>,
    ) -> Res<Self> {
        // Held until the stream is live, so a list change meanwhile reaches it.
        let mut streams = live_streams().lock().unwrap_or_else(|p| p.into_inner());
        let (generation, excluded) = current_exclusions();
        crate::permissions::require_screen_recording()?;
        let (content, displays) = shareable_displays()?;
        let picked = pick(&displays, which);
        if let Ok((_, id)) = picked {
            raise_refresh_if_asked(id);
        }
        let result = picked.and_then(|(display, id)| {
            let source = Source::Display(display, id);
            let filter = FilterGen::new(generation, 0);
            Self::stream(content, source, fps, max_width, shows_cursor, &excluded, filter, marker)
        });
        release_all(content, &displays);
        let (mut capture, all_found) = result?;
        streams.push((capture.stream as usize, capture.restart.display, capture.filter.clone()));
        capture.registered = true;
        drop(streams);
        if !all_found {
            // A window the app just showed is not listed yet: ask again until it is.
            spawn_apply_exclusions();
        }
        Ok(capture)
    }

    /// One window (from `windows`), fitted to `max_width`. Its watcher re-maps on move, ends on
    /// close/resize ([`Capture::window_news`]). No exclusions apply.
    pub fn start_window(
        id: u32,
        fps: u32,
        max_width: Option<u32>,
        shows_cursor: bool,
    ) -> Res<Self> {
        crate::permissions::require_screen_recording()?;
        let content = shareable_content()?;
        let result = Self::stream_window(content, id, fps, max_width, shows_cursor);
        sys::release(content);
        let mut capture = result?;
        let start = capture.bounds;
        let shared = capture.shared.clone();
        // SAFETY: a close-on-exec dup of the wake pipe's write end, which the sink keeps open;
        // the copy is the watcher's own, closed when it ends.
        let wake = Fd(unsafe { libc::fcntl(capture.wake_write_fd()?, libc::F_DUPFD_CLOEXEC, 0) });
        if wake.0 < 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        capture.watch = Some(super::window::Watch::start(id, start, move |change| {
            {
                let mut shared = shared.lock().unwrap_or_else(|p| p.into_inner());
                match super::window::end_reason(id, &change) {
                    Some(reason) => shared.window.ended = Some(reason),
                    None => {
                        if let super::window::Change::Moved(bounds) = change {
                            shared.window.moved = Some(bounds);
                        }
                    }
                }
            }
            wake.wake();
        }));
        Ok(capture)
    }

    /// Unretained SCWindow `id` of `content`, global frame, streamed size.
    fn find_window(content: Id, id: u32, max_width: Option<u32>) -> Res<(Id, Bounds, (u32, u32))> {
        let frame = super::window::frame(id).ok_or_else(|| format!("window {id} was closed"))?;
        let window = super::window::content_windows(content)
            .into_iter()
            .find(|&w| super::window::window_id(w) == id)
            .ok_or_else(|| format!("window {id} is not a window this Mac can share"))?;
        if !frame.on_screen {
            return Err(format!(
                "window {id} is not on screen (minimized, hidden or on another Space)"
            )
            .into());
        }
        let scale = super::window::display_scale(frame.bounds);
        let size = super::window::pixel_size(frame.bounds, scale, max_width)
            .ok_or_else(|| format!("window {id} is too small to share"))?;
        Ok((window, frame.bounds, size))
    }

    /// Window `id` of the shareable `content`, streamed at its pixel size.
    fn stream_window(
        content: Id,
        id: u32,
        fps: u32,
        max_width: Option<u32>,
        shows_cursor: bool,
    ) -> Res<Self> {
        let _pool = AutoreleasePool::new();
        let (window, bounds, size) = Self::find_window(content, id, max_width)?;
        let source = Source::Window(window, id, bounds, size);
        // One window alone: every frame counts regardless of lists.
        let filter = FilterGen::new(u64::MAX, 0);
        Self::stream(content, source, fps, max_width, shows_cursor, &[], filter, None)
            .map(|made| made.0)
    }

    /// The write end of this capture's wake pipe (its sink's).
    fn wake_write_fd(&self) -> Res<RawFd> {
        let sinks = sinks().lock().unwrap_or_else(|p| p.into_inner());
        sinks
            .iter()
            .find(|(object, _)| *object == self.output as usize)
            .map(|(_, sink)| sink.wake.0)
            .ok_or_else(|| "the capture has no output".into())
    }

    /// Since last call; none for a display.
    pub fn window_news(&self) -> WindowNews {
        std::mem::take(&mut self.shared.lock().unwrap_or_else(|p| p.into_inner()).window)
    }

    #[allow(clippy::too_many_arguments)]
    fn stream(
        content: Id,
        source: Source,
        fps: u32,
        max_width: Option<u32>,
        shows_cursor: bool,
        excluded: &[u32],
        filter: Arc<FilterGen>,
        #[cfg(feature = "bench")] marker: Option<MarkerConfig>,
        #[cfg(not(feature = "bench"))] marker: Option<()>,
    ) -> Res<(Self, bool)> {
        #[cfg(not(feature = "bench"))]
        let _ = marker;
        let _pool = AutoreleasePool::new();
        let (bounds, size, label, display_id, window_id) = match source {
            Source::Display(_, id) => {
                // SAFETY: a display id from ScreenCaptureKit.
                let frame = unsafe { cg::CGDisplayBounds(id) };
                let bounds = Bounds {
                    x: frame.origin.x,
                    y: frame.origin.y,
                    width: frame.size.width,
                    height: frame.size.height,
                };
                let native = native_size(id);
                (bounds, fit(native.0, native.1, max_width), format!("display {id}"), id, None)
            }
            // Window streams skip exclusions; restart refinds by id.
            Source::Window(_, id, bounds, size) => {
                (bounds, size, format!("window {id}"), 0, Some(id))
            }
        };
        let whole_frames = window_id.is_some();
        let scale = f64::from(size.0) / bounds.width.max(1.0);
        // SAFETY: each message below is sent with its documented C signature to the object
        // just created (alloc/init pairs return +1 references this capture releases); `content`
        // and `display` are retained by `start_with_marker` for this call, under the pool above.
        unsafe {
            // First: later error paths release them.
            let (wake_read, wake_write) = wake_pipe()?;
            let class = output_class()?;
            let output = sys::send_id(sys::send_id(class, c"alloc"), c"init");
            let queue = sys::system::dispatch_queue_create(
                c"com.cmuxterm.rd.capture".as_ptr(),
                std::ptr::null(),
            );
            let (content_filter, all_found) = source_filter(content, source, excluded);
            let made = new_stream(content_filter, size, fps, shows_cursor, whole_frames, output);
            let stream = match made {
                Ok(made) => made,
                Err(e) => {
                    sys::release(output);
                    sys::system::dispatch_release(queue);
                    return Err(e);
                }
            };
            let shared = Arc::new(Mutex::new(Shared {
                #[cfg(feature = "bench")]
                presented: marker.map(|_| {
                    crate::observe::PresentedSampleQueue::with_capacity(PRESENTED_QUEUE_CAPACITY)
                }),
                ..Shared::default()
            }));
            let sink = Arc::new(Sink {
                shared: shared.clone(),
                wake: wake_write,
                scale,
                size,
                whole_frames,
                filter: filter.clone(),
                #[cfg(feature = "bench")]
                marker,
            });
            sinks().lock().unwrap_or_else(|p| p.into_inner()).push((output as usize, sink));
            let added = add_output(stream, output, queue);
            let restart = Restart {
                display: display_id,
                window: window_id,
                max_width,
                fps,
                shows_cursor,
                at: Vec::new(),
            };
            let capture = Self {
                stream,
                output,
                queue,
                shared,
                wake_read,
                size,
                bounds,
                added: added.is_ok(),
                restart,
                filter,
                registered: false,
                watch: None,
            };
            added?;
            start_stream(stream)?;
            eprintln!(
                "cmux-rd host: capturing {label} ({}x{} px, {}x{} pt at {},{}), {fps} fps, leaving out {} window(s)",
                size.0, size.1, bounds.width, bounds.height, bounds.x, bounds.y, excluded.len()
            );
            Ok((capture, all_found))
        }
    }

    pub fn size(&self) -> (u32, u32) {
        self.size
    }

    pub fn bounds(&self) -> Bounds {
        self.bounds
    }

    pub fn fd(&self) -> RawFd {
        self.wake_read.0
    }

    /// Restarts a stopped stream, or Err: menu-bar stop ends; else at most [`MAX_RESTARTS`]
    /// per [`RESTART_WINDOW`].
    pub fn recover(&mut self) -> Res<()> {
        let stopped = self.shared.lock().unwrap_or_else(|p| p.into_inner()).stopped.take();
        let Some((code, reason)) = stopped else { return Ok(()) };
        restart_allowed(code, &reason, &mut self.restart.at, Instant::now())?;
        self.restart_stream().map_err(|e| {
            format!("the screen capture stopped ({reason}) and did not restart: {e}").into()
        })
    }

    /// Swaps in a like stream (same output, queue, wake pipe): handles stay valid.
    fn restart_stream(&mut self) -> Res<()> {
        let _pool = AutoreleasePool::new();
        // See `start_with_marker`: held until listed so no exclusion change is missed.
        let mut streams = live_streams().lock().unwrap_or_else(|p| p.into_inner());
        let (generation, excluded) = current_exclusions();
        crate::permissions::require_screen_recording()?;
        let (content, displays) = shareable_displays()?;
        let wanted = self.restart.display;
        let source = match self.restart.window {
            // Same window; encoder size is fixed.
            Some(id) => Self::find_window(content, id, self.restart.max_width).and_then(
                |(window, bounds, size)| {
                    if size != self.size {
                        Err(format!("window {id} changed size while its capture restarted").into())
                    } else {
                        Ok(Source::Window(window, id, bounds, size))
                    }
                },
            ),
            None => displays
                .iter()
                .find(|d| d.1 == wanted)
                .map(|d| Source::Display(d.0, wanted))
                .ok_or_else(|| format!("display {wanted} is no longer there").into()),
        };
        let whole_frames = self.restart.window.is_some();
        let made = source.and_then(|source| {
            // SAFETY: a display or window ScreenCaptureKit just listed and its content (retained
            // until release_all below), this capture's own output, under the pool above.
            unsafe {
                let (filter, all_found) = source_filter(content, source, &excluded);
                new_stream(
                    filter,
                    self.size,
                    self.restart.fps,
                    self.restart.shows_cursor,
                    whole_frames,
                    self.output,
                )
                .map(|stream| (stream, all_found))
            }
        });
        release_all(content, &displays);
        let (stream, all_found) = made?;
        // Swap into the live list before release.
        if self.registered {
            if let Some(entry) = streams.iter_mut().find(|e| e.0 == self.stream as usize) {
                entry.0 = stream as usize;
            }
        }
        // The old stream already stopped: its output leaves it before it is released.
        if self.added {
            let mut error: Id = null_mut();
            // SAFETY: -[SCStream removeStreamOutput:type:error:] on this capture's own stream.
            unsafe {
                msg::<unsafe extern "C" fn(Id, Sel, Id, c_long, *mut Id) -> bool>()(
                    self.stream,
                    sel(c"removeStreamOutput:type:error:"),
                    self.output,
                    OUTPUT_SCREEN,
                    &raw mut error,
                );
            }
        }
        sys::release(self.stream);
        self.stream = stream;
        self.added = false;
        add_output(stream, self.output, self.queue)?;
        self.added = true;
        start_stream(stream)?;
        // Every frame of the new stream is filtered with the list read above.
        self.filter.applied(generation, mach_now());
        drop(streams);
        if !all_found {
            spawn_apply_exclusions();
        }
        eprintln!(
            "cmux-rd host: the screen capture restarted, leaving out {} window(s)",
            excluded.len()
        );
        Ok(())
    }

    fn clear_wakes(&self) {
        let mut scratch = [0u8; 256];
        // SAFETY: reading into a local buffer from our non-blocking read end.
        while unsafe { libc::read(self.wake_read.0, scratch.as_mut_ptr().cast(), scratch.len()) }
            > 0
        {}
    }

    /// Waits on the wake pipe until `done`.
    fn wait_for(&self, timeout_ns: u64, done: impl Fn(&Shared) -> bool) -> Res<()> {
        let deadline = crate::clock::now_ns() + timeout_ns;
        loop {
            if done(&self.shared.lock().unwrap_or_else(|p| p.into_inner())) {
                return Ok(());
            }
            let left = deadline.saturating_sub(crate::clock::now_ns());
            if left == 0 {
                return Err(
                    "no frame from the display within 3 s (is Screen Recording allowed?)".into()
                );
            }
            wait_readable(&[self.wake_read.0], Some(left))?;
            self.clear_wakes();
        }
    }

    /// SECURITY: waits for a frame filtered by the newest exclusion list, so a capture opened in
    /// `serve`'s handshake shows nothing predating `exclude_windows`. A still screen sends no
    /// frame, so none in [`FRESH_FRAME`] restarts the stream.
    pub fn ready(&mut self, timeout_ns: u64) -> Res<()> {
        // The stream runs once any frame came, kept or dropped.
        self.wait_for(timeout_ns, |s| s.newest.is_some() || s.dropped)?;
        let fresh = u64::try_from(FRESH_FRAME.as_nanos()).unwrap_or(u64::MAX).min(timeout_ns);
        if self.wait_for(fresh, filtered_with_newest_list).is_ok() {
            return Ok(());
        }
        eprintln!(
            "cmux-rd host: no frame without the newest excluded windows yet; restarting the capture"
        );
        self.stop_stream();
        self.restart_stream()?;
        self.wait_for(timeout_ns, filtered_with_newest_list)
    }

    /// Bounded stop for `restart_stream`.
    fn stop_stream(&self) {
        let _pool = AutoreleasePool::new();
        let (tx, rx) = sync_channel::<()>(1);
        let stopped = block(capture_stopped as *const c_void, c"v@?@", tx);
        // SAFETY: -[SCStream stopCaptureWithCompletionHandler:] on this capture's own stream.
        unsafe {
            msg::<unsafe extern "C" fn(Id, Sel, *mut c_void)>()(
                self.stream,
                sel(c"stopCaptureWithCompletionHandler:"),
                stopped.cast(),
            );
        }
        let _ = rx.recv_timeout(STOP_TIMEOUT);
    }

    /// Damage since the last call.
    pub fn drain(&self, out: &mut Vec<Rect>) {
        self.clear_wakes();
        out.append(&mut self.shared.lock().unwrap_or_else(|p| p.into_inner()).dirty);
    }

    /// Newest frame (kept for recovery keyframes), with times when SCK gave them.
    #[cfg(feature = "bench")]
    pub fn newest(&self) -> Option<(PixelBuffer, Option<(u64, u64)>)> {
        self.frames().newest()
    }

    /// A reader of the newest frame for the session's encode thread.
    pub fn frames(&self) -> Frames {
        Frames(self.shared.clone())
    }

    #[cfg(feature = "bench")]
    pub fn take_presented(&self) -> PresentedBatch {
        self.clear_wakes();
        let mut shared = self.shared.lock().unwrap_or_else(|p| p.into_inner());
        shared.dirty.clear();
        PresentedBatch {
            samples: shared.presented.as_mut().map_or_else(Vec::new, |queue| queue.take()),
            queue_overflow: shared.presented.as_ref().is_some_and(|queue| queue.overflowed()),
        }
    }
}

/// A [`Capture`]'s newest frame, read by the encode thread.
pub struct Frames(Arc<Mutex<Shared>>);

impl Frames {
    /// Newest frame (kept for recovery keyframes), with times when SCK gave them.
    pub fn newest(&self) -> Option<(PixelBuffer, Option<(u64, u64)>)> {
        let shared = self.0.lock().unwrap_or_else(|p| p.into_inner());
        shared.newest.clone().map(|frame| (frame, shared.newest_times))
    }
}

impl Drop for Capture {
    fn drop(&mut self) {
        // The window watcher first: it writes into this capture's state.
        drop(self.watch.take());
        // Unlist first so no exclusion update messages it after release.
        if self.registered {
            live_streams()
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .retain(|(stream, _, _)| *stream != self.stream as usize);
        }
        let _pool = AutoreleasePool::new();
        let (tx, rx) = sync_channel::<()>(1);
        let stopped = block(capture_stopped as *const c_void, c"v@?@", tx);
        // SAFETY: each message is sent with its documented C signature to this capture's own
        // stream. The output leaves the stream first, then the stop is awaited (bounded), so no
        // frame reaches the output after it is released.
        unsafe {
            if self.added {
                let mut error: Id = null_mut();
                msg::<unsafe extern "C" fn(Id, Sel, Id, c_long, *mut Id) -> bool>()(
                    self.stream,
                    sel(c"removeStreamOutput:type:error:"),
                    self.output,
                    OUTPUT_SCREEN,
                    &raw mut error,
                );
            }
            msg::<unsafe extern "C" fn(Id, Sel, *mut c_void)>()(
                self.stream,
                sel(c"stopCaptureWithCompletionHandler:"),
                stopped.cast(),
            );
        }
        let _ = rx.recv_timeout(STOP_TIMEOUT);
        sinks()
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .retain(|(object, _)| *object != self.output as usize);
        sys::release(self.stream);
        sys::release(self.output);
        // SAFETY: the queue this capture created; ScreenCaptureKit retains it while it uses it.
        unsafe { sys::system::dispatch_release(self.queue) };
    }
}

#[cfg(test)]
#[path = "capture_tests.rs"]
mod tests;
