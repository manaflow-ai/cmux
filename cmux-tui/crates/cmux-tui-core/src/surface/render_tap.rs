//! Render attach plumbing: render frames, per-attachment render taps with
//! bounded queues, the render hub, and the initial graphics snapshot.

use super::*;
use crate::panic_free::RecoverPoison;

/// One immutable terminal frame plus retained-history metadata captured with it.
#[derive(Debug, Clone)]
pub struct SurfaceRenderFrame {
    pub frame: RenderFrame,
    pub content_generation: u64,
    pub scrollback_rows: u32,
    pub history_epoch: u64,
    pub pointer_semantics: TerminalPointerSemanticSnapshot,
    pub palette_colors: [Rgb; 256],
    pub palette_overridden: [bool; 256],
}

/// Live events delivered to one protocol-v7 render attachment.
#[derive(Debug, Clone)]
pub enum RenderAttachFrame {
    Frame(Arc<SurfaceRenderFrame>),
    ScrollChanged { offset: u64, at_bottom: bool },
}

/// A tap's undrained events, coalesced in stream order: at most one
/// `scroll-changed` before the pending frame, the frame, and at most one
/// `scroll-changed` after it. A newer position replaces an older one in the
/// same slot and frames coalesce, so the queue stays bounded however far the
/// receiver lags, and a frame never overtakes the position of the scroll that
/// moved its rows (spec/render.md "Stream Ordering").
struct RenderTapQueue {
    leading_scroll: Option<(u64, bool)>,
    pending_frame: Option<PendingRenderFrame>,
    trailing_scroll: Option<(u64, bool)>,
    sender_alive: bool,
    receiver_alive: bool,
}

const INLINE_BITSET_WORDS: usize = 2;
#[cfg(test)]
const INLINE_BITSET_ROWS: usize = INLINE_BITSET_WORDS * 64;

/// 64-bit word bitset for coalesced dirty row indices.
///
/// Covers rows `0..128` inline with zero heap allocation (standard terminal
/// heights) and spills lazily into `overflow` for taller viewports up to
/// `u16::MAX`. Extracting sorted rows uses `u64::trailing_zeros()` SWAR
/// iteration (`word &= word - 1`), skipping clean 64-row bands in one check.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
struct DirtyRowBitset {
    inline: [u64; INLINE_BITSET_WORDS],
    overflow: Vec<u64>,
}

impl DirtyRowBitset {
    fn new() -> Self {
        Self::default()
    }

    #[inline]
    fn insert(&mut self, row: u16) {
        let idx = usize::from(row);
        let word_idx = idx >> 6;
        let bit = 1u64 << (idx & 63);
        if let Some(word) = self.inline.get_mut(word_idx) {
            *word |= bit;
        } else {
            let overflow_idx = word_idx - INLINE_BITSET_WORDS;
            if overflow_idx >= self.overflow.len() {
                self.overflow.resize(overflow_idx + 1, 0);
            }
            if let Some(word) = self.overflow.get_mut(overflow_idx) {
                *word |= bit;
            }
        }
    }

    #[inline]
    fn extend_rows(&mut self, rows: &[u16]) {
        for &row in rows {
            self.insert(row);
        }
    }

    #[inline]
    fn contains(&self, row: u16) -> bool {
        let idx = usize::from(row);
        let word_idx = idx >> 6;
        let bit = 1u64 << (idx & 63);
        if let Some(&word) = self.inline.get(word_idx) {
            (word & bit) != 0
        } else {
            self.overflow.get(word_idx - INLINE_BITSET_WORDS).is_some_and(|&word| (word & bit) != 0)
        }
    }

    #[inline]
    fn is_empty(&self) -> bool {
        (self.inline[0] | self.inline[1]) == 0 && self.overflow.iter().all(|&word| word == 0)
    }

    #[inline]
    fn count_ones(&self) -> usize {
        let mut total = (self.inline[0].count_ones() + self.inline[1].count_ones()) as usize;
        for &word in &self.overflow {
            total += word.count_ones() as usize;
        }
        total
    }

    /// True iff `rows` is strictly increasing and contains the exact same row
    /// indices as this bitset. Avoids allocating a materialized `Vec<u16>` when
    /// the latest frame already subsumes every earlier coalesced row.
    fn matches_sorted_unique(&self, rows: &[u16]) -> bool {
        if rows.len() != self.count_ones() {
            return false;
        }
        let mut prev: Option<u16> = None;
        for &row in rows {
            if prev.is_some_and(|p| row <= p) || !self.contains(row) {
                return false;
            }
            prev = Some(row);
        }
        true
    }

    fn to_sorted_vec(&self) -> Vec<u16> {
        let mut out = Vec::with_capacity(self.count_ones());
        for (idx, &word) in self.inline.iter().enumerate() {
            push_word_bits(&mut out, word, (idx as u16) << 6);
        }
        for (idx, &word) in self.overflow.iter().enumerate() {
            push_word_bits(&mut out, word, ((idx + INLINE_BITSET_WORDS) as u16) << 6);
        }
        out
    }

    #[cfg(test)]
    fn overflow_len_words(&self) -> usize {
        self.overflow.len()
    }

    #[cfg(test)]
    fn overflow_capacity_words(&self) -> usize {
        self.overflow.capacity()
    }
}

#[inline]
fn push_word_bits(out: &mut Vec<u16>, mut word: u64, base: u16) {
    while word != 0 {
        let bit = word.trailing_zeros() as u16;
        out.push(base + bit);
        word &= word - 1;
    }
}

/// Dirty state accumulated across coalesced frames for one render tap.
enum CoalescedDirty {
    /// No frame coalesced onto `latest` yet; `latest.frame.dirty` and
    /// `latest.frame.dirty_rows` are already exact (zero allocation on the
    /// keeping-up path).
    Unmodified,
    /// Full-viewport damage (or a size change) occurred; every row
    /// `0..latest.frame.size.1` is dirty, materialized at most once on drain.
    Full,
    /// Partial row damage accumulated across multiple frames in a 64-bit word
    /// bitset (zero sorting, zero deduping, zero heap alloc for <=128 rows).
    Partial(DirtyRowBitset),
}

struct PendingRenderFrame {
    latest: Arc<SurfaceRenderFrame>,
    dirty: CoalescedDirty,
}

impl PendingRenderFrame {
    fn new(latest: Arc<SurfaceRenderFrame>) -> Self {
        Self { latest, dirty: CoalescedDirty::Unmodified }
    }

    /// Replace the immutable snapshot while retaining every row damaged since
    /// the tap last drained. Only bitset ORs run on this hot path.
    fn coalesce(&mut self, latest: Arc<SurfaceRenderFrame>) {
        let prev_full = matches!(self.dirty, CoalescedDirty::Full)
            || (matches!(self.dirty, CoalescedDirty::Unmodified)
                && self.latest.frame.dirty == Dirty::Full);
        if prev_full
            || latest.frame.dirty == Dirty::Full
            || self.latest.frame.size != latest.frame.size
        {
            self.dirty = CoalescedDirty::Full;
            self.latest = latest;
            return;
        }
        match &mut self.dirty {
            CoalescedDirty::Unmodified => {
                if self.latest.frame.dirty_rows.is_empty() && latest.frame.dirty_rows.is_empty() {
                    self.latest = latest;
                    return;
                }
                let mut bitset = DirtyRowBitset::new();
                bitset.extend_rows(&self.latest.frame.dirty_rows);
                bitset.extend_rows(&latest.frame.dirty_rows);
                self.dirty = CoalescedDirty::Partial(bitset);
            }
            CoalescedDirty::Partial(bitset) => {
                bitset.extend_rows(&latest.frame.dirty_rows);
                if bitset.is_empty() {
                    self.dirty = CoalescedDirty::Unmodified;
                }
            }
            CoalescedDirty::Full => {}
        }
        self.latest = latest;
    }

    /// Materialize one coalesced frame when the receiver drains. A tap that
    /// keeps up (or whose latest frame already subsumes every earlier dirty
    /// row) returns the original shared frame without cloning row state.
    fn into_frame(self) -> Arc<SurfaceRenderFrame> {
        match self.dirty {
            CoalescedDirty::Unmodified => self.latest,
            CoalescedDirty::Full => {
                let rows = self.latest.frame.size.1;
                let latest_matches_full = self.latest.frame.dirty == Dirty::Full
                    && self.latest.frame.dirty_rows.len() == usize::from(rows)
                    && self
                        .latest
                        .frame
                        .dirty_rows
                        .iter()
                        .enumerate()
                        .all(|(idx, &row)| usize::from(row) == idx);
                if latest_matches_full {
                    return self.latest;
                }
                let mut combined = (*self.latest).clone();
                combined.frame.dirty = Dirty::Full;
                combined.frame.dirty_rows = (0..rows).collect();
                Arc::new(combined)
            }
            CoalescedDirty::Partial(bitset) => {
                if bitset.is_empty() {
                    return self.latest;
                }
                if self.latest.frame.dirty == Dirty::Partial
                    && bitset.matches_sorted_unique(&self.latest.frame.dirty_rows)
                {
                    return self.latest;
                }
                let mut combined = (*self.latest).clone();
                combined.frame.dirty = Dirty::Partial;
                combined.frame.dirty_rows = bitset.to_sorted_vec();
                Arc::new(combined)
            }
        }
    }
}

impl RenderTapQueue {
    fn new() -> Self {
        Self {
            leading_scroll: None,
            pending_frame: None,
            trailing_scroll: None,
            sender_alive: true,
            receiver_alive: true,
        }
    }

    fn is_empty(&self) -> bool {
        self.leading_scroll.is_none()
            && self.pending_frame.is_none()
            && self.trailing_scroll.is_none()
    }

    fn clear(&mut self) {
        self.leading_scroll = None;
        self.pending_frame = None;
        self.trailing_scroll = None;
    }

    fn push(&mut self, event: RenderAttachFrame) {
        match event {
            RenderAttachFrame::Frame(frame) => {
                // The newer frame replaces the pending one, so a position
                // queued after the pending frame now belongs before it. That
                // position is newer than any leading one and replaces it.
                if let Some(scroll) = self.trailing_scroll.take() {
                    self.leading_scroll = Some(scroll);
                }
                match &mut self.pending_frame {
                    Some(pending) => pending.coalesce(frame),
                    None => self.pending_frame = Some(PendingRenderFrame::new(frame)),
                }
            }
            RenderAttachFrame::ScrollChanged { offset, at_bottom } => {
                let slot = if self.pending_frame.is_some() {
                    &mut self.trailing_scroll
                } else {
                    &mut self.leading_scroll
                };
                *slot = Some((offset, at_bottom));
            }
        }
    }

    fn pop(&mut self) -> Option<RenderAttachFrame> {
        if let Some((offset, at_bottom)) = self.leading_scroll.take() {
            return Some(RenderAttachFrame::ScrollChanged { offset, at_bottom });
        }
        if let Some(frame) = self.pending_frame.take() {
            // With no frame pending, the trailing position leads again.
            self.leading_scroll = self.trailing_scroll.take();
            return Some(RenderAttachFrame::Frame(frame.into_frame()));
        }
        let (offset, at_bottom) = self.trailing_scroll.take()?;
        Some(RenderAttachFrame::ScrollChanged { offset, at_bottom })
    }
}

struct RenderTapState {
    queue: Mutex<RenderTapQueue>,
    ready: Condvar,
}

pub(super) struct RenderTap {
    state: Arc<RenderTapState>,
}

impl RenderTap {
    pub(super) fn pair(render: &Arc<RankedMutex<RenderHub>>) -> (Self, RenderAttachFrameReceiver) {
        let state = Arc::new(RenderTapState {
            queue: Mutex::new(RenderTapQueue::new()),
            ready: Condvar::new(),
        });
        (
            Self { state: state.clone() },
            RenderAttachFrameReceiver { state, render: Arc::downgrade(render) },
        )
    }

    pub(super) fn send(&self, event: RenderAttachFrame) -> bool {
        let mut queue = self.state.queue.lock().recover_poison();
        if !queue.receiver_alive {
            return false;
        }
        queue.push(event);
        drop(queue);
        self.state.ready.notify_one();
        true
    }
}

impl Drop for RenderTap {
    fn drop(&mut self) {
        // A destructor must not panic: one that runs while a panic unwinds
        // aborts the daemon. A poisoned queue only loses undrained frames.
        self.state.queue.lock().recover_poison().sender_alive = false;
        self.state.ready.notify_all();
    }
}

/// Bounded receiver for one render attachment.
pub struct RenderAttachFrameReceiver {
    state: Arc<RenderTapState>,
    render: Weak<RankedMutex<RenderHub>>,
}

impl RenderAttachFrameReceiver {
    pub fn recv(&self) -> Result<RenderAttachFrame, RecvError> {
        let mut queue = self.state.queue.lock().unwrap();
        loop {
            if let Some(event) = queue.pop() {
                return Ok(event);
            }
            if !queue.sender_alive {
                return Err(RecvError);
            }
            queue = self.state.ready.wait(queue).unwrap();
        }
    }

    pub fn recv_timeout(&self, timeout: Duration) -> Result<RenderAttachFrame, RecvTimeoutError> {
        let started = Instant::now();
        let mut queue = self.state.queue.lock().unwrap();
        loop {
            if let Some(event) = queue.pop() {
                return Ok(event);
            }
            if !queue.sender_alive {
                return Err(RecvTimeoutError::Disconnected);
            }
            let Some(remaining) = timeout.checked_sub(started.elapsed()) else {
                return Err(RecvTimeoutError::Timeout);
            };
            let (next, result) = self.state.ready.wait_timeout(queue, remaining).unwrap();
            queue = next;
            if result.timed_out() && queue.is_empty() {
                return Err(RecvTimeoutError::Timeout);
            }
        }
    }

    /// Wakes a blocked `recv_until_interrupted` when `interrupt` fires.
    pub(crate) fn wake_on(&self, interrupt: &crate::stream_interrupt::StreamInterrupt) {
        let state = Arc::downgrade(&self.state);
        interrupt.on_fire(move || {
            if let Some(state) = state.upgrade() {
                let _queue = state.queue.lock().unwrap_or_else(|error| error.into_inner());
                state.ready.notify_all();
            }
        });
    }

    /// Blocks for an event. Returns `Timeout` once `interrupt` has fired
    /// and nothing is queued.
    pub(crate) fn recv_until_interrupted(
        &self,
        interrupt: &crate::stream_interrupt::StreamInterrupt,
    ) -> Result<RenderAttachFrame, RecvTimeoutError> {
        let mut queue = self.state.queue.lock().unwrap();
        loop {
            if let Some(event) = queue.pop() {
                return Ok(event);
            }
            if !queue.sender_alive {
                return Err(RecvTimeoutError::Disconnected);
            }
            if interrupt.is_fired() {
                return Err(RecvTimeoutError::Timeout);
            }
            queue = self.state.ready.wait(queue).unwrap();
        }
    }

    pub fn try_recv(&self) -> Result<RenderAttachFrame, TryRecvError> {
        let mut queue = self.state.queue.lock().unwrap();
        if let Some(event) = queue.pop() {
            Ok(event)
        } else if queue.sender_alive {
            Err(TryRecvError::Empty)
        } else {
            Err(TryRecvError::Disconnected)
        }
    }
}

impl Drop for RenderAttachFrameReceiver {
    fn drop(&mut self) {
        // Frame fan-out holds the hub before this queue. Release the queue
        // before taking the hub so receiver teardown cannot invert that order.
        // Neither lock may panic here (see `RenderTap::drop`); the render hub
        // recovers from a poisoned lock the way frame building does.
        {
            let mut queue = self.state.queue.lock().recover_poison();
            queue.receiver_alive = false;
            queue.clear();
        }
        if let Some(render) = self.render.upgrade() {
            let mut render = render.lock().recover_poison();
            render.taps.retain(|tap| !Arc::ptr_eq(&tap.state, &self.state));
            render.release_when_unviewed();
        }
    }
}

/// Initial render snapshot and the ordered live stream registered with it.
pub struct RenderAttachStream {
    pub initial: Arc<SurfaceRenderFrame>,
    pub stream: RenderAttachFrameReceiver,
    pub(super) _permit: Option<crate::mux::RenderAttachmentPermit>,
}

pub(super) struct RenderHub {
    pub(super) state: Box<RenderState>,
    pub(super) built_generation: u64,
    pub(super) latest: Option<Arc<SurfaceRenderFrame>>,
    pub(super) initial_graphics: Option<InitialGraphicsSnapshot>,
    pub(super) final_initial: Option<Arc<SurfaceRenderFrame>>,
    pub(super) taps: Vec<RenderTap>,
}

impl RenderHub {
    /// With no render viewer left, drops the hub's frame state: the render
    /// state's row and image caches, the last frame (every cell as a `Cell`
    /// with its own text) and the cached initial snapshots. A terminal that
    /// was shown once and then hidden kept them for its whole life, about
    /// 100 bytes per cell of its screen plus decoded images. The next
    /// attach builds a full frame from the terminal, as the first one did
    /// (`attach_render_stream` builds before it reads `latest`); every
    /// stream's delta state lives with that stream, so none sees a gap.
    pub(super) fn release_when_unviewed(&mut self) {
        if !self.taps.is_empty() || self.latest.is_none() {
            return;
        }
        let Ok(state) = RenderState::new() else { return };
        *self.state = state;
        self.built_generation = 0;
        self.latest = None;
        self.initial_graphics = None;
        self.final_initial = None;
    }

    pub(super) fn build_attach_initial(
        &mut self,
        term: &Terminal,
    ) -> ghostty_vt::Result<Arc<SurfaceRenderFrame>> {
        let shared = self.latest.clone().ok_or(ghostty_vt::Error::NoValue)?;
        let initial_graphics = match self.initial_graphics.as_ref() {
            Some(cached) if Arc::ptr_eq(&cached.source, &shared.frame.kitty_graphics) => {
                cached.snapshot.clone()
            }
            _ => {
                let snapshot = self.state.snapshot_kitty_graphics(term, true)?;
                self.initial_graphics = Some(InitialGraphicsSnapshot {
                    source: shared.frame.kitty_graphics.clone(),
                    snapshot: snapshot.clone(),
                });
                snapshot
            }
        };
        let mut initial = (*shared).clone();
        initial.frame.kitty_graphics = initial_graphics;
        Ok(Arc::new(initial))
    }

    pub(super) fn final_attach_initial(
        &mut self,
        term: &Terminal,
    ) -> ghostty_vt::Result<Arc<SurfaceRenderFrame>> {
        if let Some(initial) = self.final_initial.as_ref() {
            return Ok(initial.clone());
        }
        let initial = self.build_attach_initial(term)?;
        self.final_initial = Some(initial.clone());
        Ok(initial)
    }
}

pub(super) struct InitialGraphicsSnapshot {
    pub(super) source: Arc<ghostty_vt::KittyGraphicsSnapshot>,
    snapshot: Arc<ghostty_vt::KittyGraphicsSnapshot>,
}

#[cfg(test)]
pub(super) type FrameProducerTestHook = Arc<Mutex<Option<Arc<dyn Fn() + Send + Sync>>>>;

#[cfg(test)]
#[path = "render_tap_tests.rs"]
mod tests;
