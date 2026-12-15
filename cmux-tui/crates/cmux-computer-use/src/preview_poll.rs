//! The live preview's window streams for a worker whose platform streams
//! none of its own (the Rust worker: a Release or NIGHTLY Mac's Screen
//! Sharing helper, Linux): the cards' windows ([`crate::preview`]) are
//! captured a few times a second through the engine's own window capture
//! ([`crate::engine::Engine::preview_capture`], which checks the policy
//! for every frame), scaled down, and sent to the hub as JPEG. A window
//! whose pixels did not change sends no frame; nothing is captured while no
//! card runs or nobody watches (the hub streams no window then), and a done
//! card's window is only checked for its close.
//! cmux Remote's Swift worker streams with ScreenCaptureKit instead
//! (`PreviewStreams.swift`).

use std::collections::HashMap;
use std::hash::{Hash, Hasher};
use std::sync::{Arc, Condvar, Mutex, OnceLock, PoisonError, Weak};
use std::time::{Duration, Instant};

use crate::desktop::RawFrame;
use crate::preview::{PreviewHub, PreviewSource};

/// Captures per second at most (a one-shot capture costs more than a
/// stream's frame, so fewer than the hub's [`crate::preview::FPS`]).
pub const POLL_FPS: u32 = 4;
/// JPEG quality: the card is small; the expanded card still reads.
pub const QUALITY: u8 = 70;

/// One preview capture of a window.
pub enum Capture {
    Frame(RawFrame),
    /// The window is gone: its cards go.
    Closed,
    /// Nothing this time (its app is not allowed now, the screen is locked,
    /// the capture failed).
    Skip,
}

/// Where the frames come from (the engine; a test's own).
pub trait FrameSource: Send + Sync {
    fn preview_capture(&self, window: &str) -> Capture;
    /// Whether `window` is still open (no pixels read): a done card's
    /// window is only watched for its close.
    fn window_open(&self, window: &str) -> bool;
}

impl FrameSource for crate::engine::Engine {
    fn preview_capture(&self, window: &str) -> Capture {
        crate::engine::Engine::preview_capture(self, window)
    }
    fn window_open(&self, window: &str) -> bool {
        crate::engine::Engine::preview_window_open(self, window)
    }
}

#[derive(Default)]
struct Wanted {
    windows: Vec<String>,
    long_side: u32,
    fps: u32,
    generation: u64,
    stopped: bool,
}

#[derive(Default)]
struct Shared {
    wanted: Mutex<Wanted>,
    changed: Condvar,
    hub: OnceLock<Weak<PreviewHub>>,
    frames: OnceLock<Weak<dyn FrameSource>>,
    started: std::sync::atomic::AtomicBool,
}

/// A [`PreviewSource`] that polls the engine's window capture.
#[derive(Default)]
pub struct PollingPreview {
    shared: Arc<Shared>,
}

impl PollingPreview {
    pub fn new() -> Self {
        Self::default()
    }

    /// Connects it to the engine it was given to (the hub exists only once
    /// the engine does). Frames stop when the engine goes.
    pub fn attach(&self, hub: &Arc<PreviewHub>, frames: Weak<dyn FrameSource>) {
        {
            // Publish attachment under the same mutex as the wait predicate
            // so the notification cannot race the worker entering its wait.
            let _wanted = self.shared.wanted.lock().unwrap_or_else(PoisonError::into_inner);
            let _ = self.shared.hub.set(Arc::downgrade(hub));
            let _ = self.shared.frames.set(frames);
        }
        self.shared.changed.notify_all();
    }

    fn start(&self) {
        if self.shared.started.swap(true, std::sync::atomic::Ordering::SeqCst) {
            return;
        }
        let shared = Arc::clone(&self.shared);
        let spawned =
            std::thread::Builder::new().name("cmux-cu-preview".into()).spawn(move || run(&shared));
        if spawned.is_err() {
            self.shared.started.store(false, std::sync::atomic::Ordering::SeqCst);
        }
    }
}

impl Drop for PollingPreview {
    fn drop(&mut self) {
        {
            let mut wanted = self.shared.wanted.lock().unwrap_or_else(PoisonError::into_inner);
            wanted.stopped = true;
        }
        // The worker may be sleeping with no windows and no more stream
        // updates will arrive. Wake it without joining (the last owner can
        // be released by the polling thread itself).
        self.shared.changed.notify_all();
    }
}

impl PreviewSource for PollingPreview {
    fn stream(&self, windows: &[String], long_side: u32, fps: u32, generation: u64) {
        {
            let mut wanted = self.shared.wanted.lock().unwrap_or_else(PoisonError::into_inner);
            // Hub changes publish stream requests after releasing the hub's
            // mutex, so concurrent callers can arrive out of generation order.
            // Compare serial numbers modulo u64, as the hub wraps its counter.
            // Reject an older (or half-range ambiguous) request before it can
            // replace a newer window set, including an empty stop request.
            if generation.wrapping_sub(wanted.generation) >= (1_u64 << 63) {
                return;
            }
            wanted.windows = windows.to_vec();
            wanted.long_side = long_side;
            wanted.fps = fps;
            wanted.generation = generation;
        }
        self.shared.changed.notify_all();
        if !windows.is_empty() {
            self.start();
        }
    }
}

fn digest(width: u16, height: u16, rgba: &[u8]) -> u64 {
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    width.hash(&mut hasher);
    height.hash(&mut hasher);
    rgba.hash(&mut hasher);
    hasher.finish()
}

/// A scaled-down JPEG of `frame`, or None when it cannot be encoded.
pub fn encode(frame: &RawFrame, long_side: u32) -> Option<(u64, Vec<u8>)> {
    encode_if_changed(frame, long_side, None)
}

fn encode_if_changed(
    frame: &RawFrame,
    long_side: u32,
    previous: Option<u64>,
) -> Option<(u64, Vec<u8>)> {
    encode_with(frame, long_side, previous, |w, h, rgba| {
        let mut out = Vec::new();
        jpeg_encoder::Encoder::new(&mut out, QUALITY)
            .encode(rgba, w, h, jpeg_encoder::ColorType::Rgba)
            .ok()?;
        Some(out)
    })
}

// Check the fingerprint before allocating a JPEG or invoking the encoder.
// Include the dimensions: the same bytes can describe differently sized images.
fn encode_with(
    frame: &RawFrame,
    long_side: u32,
    previous: Option<u64>,
    encoder: impl FnOnce(u16, u16, &[u8]) -> Option<Vec<u8>>,
) -> Option<(u64, Vec<u8>)> {
    let (width, height, rgba) = crate::frame::downscale_pixels(frame, long_side.max(1));
    let (w, h) = (u16::try_from(width).ok()?, u16::try_from(height).ok()?);
    if w == 0 || h == 0 {
        return None;
    }
    let hash = digest(w, h, &rgba);
    if previous == Some(hash) {
        return None;
    }
    Some((hash, encoder(w, h, &rgba)?))
}

struct PollPass<'a> {
    windows: &'a [String],
    long_side: u32,
    generation: u64,
}

// Poll a snapshot of the requested window set.
fn poll_windows<'a>(
    shared: &Shared,
    hub: &PreviewHub,
    frames: &dyn FrameSource,
    pass: PollPass<'a>,
    start_after: Option<&str>,
    last: &mut HashMap<String, u64>,
) -> Option<&'a str> {
    let PollPass { windows, long_side, generation } = pass;
    let current = || {
        shared.wanted.lock().unwrap_or_else(PoisonError::into_inner).generation == generation
    };
    // The hub supplies sorted, deduplicated windows. Resume at the
    // successor of the last attempt even if that window was removed.
    let start = start_after.map_or(0, |after| windows.partition_point(|w| w.as_str() <= after));
    let mut attempted = None;
    for window in windows[start..].iter().chain(&windows[..start]) {
        // A newer stream request supersedes every remaining capture in this pass.
        if !current() {
            break;
        }
        attempted = Some(window.as_str());
        // A done card's later frames are the person's, never shown: only its close counts.
        if !hub.running(window) {
            last.remove(window);
            if !frames.window_open(window) {
                hub.window_closed_for_generation(window, generation);
            }
            continue;
        }
        let capture = frames.preview_capture(window);
        // Capture itself can block. Avoid scaling or encoding a frame from a
        // pass that was replaced in the meantime. The hub still validates
        // the generation on publication.
        if !current() {
            break;
        }
        match capture {
            Capture::Frame(frame) => {
                let Some((hash, jpeg)) =
                    encode_if_changed(&frame, long_side, last.get(window).copied())
                else {
                    continue;
                };
                last.insert(window.clone(), hash);
                hub.frame_for_generation(window, generation, &jpeg);
            }
            Capture::Closed => {
                last.remove(window);
                hub.window_closed_for_generation(window, generation);
            }
            Capture::Skip => {}
        }
    }
    attempted
}

fn run(shared: &Shared) {
    let mut last: HashMap<String, u64> = HashMap::new();
    let mut last_generation = None;
    let mut last_attempted: Option<String> = None;
    loop {
        let (windows, long_side, fps, generation) = {
            let mut wanted = shared.wanted.lock().unwrap_or_else(PoisonError::into_inner);
            while !wanted.stopped
                && (wanted.windows.is_empty()
                    || shared.hub.get().is_none()
                    || shared.frames.get().is_none())
            {
                wanted = shared.changed.wait(wanted).unwrap_or_else(PoisonError::into_inner);
            }
            if wanted.stopped {
                return;
            }
            (wanted.windows.clone(), wanted.long_side, wanted.fps, wanted.generation)
        };
        let started = Instant::now();
        let (Some(hub), Some(frames)) =
            (shared.hub.get().and_then(Weak::upgrade), shared.frames.get().and_then(Weak::upgrade))
        else {
            // The engine is gone: so is every card.
            return;
        };
        // A new set (a card came or went): every card gets a first frame.
        if last_generation != Some(generation) {
            last.clear();
            last_generation = Some(generation);
        }
        if let Some(attempted) = poll_windows(
            shared,
            &hub,
            frames.as_ref(),
            PollPass { windows: &windows, long_side, generation },
            last_attempted.as_deref(),
            &mut last,
        ) {
            last_attempted = Some(attempted.to_owned());
        }
        last.retain(|window, _| windows.contains(window));
        drop((hub, frames));
        let period = Duration::from_millis(1000 / u64::from(fps.clamp(1, POLL_FPS)));
        let wanted = shared.wanted.lock().unwrap_or_else(PoisonError::into_inner);
        let left = period.saturating_sub(started.elapsed());
        if !wanted.stopped && !left.is_zero() && wanted.generation == generation {
            // A new set wakes it early.
            let _ = shared
                .changed
                .wait_timeout_while(wanted, left, |w| !w.stopped && w.generation == generation)
                .unwrap_or_else(PoisonError::into_inner);
        }
    }
}

#[cfg(test)]
#[path = "preview_poll_tests.rs"]
mod tests;
