//! Per-attachment bounded stream taps, snapshot backlog/coalescing state, and raw DEFLATE chunking.
//!
//! Replaces the global broadcast channel so every attached terminal viewer is registered
//! atomically under the terminal screen lock, never silently drops bytes, never cross-lags
//! other terminals, and supports both legacy byte-replay (`vt-state`/`resized`/`overflow`)
//! and GHOSTSNP snapshot (`snapshot`/`digest`/`snapshot-request`/`set-attach-visibility`) modes.

use crate::colors::TerminalColors;
use crate::replay::{HISTORY_CHUNK_BYTES, LocalReadySnapshot, ScrollPosition, VtReplayBundle};
use flate2::Compression;
use flate2::write::DeflateEncoder;
use std::collections::VecDeque;
use std::io::Write;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::Notify;

/// Maximum queued frame count per attachment tap (matching `cmux-tui-core`).
pub const ATTACH_STREAM_CAPACITY: usize = 256;
/// Byte budget for legacy byte-replay taps before emitting `overflow`.
pub const ATTACH_STREAM_MAX_BYTES: usize = 16 * 1024 * 1024;
/// Default viewer backlog cap for snapshot mode (clamped to `[64 KiB, 8 MiB]`).
pub const DEFAULT_VIEWER_BACKLOG_BYTES: usize = 8 * 1024 * 1024;
pub const MIN_VIEWER_BACKLOG_BYTES: usize = 64 * 1024;
pub const MAX_VIEWER_BACKLOG_BYTES: usize = 8 * 1024 * 1024;
/// Hidden snapshot viewer output flush cap.
pub const HIDDEN_BATCH_MAX_BYTES: usize = 256 * 1024;
/// Minimum interval between requested snapshots (`snapshot-request`).
pub const SNAPSHOT_REQUEST_MIN_INTERVAL: Duration = Duration::from_millis(500);
/// Idle interval before emitting a screen digest event on snapshot attachments.
pub const SNAPSHOT_DIGEST_IDLE: Duration = Duration::from_secs(2);

/// Atomic stream coordinates updated strictly while holding the terminal screen lock.
#[derive(Debug, Default)]
pub struct SnapshotStreamPosition {
    generation: AtomicU64,
    offset: AtomicU64,
}

impl SnapshotStreamPosition {
    pub fn load(&self) -> (u64, u64) {
        (
            self.generation.load(Ordering::Acquire),
            self.offset.load(Ordering::Acquire),
        )
    }

    pub fn advance_output(&self, len: usize) -> u64 {
        self.offset.fetch_add(len as u64, Ordering::AcqRel) + len as u64
    }

    pub fn bump_generation(&self) -> u64 {
        self.generation.fetch_add(1, Ordering::AcqRel) + 1
    }
}

/// One ordered event delivered through a per-attachment tap.
#[derive(Debug, Clone)]
pub enum AttachFrame {
    Output(Vec<u8>),
    OutputWithColors {
        output: Vec<u8>,
        colors: Box<TerminalColors>,
    },
    ColorsChanged(Box<TerminalColors>),
    Resized(Arc<VtReplayBundle>),
    LocalReady(Arc<LocalReadySnapshot>),
    ScrollChanged(ScrollPosition),
    Exited,
}

/// Next event popped by an attachment consumer task.
#[derive(Debug, Clone)]
pub enum TapEvent {
    Frame(AttachFrame),
    /// Snapshot mode: consumer should take a fresh READY + history snapshot under screen lock.
    NeedsSnapshot,
    /// Legacy byte-replay mode: consumer fell behind and must emit `overflow` and disconnect.
    Overflow,
    /// Stream ended cleanly (terminal exited or detached).
    Closed,
}

/// Configuration for one registered attachment tap.
#[derive(Debug, Clone, Copy)]
pub struct AttachTapConfig {
    pub snapshot_mode: bool,
    pub local_history: bool,
    pub resumes_pending_sequence: bool,
    pub max_retained_bytes: usize,
}

impl AttachTapConfig {
    pub fn byte_replay(resumes_pending_sequence: bool) -> Self {
        Self {
            snapshot_mode: false,
            local_history: false,
            resumes_pending_sequence,
            max_retained_bytes: ATTACH_STREAM_MAX_BYTES,
        }
    }

    pub fn snapshot(local_history: bool, viewer_backlog_bytes: Option<usize>) -> Self {
        let cap = viewer_backlog_bytes
            .unwrap_or(DEFAULT_VIEWER_BACKLOG_BYTES)
            .clamp(MIN_VIEWER_BACKLOG_BYTES, MAX_VIEWER_BACKLOG_BYTES);
        Self {
            snapshot_mode: true,
            local_history,
            resumes_pending_sequence: true,
            max_retained_bytes: cap,
        }
    }
}

struct TapQueue {
    frames: VecDeque<AttachFrame>,
    latest_scroll: Option<ScrollPosition>,
    retained_bytes: usize,
    needs_snapshot: bool,
    snapshot_deferred: bool,
    overflowed: bool,
    closed: bool,
    receiver_alive: bool,
}

struct TapShared {
    id: u64,
    cfg: AttachTapConfig,
    canceled: AtomicBool,
    queue: Mutex<TapQueue>,
    notify: Notify,
}

/// Producer handle stored in `SessionInner::taps`.
#[derive(Clone)]
pub struct AttachTap {
    shared: Arc<TapShared>,
}

/// Consumer handle owned by one attached connection task.
pub struct AttachTapReceiver {
    shared: Arc<TapShared>,
}

/// Shared visibility & `snapshot-request` rate-limit gate for a snapshot attachment.
#[derive(Clone)]
pub struct SnapshotGate {
    inner: Arc<Mutex<SnapshotGateState>>,
    notify: Arc<Notify>,
}

struct SnapshotGateState {
    visible: bool,
    last_snapshot_at: Option<Instant>,
    deferred_due: Option<Instant>,
    pending_request: bool,
    pending_request_id: Option<String>,
}

/// Outcome of a `snapshot-request` RPC against a `SnapshotGate`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SnapshotRequestOutcome {
    Accepted,
    Collapsed,
    Throttled { retry_after_ms: u64 },
}

impl SnapshotGate {
    pub fn new() -> Self {
        Self {
            inner: Arc::new(Mutex::new(SnapshotGateState {
                visible: true,
                last_snapshot_at: Some(Instant::now()),
                deferred_due: None,
                pending_request: false,
                pending_request_id: None,
            })),
            notify: Arc::new(Notify::new()),
        }
    }

    pub fn is_hidden(&self) -> bool {
        !self.inner.lock().unwrap_or_else(|e| e.into_inner()).visible
    }

    pub fn set_visible(&self, visible: bool) -> bool {
        let mut st = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let changed = st.visible != visible;
        st.visible = visible;
        drop(st);
        self.notify.notify_one();
        changed
    }

    pub fn mark_snapshot_sent(&self, now: Instant) {
        let mut st = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        st.last_snapshot_at = Some(now);
        st.pending_request = false;
        st.pending_request_id = None;
        st.deferred_due = None;
    }

    pub fn request_snapshot(
        &self,
        now: Instant,
        request_id: Option<String>,
    ) -> SnapshotRequestOutcome {
        let mut st = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if st.pending_request {
            if let Some(id) = request_id {
                st.pending_request_id = Some(id);
            }
            return SnapshotRequestOutcome::Collapsed;
        }
        if let Some(last) = st.last_snapshot_at {
            let elapsed = now.saturating_duration_since(last);
            if elapsed < SNAPSHOT_REQUEST_MIN_INTERVAL {
                let rem = SNAPSHOT_REQUEST_MIN_INTERVAL.saturating_sub(elapsed);
                st.deferred_due = Some(last + SNAPSHOT_REQUEST_MIN_INTERVAL);
                st.pending_request = true;
                st.pending_request_id = request_id;
                drop(st);
                self.notify.notify_one();
                return SnapshotRequestOutcome::Throttled {
                    retry_after_ms: (rem.as_millis() as u64).max(1),
                };
            }
        }
        st.pending_request = true;
        st.pending_request_id = request_id;
        st.deferred_due = None;
        drop(st);
        self.notify.notify_one();
        SnapshotRequestOutcome::Accepted
    }

    /// True if an immediate (non-deferred) `snapshot-request` is due right now.
    pub fn take_due_request(&self, now: Instant) -> bool {
        let mut st = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if !st.pending_request {
            return false;
        }
        if let Some(due) = st.deferred_due {
            if now < due {
                return false;
            }
            st.deferred_due = None;
        }
        true
    }

    pub fn next_deferred_deadline(&self) -> Option<Instant> {
        let st = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if st.pending_request {
            st.deferred_due
        } else {
            None
        }
    }

    pub fn notified(&self) -> tokio::sync::futures::Notified<'_> {
        self.notify.notified()
    }
}

impl Default for SnapshotGate {
    fn default() -> Self {
        Self::new()
    }
}

static NEXT_TAP_ID: AtomicU64 = AtomicU64::new(1);

impl AttachTap {
    pub fn pair(cfg: AttachTapConfig) -> (Self, AttachTapReceiver) {
        let shared = Arc::new(TapShared {
            id: NEXT_TAP_ID.fetch_add(1, Ordering::Relaxed),
            cfg,
            canceled: AtomicBool::new(false),
            queue: Mutex::new(TapQueue {
                frames: VecDeque::with_capacity(16),
                latest_scroll: None,
                retained_bytes: 0,
                needs_snapshot: false,
                snapshot_deferred: false,
                overflowed: false,
                closed: false,
                receiver_alive: true,
            }),
            notify: Notify::new(),
        });
        (
            Self {
                shared: Arc::clone(&shared),
            },
            AttachTapReceiver { shared },
        )
    }

    pub fn id(&self) -> u64 {
        self.shared.id
    }

    pub fn is_snapshot(&self) -> bool {
        self.shared.cfg.snapshot_mode
    }

    pub fn resumes_pending_sequence(&self) -> bool {
        self.shared.cfg.resumes_pending_sequence
    }

    pub fn is_canceled(&self) -> bool {
        self.shared.canceled.load(Ordering::Acquire)
    }

    pub fn cancel(&self) {
        self.shared.canceled.store(true, Ordering::Release);
        let mut q = self.shared.queue.lock().unwrap_or_else(|e| e.into_inner());
        q.closed = true;
        drop(q);
        self.shared.notify.notify_one();
    }

    /// True if this tap can accept a zero-history `LocalReadySnapshot` right at a resize cut.
    pub fn wants_local_ready(&self) -> bool {
        if !self.shared.cfg.snapshot_mode || !self.shared.cfg.local_history || self.is_canceled() {
            return false;
        }
        let q = self.shared.queue.lock().unwrap_or_else(|e| e.into_inner());
        q.receiver_alive && !q.closed && !q.needs_snapshot && !q.snapshot_deferred
    }

    /// Push a frame onto this tap. Returns `false` if the tap is dead and should be pruned.
    pub fn try_send(&self, frame: AttachFrame) -> bool {
        if self.is_canceled() {
            return false;
        }
        let mut q = self.shared.queue.lock().unwrap_or_else(|e| e.into_inner());
        if !q.receiver_alive || q.closed || q.overflowed {
            return false;
        }

        if matches!(frame, AttachFrame::Exited) {
            q.frames.push_back(AttachFrame::Exited);
            q.closed = true;
            drop(q);
            self.shared.notify.notify_one();
            return false;
        }

        if self.shared.cfg.snapshot_mode {
            if q.snapshot_deferred {
                q.snapshot_deferred = false;
                fall_behind(&mut q);
                drop(q);
                self.shared.notify.notify_one();
                return true;
            }
            if q.needs_snapshot {
                // Pending snapshot supersedes everything until worker finishes snapshot under lock.
                return true;
            }
            if matches!(frame, AttachFrame::Resized(_)) {
                fall_behind(&mut q);
                drop(q);
                self.shared.notify.notify_one();
                return true;
            }
        }

        // Coalesce ScrollChanged into a single latest slot so burst output never floods
        // scroll-changed frames or breaks adjacent Output coalescing.
        if let AttachFrame::ScrollChanged(pos) = frame {
            q.latest_scroll = Some(pos);
            drop(q);
            self.shared.notify.notify_one();
            return true;
        }

        // For byte-mode taps, a Resized replay supersedes any still-queued pre-resize frames.
        if matches!(frame, AttachFrame::Resized(_)) {
            q.frames.clear();
            q.retained_bytes = 0;
            q.latest_scroll = None;
        }

        // Coalesce adjacent plain Output chunks in place up to max_retained_bytes.
        if let AttachFrame::Output(ref incoming) = frame {
            let cur_retained = q.retained_bytes;
            let mut merged_retained = None;
            if let Some(AttachFrame::Output(last)) = q.frames.back_mut() {
                let projected = cur_retained.saturating_add(incoming.len());
                if projected <= self.shared.cfg.max_retained_bytes {
                    last.extend_from_slice(incoming);
                    merged_retained = Some(projected);
                }
            }
            if let Some(new_retained) = merged_retained {
                q.retained_bytes = new_retained;
                drop(q);
                self.shared.notify.notify_one();
                return true;
            }
        }

        let added = frame_retained_bytes(&frame);
        let over_frames = q.frames.len() >= ATTACH_STREAM_CAPACITY;
        let over_bytes =
            q.retained_bytes.saturating_add(added) > self.shared.cfg.max_retained_bytes;
        if over_frames || over_bytes {
            if self.shared.cfg.snapshot_mode {
                fall_behind(&mut q);
                drop(q);
                self.shared.notify.notify_one();
                return true;
            }
            q.frames.clear();
            q.latest_scroll = None;
            q.retained_bytes = 0;
            q.overflowed = true;
            self.shared.canceled.store(true, Ordering::Release);
            drop(q);
            self.shared.notify.notify_one();
            return false;
        }

        q.retained_bytes = q.retained_bytes.saturating_add(added);
        q.frames.push_back(frame);
        drop(q);
        self.shared.notify.notify_one();
        true
    }

    /// Force a snapshot viewer to resync via a fresh READY + history snapshot.
    pub fn mark_needs_snapshot(&self) {
        if !self.shared.cfg.snapshot_mode {
            return;
        }
        let mut q = self.shared.queue.lock().unwrap_or_else(|e| e.into_inner());
        fall_behind(&mut q);
        drop(q);
        self.shared.notify.notify_one();
    }
}

impl AttachTapReceiver {
    pub fn id(&self) -> u64 {
        self.shared.id
    }

    pub fn try_recv(&self) -> Option<TapEvent> {
        let mut q = self.shared.queue.lock().unwrap_or_else(|e| e.into_inner());
        pop_event(&mut q)
    }

    pub async fn recv(&self) -> TapEvent {
        loop {
            let notified = self.shared.notify.notified();
            if let Some(ev) = self.try_recv() {
                return ev;
            }
            notified.await;
        }
    }

    /// True if there is no queued live event waiting right now (so history chunks may stream).
    pub fn is_idle(&self) -> bool {
        let q = self.shared.queue.lock().unwrap_or_else(|e| e.into_inner());
        q.frames.is_empty() && q.latest_scroll.is_none() && !q.needs_snapshot && !q.overflowed
    }

    /// Called while holding the terminal screen lock right after encoding a fresh snapshot.
    pub fn finish_snapshot_locked(&self) {
        let mut q = self.shared.queue.lock().unwrap_or_else(|e| e.into_inner());
        q.frames.clear();
        q.latest_scroll = None;
        q.retained_bytes = 0;
        q.needs_snapshot = false;
        q.snapshot_deferred = false;
    }

    /// Called when `encode_snapshot` failed due to >1 MiB unfinished escape sequence.
    pub fn defer_snapshot_locked(&self) {
        let mut q = self.shared.queue.lock().unwrap_or_else(|e| e.into_inner());
        q.frames.clear();
        q.latest_scroll = None;
        q.retained_bytes = 0;
        q.needs_snapshot = false;
        q.snapshot_deferred = true;
    }

    pub fn request_resync(&self) {
        let mut q = self.shared.queue.lock().unwrap_or_else(|e| e.into_inner());
        fall_behind(&mut q);
        drop(q);
        self.shared.notify.notify_one();
    }
}

impl Drop for AttachTapReceiver {
    fn drop(&mut self) {
        self.shared.canceled.store(true, Ordering::Release);
        let mut q = self.shared.queue.lock().unwrap_or_else(|e| e.into_inner());
        q.receiver_alive = false;
        q.frames.clear();
        q.latest_scroll = None;
        q.retained_bytes = 0;
    }
}

fn fall_behind(q: &mut TapQueue) {
    q.frames.clear();
    q.latest_scroll = None;
    q.retained_bytes = 0;
    q.needs_snapshot = true;
}

fn pop_event(q: &mut TapQueue) -> Option<TapEvent> {
    if q.overflowed {
        q.overflowed = false;
        q.closed = true;
        return Some(TapEvent::Overflow);
    }
    if q.needs_snapshot {
        return Some(TapEvent::NeedsSnapshot);
    }
    if let Some(frame) = q.frames.pop_front() {
        let bytes = frame_retained_bytes(&frame);
        q.retained_bytes = q.retained_bytes.saturating_sub(bytes);
        return Some(TapEvent::Frame(frame));
    }
    if let Some(pos) = q.latest_scroll.take() {
        return Some(TapEvent::Frame(AttachFrame::ScrollChanged(pos)));
    }
    if q.closed {
        return Some(TapEvent::Closed);
    }
    None
}

fn frame_retained_bytes(frame: &AttachFrame) -> usize {
    match frame {
        AttachFrame::Output(b) => b.len(),
        AttachFrame::OutputWithColors { output, .. } => output.len() + 128,
        AttachFrame::ColorsChanged(_) => 128,
        AttachFrame::Resized(r) => r.bytes.len() + r.pending_sequence.len() + 256,
        AttachFrame::LocalReady(r) => r.ready.len() + 256,
        AttachFrame::ScrollChanged(_) | AttachFrame::Exited => 32,
    }
}

/// One raw RFC 1951 DEFLATE compressed history chunk ready for `snapshot {phase: "history"}`.
#[derive(Debug, Clone)]
pub struct DeflatedHistoryChunk {
    pub compressed: Vec<u8>,
    pub raw_bytes: usize,
    pub done: bool,
}

/// Split a GHOSTSNP history tail into independently raw-DEFLATE-compressed chunks (`<= 1 MiB` raw).
///
/// Uses raw RFC 1951 DEFLATE (NO zlib/gzip header) at level 1, matching Apple's
/// `COMPRESSION_ZLIB` / `TerminalSnapshotInflate.swift` and `cmux-tui-core`.
pub fn deflate_history_chunks(history: &[u8]) -> Result<Vec<DeflatedHistoryChunk>, String> {
    if history.is_empty() {
        return Ok(Vec::new());
    }
    let chunk_size = HISTORY_CHUNK_BYTES.max(1);
    let total_chunks = history.len().div_ceil(chunk_size);
    let mut out = Vec::with_capacity(total_chunks);
    for (idx, slice) in history.chunks(chunk_size).enumerate() {
        let mut enc = DeflateEncoder::new(Vec::new(), Compression::fast());
        enc.write_all(slice)
            .map_err(|e| format!("deflate write failed: {e}"))?;
        let compressed = enc
            .finish()
            .map_err(|e| format!("deflate finish failed: {e}"))?;
        out.push(DeflatedHistoryChunk {
            compressed,
            raw_bytes: slice.len(),
            done: idx + 1 == total_chunks,
        });
    }
    Ok(out)
}
