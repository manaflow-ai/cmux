use std::io;
#[cfg(test)]
use std::io::Write;
#[cfg(all(test, unix))]
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
#[cfg(test)]
use std::time::Instant;
#[cfg(test)]
use crossterm::event::{Event, KeyCode, KeyEvent, KeyModifiers};
#[cfg(test)]
use std::sync::atomic::AtomicU64;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, SyncSender, TrySendError, sync_channel};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock, PoisonError, TryLockError};
use std::thread::{JoinHandle, ThreadId};
use std::time::Duration;

use cmux_tui_core::{Rect, SurfaceId};
use parking_lot::{ReentrantMutex, ReentrantMutexGuard};

#[path = "graphics_fence.rs"]
mod fence;
#[path = "graphics_output.rs"]
mod output;

#[cfg(test)]
use fence::ClosureProcessingFence;
use fence::ProcessingFence;
pub use fence::{GraphicsFenceWaiter, GraphicsResponseFilter, graphics_fence_channel};
#[cfg(test)]
use output::TestOutput;
#[cfg(unix)]
use output::InterruptibleStdout;
use output::{
    CONTROL_STRING_CANCEL, DELETE_ALL_GRAPHICS, GraphicsOutput, TERMINATE_MULTIPART_GRAPHICS,
    multipart_state_after_complete_commands, next_graphics_write_end,
};
#[cfg(test)]
use output::MAX_LOCKED_GRAPHICS_WRITE_BYTES;
#[cfg(test)]
use fence::INCOMPLETE_GRAPHICS_RESPONSE_GRACE;

#[cfg(test)]
use super::graphics::processing_fence;
use super::graphics::{
    GraphicPlacement, GraphicsState, processing_fence_id, processing_fence_stack,
};

pub struct StdoutLock {
    mutex: ReentrantMutex<()>,
}

impl StdoutLock {
    pub fn new(_: ()) -> Self {
        Self { mutex: ReentrantMutex::new(()) }
    }

    pub fn lock(&self) -> ReentrantMutexGuard<'_, ()> {
        self.mutex.lock()
    }

    #[cfg(test)]
    pub fn try_lock(&self) -> Option<ReentrantMutexGuard<'_, ()>> {
        self.mutex.try_lock()
    }

    pub(crate) const fn recover_stream_locked(&self) -> io::Result<()> {
        Ok(())
    }
}

const MAX_CONSECUTIVE_GRAPHICS_FENCE_TIMEOUTS: u8 = 2;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProcessedGraphic {
    pub surface: SurfaceId,
    pub rect: Rect,
    pub seq: u64,
    pub pointer_frame_seq: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GraphicsProcessing {
    pub id: u64,
    pub session_generation: u64,
    pub graphics: Vec<ProcessedGraphic>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum GraphicsCompletion {
    Processed(GraphicsProcessing),
    TimedOut { id: u64, session_generation: u64 },
    Failed,
}

pub(crate) type GraphicsScene = Vec<Arc<[GraphicPlacement]>>;

struct GraphicsSubmission {
    id: u64,
    session_generation: u64,
    scene: GraphicsScene,
}

#[derive(Default)]
struct PendingGraphics {
    submission: Option<GraphicsSubmission>,
    host_scene_epoch: u64,
    revision: u64,
}

struct PendingUpdate {
    submission: Option<GraphicsSubmission>,
    host_scene_epoch: u64,
    revision: u64,
}

struct WriterLoopState {
    slot: Arc<Mutex<PendingGraphics>>,
    completion: Arc<Mutex<Option<GraphicsCompletion>>>,
    notifications: Receiver<()>,
    stdout_lock: Arc<StdoutLock>,
    control: Arc<WriterControl>,
}

struct WritePermit<'a> {
    slot: &'a Mutex<PendingGraphics>,
    control: &'a WriterControl,
    revision: u64,
}

impl WritePermit<'_> {
    fn superseded(&self) -> bool {
        lock_recover(self.slot).revision != self.revision
    }

    fn should_abort(&self) -> bool {
        self.control.is_cancelled() || self.superseded()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct GraphicsWriterFailure {
    pub(crate) parser_reset_required: bool,
}

#[derive(Default)]
struct WriterControlState {
    done: bool,
    failure: Option<GraphicsWriterFailure>,
}

#[derive(Default)]
struct WriterControl {
    stop_requested: AtomicBool,
    cancelled: AtomicBool,
    worker_thread: OnceLock<ThreadId>,
    state: Mutex<WriterControlState>,
    changed: Condvar,
    #[cfg(test)]
    write_attempt_observer: Mutex<Option<SyncSender<()>>>,
}

impl WriterControl {
    fn request_stop(&self, notify: &SyncSender<()>) {
        self.stop_requested.store(true, Ordering::Release);
        notify_writer(notify);
    }

    fn request_cancel(&self, notify: Option<&SyncSender<()>>) {
        self.cancelled.store(true, Ordering::Release);
        // Pass through `state` before the notify: a waiter that read
        // `cancelled == false` under `state` is then already parked in the
        // condvar, so it cannot miss this wakeup.
        drop(lock_recover(&self.state));
        self.changed.notify_all();
        if let Some(notify) = notify {
            notify_writer(notify);
        }
    }

    /// Like `request_cancel`, but never blocks: the panicking thread may own
    /// `state`. When `state` is busy, the store is still visible to every
    /// `is_cancelled` reader; only a condvar waiter can miss the wakeup, and
    /// production waiters wait on `done`, which is set under `state`.
    fn request_cancel_nonblocking(&self, notify: Option<&SyncSender<()>>) {
        self.cancelled.store(true, Ordering::Release);
        match self.state.try_lock() {
            Ok(state) => drop(state),
            Err(TryLockError::Poisoned(state)) => drop(state.into_inner()),
            Err(TryLockError::WouldBlock) => {}
        }
        self.changed.notify_all();
        if let Some(notify) = notify {
            notify_writer(notify);
        }
    }

    fn is_stopping(&self) -> bool {
        self.stop_requested.load(Ordering::Acquire)
            || self.is_cancelled()
            || self.failure().is_some()
    }

    fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::Acquire)
    }

    fn mark_done(&self) {
        lock_recover(&self.state).done = true;
        self.changed.notify_all();
    }

    fn record_failure(&self, parser_reset_required: bool) {
        let mut state = lock_recover(&self.state);
        state.failure = Some(GraphicsWriterFailure {
            parser_reset_required: state
                .failure
                .is_some_and(|failure| failure.parser_reset_required)
                || parser_reset_required,
        });
        self.changed.notify_all();
    }

    fn failure(&self) -> Option<GraphicsWriterFailure> {
        lock_recover(&self.state).failure
    }

    fn wait_done(&self) {
        let state = lock_recover(&self.state);
        let _guard = self
            .changed
            .wait_while(state, |state| !state.done)
            .unwrap_or_else(PoisonError::into_inner);
    }

    fn wait_done_timeout(&self, timeout: Duration) -> bool {
        let state = lock_recover(&self.state);
        if state.done {
            return true;
        }
        let (state, _) = self
            .changed
            .wait_timeout_while(state, timeout, |state| !state.done)
            .unwrap_or_else(PoisonError::into_inner);
        state.done
    }

    #[cfg(test)]
    fn wait_until_cancelled(&self) {
        // `request_cancel` passes through `state` before it notifies, so a
        // plain wait cannot lose that wakeup. The bounded re-check also
        // covers `request_cancel_nonblocking` when `state` was busy.
        let mut state = lock_recover(&self.state);
        while !self.is_cancelled() {
            state = self
                .changed
                .wait_timeout(state, Duration::from_millis(50))
                .unwrap_or_else(PoisonError::into_inner)
                .0;
        }
    }

    #[cfg(test)]
    fn observe_write_attempts(&self, observer: SyncSender<()>) {
        *lock_recover(&self.write_attempt_observer) = Some(observer);
    }

    #[cfg(test)]
    fn report_write_attempt(&self) {
        if let Some(observer) = lock_recover(&self.write_attempt_observer).as_ref() {
            let _ = observer.try_send(());
        }
    }
}

#[derive(Clone)]
pub(crate) struct GraphicsWriterShutdown {
    control: Arc<WriterControl>,
    notify: Option<SyncSender<()>>,
}

impl GraphicsWriterShutdown {
    /// Stop the writer and wait until no future host-terminal writes are
    /// possible. Callers must not own the stdout lock while waiting.
    pub(crate) fn cancel_and_wait(&self) {
        self.control.request_cancel(self.notify.as_ref());
        if self
            .control
            .worker_thread
            .get()
            .is_none_or(|worker| *worker != std::thread::current().id())
        {
            self.control.wait_done();
        }
    }

    pub(crate) fn cancel_for_panic_hook(&self) {
        // A renderer panic can still own the reentrant stdout lock. Only
        // signal here; the writer observes cancellation before writing after
        // that lock is released, and normal unwind cleanup performs the join.
        // The panicking thread may also own `state`, so do not block on it.
        self.control.request_cancel_nonblocking(self.notify.as_ref());
    }

    #[cfg(test)]
    fn wait_until_cancelled(&self) {
        self.control.wait_until_cancelled();
    }
}

pub struct GraphicsWriter {
    slot: Arc<Mutex<PendingGraphics>>,
    completion: Arc<Mutex<Option<GraphicsCompletion>>>,
    notify: Option<SyncSender<()>>,
    control: Arc<WriterControl>,
    handle: Option<JoinHandle<()>>,
}

impl GraphicsWriter {
    pub(crate) const fn platform_supported() -> bool {
        cfg!(unix)
    }

    #[cfg(unix)]
    pub fn spawn(
        stdout_lock: Arc<StdoutLock>,
        processing_fence: GraphicsFenceWaiter,
        on_ready: impl Fn() + Send + 'static,
    ) -> io::Result<Self> {
        Self::spawn_with_graphics_output(
            stdout_lock,
            InterruptibleStdout::open()?,
            processing_fence,
            on_ready,
        )
    }

    #[cfg(not(unix))]
    pub fn spawn(
        _stdout_lock: Arc<StdoutLock>,
        _processing_fence: GraphicsFenceWaiter,
        _on_ready: impl Fn() + Send + 'static,
    ) -> io::Result<Self> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "inline graphics output requires an interruptible terminal writer",
        ))
    }

    #[cfg(test)]
    fn spawn_with_output<W>(stdout_lock: Arc<StdoutLock>, output: W) -> io::Result<Self>
    where
        W: Write + Send + 'static,
    {
        Self::spawn_with_output_and_fence(stdout_lock, output, || Ok(()), || {})
    }

    #[cfg(test)]
    fn spawn_with_output_and_fence<W>(
        stdout_lock: Arc<StdoutLock>,
        output: W,
        processing_fence: impl FnMut() -> io::Result<()> + Send + 'static,
        on_ready: impl Fn() + Send + 'static,
    ) -> io::Result<Self>
    where
        W: Write + Send + 'static,
    {
        Self::spawn_with_graphics_output(
            stdout_lock,
            TestOutput(output),
            ClosureProcessingFence(processing_fence),
            on_ready,
        )
    }

    #[cfg(test)]
    fn spawn_with_test_graphics_output<O>(
        stdout_lock: Arc<StdoutLock>,
        output: O,
    ) -> io::Result<Self>
    where
        O: GraphicsOutput,
    {
        Self::spawn_with_graphics_output(
            stdout_lock,
            output,
            ClosureProcessingFence(|| Ok(())),
            || {},
        )
    }

    fn spawn_with_graphics_output<O>(
        stdout_lock: Arc<StdoutLock>,
        output: O,
        processing_fence: impl ProcessingFence,
        on_ready: impl Fn() + Send + 'static,
    ) -> io::Result<Self>
    where
        O: GraphicsOutput,
    {
        let (tx, rx) = sync_channel(1);
        let slot = Arc::new(Mutex::new(PendingGraphics::default()));
        let completion = Arc::new(Mutex::new(None));
        let control = Arc::new(WriterControl::default());
        let handle = std::thread::Builder::new().name("mux-graphics-writer".into()).spawn({
            let slot = slot.clone();
            let completion = completion.clone();
            let control = control.clone();
            move || {
                writer_loop(
                    WriterLoopState { slot, completion, notifications: rx, stdout_lock, control },
                    output,
                    processing_fence,
                    on_ready,
                );
            }
        })?;
        Ok(Self { slot, completion, notify: Some(tx), control, handle: Some(handle) })
    }

    pub(crate) fn shutdown_control(&self) -> GraphicsWriterShutdown {
        GraphicsWriterShutdown { control: self.control.clone(), notify: self.notify.clone() }
    }

    pub(crate) fn failure(&self) -> Option<GraphicsWriterFailure> {
        self.control.failure()
    }

    #[cfg(test)]
    pub fn submit(
        &self,
        id: u64,
        session_generation: u64,
        placements: Vec<GraphicPlacement>,
    ) -> bool {
        self.submit_scene(id, session_generation, vec![Arc::from(placements)])
    }

    #[cfg(test)]
    fn submit_test(&self, placements: Vec<GraphicPlacement>) -> bool {
        static NEXT_SUBMISSION: AtomicU64 = AtomicU64::new(1);
        self.submit(NEXT_SUBMISSION.fetch_add(1, Ordering::Relaxed), 1, placements)
    }

    pub(crate) fn submit_scene(
        &self,
        id: u64,
        session_generation: u64,
        scene: GraphicsScene,
    ) -> bool {
        if self.control.is_stopping() {
            return false;
        }
        let Some(tx) = &self.notify else { return false };
        submit_snapshot(&self.slot, tx, GraphicsSubmission { id, session_generation, scene })
    }

    pub fn take_completion(&self) -> Option<GraphicsCompletion> {
        lock_recover(&self.completion).take()
    }

    /// Mark the host terminal's Kitty scene as cleared.
    ///
    /// The epoch remains in the latest-wins slot until the writer observes
    /// it, so later snapshot replacement cannot discard the invalidation.
    pub fn invalidate_host_scene(&self) {
        if self.control.is_stopping() {
            return;
        }
        let Some(tx) = &self.notify else { return };
        let mut pending = lock_recover(&self.slot);
        pending.revision = pending.revision.wrapping_add(1).max(1);
        pending.host_scene_epoch = pending.host_scene_epoch.wrapping_add(1);
        if pending.host_scene_epoch == 0 {
            pending.host_scene_epoch = 1;
        }
        drop(pending);
        notify_writer(tx);
    }

    pub fn shutdown(&mut self, timeout: Duration) {
        let Some(handle) = self.handle.take() else { return };
        let Some(notify) = self.notify.as_ref() else {
            let _ = handle.join();
            return;
        };
        self.control.request_stop(notify);
        if !self.control.wait_done_timeout(timeout) {
            self.control.request_cancel(Some(notify));
            // The production stdout descriptor is nonblocking and polls
            // cancellation at most every OUTPUT_POLL_INTERVAL_MS.
            self.control.wait_done();
        }
        let _ = handle.join();
        self.notify.take();
    }
}

impl Drop for GraphicsWriter {
    fn drop(&mut self) {
        self.shutdown(Duration::from_millis(200));
    }
}

fn submit_snapshot(
    slot: &Arc<Mutex<PendingGraphics>>,
    tx: &SyncSender<()>,
    submission: GraphicsSubmission,
) -> bool {
    let mut pending = lock_recover(slot);
    pending.revision = pending.revision.wrapping_add(1).max(1);
    pending.submission = Some(submission);
    drop(pending);
    notify_writer(tx)
}

fn notify_writer(tx: &SyncSender<()>) -> bool {
    match tx.try_send(()) {
        Ok(()) | Err(TrySendError::Full(())) => true,
        Err(TrySendError::Disconnected(())) => false,
    }
}

fn take_pending_update(
    slot: &Arc<Mutex<PendingGraphics>>,
    applied_host_scene_epoch: u64,
) -> Option<PendingUpdate> {
    let mut pending = lock_recover(slot);
    if pending.submission.is_none() && pending.host_scene_epoch == applied_host_scene_epoch {
        return None;
    }
    Some(PendingUpdate {
        submission: pending.submission.take(),
        host_scene_epoch: pending.host_scene_epoch,
        revision: pending.revision,
    })
}

fn writer_loop<O, P, F>(
    state: WriterLoopState,
    mut output: O,
    mut processing_fence_waiter: P,
    on_ready: F,
) where
    O: GraphicsOutput,
    P: ProcessingFence,
    F: Fn(),
{
    let WriterLoopState { slot, completion, notifications, stdout_lock, control } = state;
    let _ = control.worker_thread.set(std::thread::current().id());
    let _done = DoneOnDrop(control.clone());
    let mut graphics = GraphicsState::default();
    let mut applied_host_scene_epoch = 0;
    let mut host_reset_required = false;
    let mut consecutive_fence_timeouts = 0_u8;
    let mut placements = Vec::new();
    'writer: loop {
        if control.is_cancelled() {
            break;
        }
        while let Some(update) = take_pending_update(&slot, applied_host_scene_epoch) {
            if update.host_scene_epoch != applied_host_scene_epoch {
                graphics.invalidate_host_scene();
                applied_host_scene_epoch = update.host_scene_epoch;
                host_reset_required = false;
            }
            let Some(submission) = update.submission else {
                continue;
            };
            if host_reset_required {
                match write_batch(
                    &mut output,
                    &stdout_lock,
                    &slot,
                    &control,
                    update.revision,
                    DELETE_ALL_GRAPHICS,
                ) {
                    BatchWriteOutcome::Complete => {
                        graphics.invalidate_host_scene();
                        host_reset_required = false;
                    }
                    BatchWriteOutcome::Superseded => continue,
                    BatchWriteOutcome::Stopped => break 'writer,
                }
            }
            placements.clear();
            for group in &submission.scene {
                placements.extend(group.iter().cloned());
            }
            let processed_graphics = placements
                .iter()
                .filter(|placement| placement.is_browser_frame())
                .map(|placement| ProcessedGraphic {
                    surface: placement.key.image.surface,
                    rect: placement.rect,
                    seq: placement.image.generation,
                    pointer_frame_seq: placement.pointer_frame_seq,
                })
                .collect::<Vec<_>>();
            let mut next_graphics = graphics.clone();
            let mut completed = true;
            let mut wrote_batch = false;
            let mut batches = next_graphics.frame_batch_stream(&placements);
            loop {
                if control.is_cancelled() {
                    break 'writer;
                }
                if lock_recover(&slot).revision != update.revision {
                    host_reset_required |= wrote_batch;
                    completed = false;
                    break;
                }
                let Some(batch) = batches.next() else {
                    break;
                };
                match write_batch(
                    &mut output,
                    &stdout_lock,
                    &slot,
                    &control,
                    update.revision,
                    &batch,
                ) {
                    BatchWriteOutcome::Complete => wrote_batch = true,
                    BatchWriteOutcome::Superseded => {
                        host_reset_required = true;
                        completed = false;
                        break;
                    }
                    BatchWriteOutcome::Stopped => break 'writer,
                }
            }
            drop(batches);
            if !completed {
                continue;
            }

            let fence_id = processing_fence_id(submission.id);
            let (fence_buf, fence_len) = processing_fence_stack(fence_id);
            let fence_bytes = fence_buf.get(..fence_len).unwrap_or_default();
            processing_fence_waiter.prepare(fence_id);
            match write_batch(
                &mut output,
                &stdout_lock,
                &slot,
                &control,
                update.revision,
                fence_bytes,
            ) {
                BatchWriteOutcome::Complete => {}
                BatchWriteOutcome::Superseded => {
                    processing_fence_waiter.cancel(fence_id);
                    host_reset_required = true;
                    continue;
                }
                BatchWriteOutcome::Stopped => {
                    processing_fence_waiter.cancel(fence_id);
                    break 'writer;
                }
            }

            let mut processed = processing_fence_waiter.wait(fence_id, &control.cancelled);
            if processed.as_ref().is_err_and(|error| error.kind() == io::ErrorKind::TimedOut) {
                processing_fence_waiter.prepare(fence_id);
                match write_batch(
                    &mut output,
                    &stdout_lock,
                    &slot,
                    &control,
                    update.revision,
                    fence_bytes,
                ) {
                    BatchWriteOutcome::Complete => {
                        processed = processing_fence_waiter.wait(fence_id, &control.cancelled);
                    }
                    BatchWriteOutcome::Superseded => {
                        processing_fence_waiter.cancel(fence_id);
                        host_reset_required = true;
                        continue;
                    }
                    BatchWriteOutcome::Stopped => {
                        processing_fence_waiter.cancel(fence_id);
                        break 'writer;
                    }
                }
            }

            match processed {
                Ok(()) => {
                    consecutive_fence_timeouts = 0;
                    graphics = next_graphics;
                    *lock_recover(&completion) =
                        Some(GraphicsCompletion::Processed(GraphicsProcessing {
                            id: submission.id,
                            session_generation: submission.session_generation,
                            graphics: processed_graphics,
                        }));
                    on_ready();
                }
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {
                    processing_fence_waiter.cancel(fence_id);
                    break 'writer;
                }
                Err(error) if error.kind() == io::ErrorKind::TimedOut => {
                    processing_fence_waiter.cancel(fence_id);
                    consecutive_fence_timeouts = consecutive_fence_timeouts.saturating_add(1);
                    host_reset_required = true;
                    if consecutive_fence_timeouts >= MAX_CONSECUTIVE_GRAPHICS_FENCE_TIMEOUTS {
                        control.record_failure(false);
                        *lock_recover(&completion) = Some(GraphicsCompletion::Failed);
                        on_ready();
                        break 'writer;
                    }
                    *lock_recover(&completion) = Some(GraphicsCompletion::TimedOut {
                        id: submission.id,
                        session_generation: submission.session_generation,
                    });
                    on_ready();
                }
                Err(_) => {
                    processing_fence_waiter.cancel(fence_id);
                    control.record_failure(false);
                    *lock_recover(&completion) = Some(GraphicsCompletion::Failed);
                    on_ready();
                    break 'writer;
                }
            }
        }
        if control.stop_requested.load(Ordering::Acquire) {
            break;
        }
        if notifications.recv().is_err() {
            break;
        }
    }
    if !control.is_cancelled() && control.failure().is_none() {
        let revision = lock_recover(&slot).revision;
        for batch in graphics.frame_batches(&[]) {
            if !matches!(
                write_batch(&mut output, &stdout_lock, &slot, &control, revision, &batch,),
                BatchWriteOutcome::Complete
            ) {
                break;
            }
        }
    }
    // A failure some paths record without a completion (an interrupted
    // batch): the app loop checks the writer's health after each wait and
    // may be blocked with no timeout.
    if control.failure().is_some() {
        on_ready();
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum BatchWriteOutcome {
    Complete,
    Superseded,
    Stopped,
}

fn write_batch<O: GraphicsOutput>(
    output: &mut O,
    stdout_lock: &Arc<StdoutLock>,
    slot: &Arc<Mutex<PendingGraphics>>,
    control: &WriterControl,
    revision: u64,
    batch: &[u8],
) -> BatchWriteOutcome {
    let permit = WritePermit { slot, control, revision };
    let mut offset = 0usize;
    let mut multipart_active = false;
    while offset < batch.len() {
        if control.is_cancelled() {
            return finish_interrupted_batch(
                output,
                stdout_lock,
                control,
                multipart_active,
                false,
                false,
                BatchWriteOutcome::Stopped,
            );
        }
        if permit.superseded() {
            return finish_interrupted_batch(
                output,
                stdout_lock,
                control,
                multipart_active,
                false,
                false,
                BatchWriteOutcome::Superseded,
            );
        }
        let Some(end) = next_graphics_write_end(batch, offset) else {
            return finish_interrupted_batch(
                output,
                stdout_lock,
                control,
                multipart_active,
                false,
                true,
                BatchWriteOutcome::Stopped,
            );
        };
        #[cfg(test)]
        control.report_write_attempt();
        {
            let _guard = stdout_lock.lock();
            if control.is_cancelled() {
                return finish_interrupted_batch(
                    output,
                    stdout_lock,
                    control,
                    multipart_active,
                    false,
                    false,
                    BatchWriteOutcome::Stopped,
                );
            }
            if permit.superseded() {
                return finish_interrupted_batch(
                    output,
                    stdout_lock,
                    control,
                    multipart_active,
                    false,
                    false,
                    BatchWriteOutcome::Superseded,
                );
            }
            let segment = batch.get(offset..end).unwrap_or_default();
            let mut emitted = 0usize;
            let result = output.write_segment(segment, &permit, &mut emitted);
            let emitted_slice = segment.get(..emitted.min(segment.len())).unwrap_or_default();
            multipart_active =
                multipart_state_after_complete_commands(emitted_slice, multipart_active);
            let parser_reset_required = emitted != 0 && !emitted_slice.ends_with(b"\x1b\\");
            match result {
                Ok(true) if emitted == segment.len() => {}
                Ok(true) => {
                    return finish_interrupted_batch(
                        output,
                        stdout_lock,
                        control,
                        multipart_active,
                        parser_reset_required,
                        true,
                        BatchWriteOutcome::Stopped,
                    );
                }
                Ok(false) if permit.superseded() => {
                    return finish_interrupted_batch(
                        output,
                        stdout_lock,
                        control,
                        multipart_active,
                        parser_reset_required,
                        false,
                        BatchWriteOutcome::Superseded,
                    );
                }
                Ok(false) => {
                    return finish_interrupted_batch(
                        output,
                        stdout_lock,
                        control,
                        multipart_active,
                        parser_reset_required,
                        !control.is_cancelled(),
                        BatchWriteOutcome::Stopped,
                    );
                }
                Err(_) => {
                    return finish_interrupted_batch(
                        output,
                        stdout_lock,
                        control,
                        multipart_active,
                        parser_reset_required,
                        true,
                        BatchWriteOutcome::Stopped,
                    );
                }
            }
        }
        offset = end;
        if control.is_cancelled() {
            return finish_interrupted_batch(
                output,
                stdout_lock,
                control,
                multipart_active,
                false,
                false,
                BatchWriteOutcome::Stopped,
            );
        }
        if permit.superseded() {
            return finish_interrupted_batch(
                output,
                stdout_lock,
                control,
                multipart_active,
                false,
                false,
                BatchWriteOutcome::Superseded,
            );
        }
    }
    BatchWriteOutcome::Complete
}

fn finish_interrupted_batch<O: GraphicsOutput>(
    output: &mut O,
    stdout_lock: &Arc<StdoutLock>,
    control: &WriterControl,
    multipart_active: bool,
    parser_reset_required: bool,
    writer_failed: bool,
    outcome: BatchWriteOutcome,
) -> BatchWriteOutcome {
    if !parser_reset_required && !multipart_active {
        if writer_failed && !control.is_cancelled() {
            control.record_failure(false);
            return BatchWriteOutcome::Stopped;
        }
        return outcome;
    }
    let _guard = stdout_lock.lock();
    let mut parser_grounded = true;
    let mut recovery_failed = false;
    if parser_reset_required && output.write_recovery(&[CONTROL_STRING_CANCEL]).is_err() {
        parser_grounded = false;
        recovery_failed = true;
    }
    if parser_grounded
        && multipart_active
        && output.write_recovery(TERMINATE_MULTIPART_GRAPHICS).is_err()
    {
        recovery_failed = true;
        if output.write_recovery(&[CONTROL_STRING_CANCEL]).is_err() {
            parser_grounded = false;
        }
    }
    if writer_failed || recovery_failed {
        if !control.is_cancelled() {
            // Record the fatal state before releasing the shared stdout lock.
            // A waiting Ratatui draw observes it before emitting normal bytes.
            control.record_failure(!parser_grounded);
        }
        return BatchWriteOutcome::Stopped;
    }
    outcome
}

#[cfg(test)]
fn assert_writer_failed(control: &WriterControl, expected_parser_reset_required: bool) {
    assert_eq!(
        control.failure(),
        Some(GraphicsWriterFailure { parser_reset_required: expected_parser_reset_required })
    );
}

fn lock_recover<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

struct DoneOnDrop(Arc<WriterControl>);

impl Drop for DoneOnDrop {
    fn drop(&mut self) {
        self.0.mark_done();
    }
}

#[cfg(test)]
#[path = "graphics_writer_tests.rs"]
mod tests;
