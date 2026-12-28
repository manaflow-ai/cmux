//! Kitty graphics processing-fence channel and host input response filter.

use std::collections::VecDeque;
use std::io;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError, SyncSender, sync_channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crossterm::event::{Event, KeyCode, KeyEvent, KeyEventKind, KeyModifiers};

use super::super::graphics::PROCESSING_FENCE_ID_BASE;
use super::lock_recover;

const PROCESSING_FENCE_TIMEOUT: Duration = Duration::from_secs(1);
const PROCESSING_FENCE_SHUTDOWN_POLL: Duration = Duration::from_millis(25);
const LATE_FENCE_RESPONSE_GRACE: Duration = Duration::from_secs(4);
pub(super) const INCOMPLETE_GRAPHICS_RESPONSE_GRACE: Duration = Duration::from_millis(200);
const MAX_RETIRED_FENCES: usize = 4;
const MAX_GRAPHICS_RESPONSE_EVENTS: usize = 128;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct GraphicsFenceResponse {
    id: u32,
    ok: bool,
}

pub struct GraphicsFenceWaiter {
    responses: Receiver<GraphicsFenceResponse>,
    state: Arc<Mutex<GraphicsFenceState>>,
}

#[derive(Clone)]
pub struct GraphicsFenceNotifier {
    responses: SyncSender<GraphicsFenceResponse>,
    state: Arc<Mutex<GraphicsFenceState>>,
}

#[derive(Default)]
struct GraphicsFenceState {
    expected: u32,
    retired: VecDeque<RetiredGraphicsFence>,
}

struct RetiredGraphicsFence {
    id: u32,
    expires_at: Instant,
}

impl GraphicsFenceState {
    fn prune(&mut self, now: Instant) {
        self.retired.retain(|fence| fence.expires_at > now);
    }

    fn retire(&mut self, id: u32, now: Instant) {
        if id == 0 {
            return;
        }
        self.prune(now);
        self.retired.retain(|fence| fence.id != id);
        self.retired
            .push_back(RetiredGraphicsFence { id, expires_at: now + LATE_FENCE_RESPONSE_GRACE });
        while self.retired.len() > MAX_RETIRED_FENCES {
            self.retired.pop_front();
        }
    }

    fn candidates(&mut self, now: Instant) -> Vec<u32> {
        self.prune(now);
        let mut candidates =
            Vec::with_capacity(self.retired.len().saturating_add(usize::from(self.expected != 0)));
        if self.expected != 0 {
            candidates.push(self.expected);
        }
        for fence in &self.retired {
            if !candidates.contains(&fence.id) {
                candidates.push(fence.id);
            }
        }
        candidates
    }
}

pub fn graphics_fence_channel() -> (GraphicsFenceWaiter, GraphicsFenceNotifier) {
    let (responses, pending) = sync_channel(4);
    let state = Arc::new(Mutex::new(GraphicsFenceState::default()));
    (
        GraphicsFenceWaiter { responses: pending, state: state.clone() },
        GraphicsFenceNotifier { responses, state },
    )
}

impl GraphicsFenceWaiter {
    pub(super) fn prepare(&self, expected: u32) {
        while self.responses.try_recv().is_ok() {}
        let now = Instant::now();
        let mut state = lock_recover(&self.state);
        if state.expected != 0 && state.expected != expected {
            let previous = state.expected;
            state.retire(previous, now);
        }
        state.expected = expected;
    }

    pub(super) fn cancel(&self, expected: u32) {
        let now = Instant::now();
        let mut state = lock_recover(&self.state);
        if state.expected == expected {
            state.expected = 0;
            state.retire(expected, now);
        }
    }

    #[cfg(test)]
    pub(super) fn wait_for(&self, expected: u32) -> io::Result<()> {
        self.wait_for_shutdown(expected, &AtomicBool::new(false))
    }

    pub(super) fn wait_for_shutdown(
        &self,
        expected: u32,
        shutdown: &AtomicBool,
    ) -> io::Result<()> {
        let deadline = Instant::now() + PROCESSING_FENCE_TIMEOUT;
        let response = loop {
            if shutdown.load(Ordering::Acquire) {
                self.cancel(expected);
                return Err(io::Error::new(
                    io::ErrorKind::Interrupted,
                    "graphics processing fence wait interrupted by shutdown",
                ));
            }
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                self.cancel(expected);
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "graphics processing fence timed out",
                ));
            }
            match self.responses.recv_timeout(remaining.min(PROCESSING_FENCE_SHUTDOWN_POLL)) {
                Ok(response) => break response,
                Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => {
                    self.cancel(expected);
                    return Err(io::Error::new(
                        io::ErrorKind::BrokenPipe,
                        "graphics processing fence channel disconnected",
                    ));
                }
            }
        };
        self.cancel(expected);
        if response.id != expected {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!(
                    "graphics processing fence replied out of order: expected {expected}, got {}",
                    response.id
                ),
            ));
        }
        if !response.ok {
            return Err(io::Error::other(format!(
                "host rejected graphics processing fence {expected}"
            )));
        }
        Ok(())
    }
}

impl GraphicsFenceNotifier {
    fn candidate_ids(&self, now: Instant) -> Vec<u32> {
        lock_recover(&self.state).candidates(now)
    }

    fn has_active_candidate(&self, candidates: &[u32]) -> bool {
        let state = lock_recover(&self.state);
        state.expected != 0 && candidates.contains(&state.expected)
    }

    fn notify(&self, response: GraphicsFenceResponse) {
        let now = Instant::now();
        let mut state = lock_recover(&self.state);
        state.prune(now);
        let active = state.expected == response.id;
        if active {
            state.expected = 0;
            state.retire(response.id, now);
        }
        drop(state);
        if active {
            let _ = self.responses.try_send(response);
        }
    }
}

struct BufferedGraphicsResponse {
    candidates: Vec<u32>,
    events: Vec<Event>,
    payload: String,
    inactive_since: Option<Instant>,
}

/// Crossterm exposes an APC reply as Alt+_ followed by ordinary key events and
/// Alt+\. Reassemble only complete Kitty graphics responses and leave every
/// other host input unchanged.
pub struct GraphicsResponseFilter {
    notifier: GraphicsFenceNotifier,
    buffered: Option<BufferedGraphicsResponse>,
}

impl GraphicsResponseFilter {
    pub fn new(notifier: GraphicsFenceNotifier) -> Self {
        Self { notifier, buffered: None }
    }

    fn refresh_inactive_since(&mut self, now: Instant) {
        let active = self
            .buffered
            .as_ref()
            .is_some_and(|buffered| self.notifier.has_active_candidate(&buffered.candidates));
        if let Some(buffered) = self.buffered.as_mut() {
            if active {
                buffered.inactive_since = None;
            } else {
                buffered.inactive_since.get_or_insert(now);
            }
        }
    }

    pub fn time_until_expiry(&mut self) -> Option<Duration> {
        self.buffered.as_ref()?;
        let now = Instant::now();
        self.refresh_inactive_since(now);
        self.buffered.as_ref().and_then(|buffered| {
            buffered.inactive_since.map(|inactive_since| {
                (inactive_since + INCOMPLETE_GRAPHICS_RESPONSE_GRACE).saturating_duration_since(now)
            })
        })
    }

    pub fn take_expired(&mut self) -> Vec<Event> {
        if self.buffered.is_none() {
            return Vec::new();
        }
        let now = Instant::now();
        self.refresh_inactive_since(now);
        let expired = self.buffered.as_ref().is_some_and(|buffered| {
            buffered.inactive_since.is_some_and(|inactive_since| {
                now.saturating_duration_since(inactive_since) >= INCOMPLETE_GRAPHICS_RESPONSE_GRACE
            })
        });
        if expired
            && let Some(buffered) = self.buffered.take()
        {
            return buffered.events;
        }
        Vec::new()
    }

    pub fn filter(&mut self, event: Event) -> Vec<Event> {
        // Fast path: 99.99% of terminal input is ordinary keys/mouse events with
        // no in-progress APC reply. Avoid `Instant::now()`, mutex acquisition,
        // and candidate Vec allocation when not buffering and not seeing Alt+_.
        if self.buffered.is_none() {
            if !is_apc_boundary(&event, '_') {
                return vec![event];
            }
            let candidates = self.notifier.candidate_ids(Instant::now());
            if !candidates.is_empty() {
                self.buffered = Some(BufferedGraphicsResponse {
                    candidates,
                    events: vec![event],
                    payload: String::new(),
                    inactive_since: None,
                });
                return Vec::new();
            }
            return vec![event];
        }

        let now = Instant::now();
        self.refresh_inactive_since(now);
        if self.buffered.as_ref().is_some_and(|buffered| {
            buffered.inactive_since.is_some_and(|inactive_since| {
                now.saturating_duration_since(inactive_since) >= INCOMPLETE_GRAPHICS_RESPONSE_GRACE
            })
        }) {
            let mut replay = self.buffered.take().map_or_else(Vec::new, |b| b.events);
            replay.extend(self.filter(event));
            return replay;
        }

        if is_apc_boundary(&event, '_') {
            let mut replay = self.buffered.take().map_or_else(Vec::new, |b| b.events);
            let candidates = self.notifier.candidate_ids(now);
            if candidates.is_empty() {
                replay.push(event);
            } else {
                self.buffered = Some(BufferedGraphicsResponse {
                    candidates,
                    events: vec![event],
                    payload: String::new(),
                    inactive_since: None,
                });
            }
            return replay;
        }

        if is_apc_boundary(&event, '\\') {
            let Some(mut buffered) = self.buffered.take() else {
                return vec![event];
            };
            buffered.events.push(event);
            if let Some(response) = parse_graphics_response(&buffered.payload)
                && response.id >= PROCESSING_FENCE_ID_BASE
                && buffered.candidates.contains(&response.id)
            {
                self.notifier.notify(response);
                return Vec::new();
            }
            return buffered.events;
        }

        let Some(ch) = graphics_response_char(&event) else {
            let mut replay = self.buffered.take().map_or_else(Vec::new, |b| b.events);
            replay.push(event);
            return replay;
        };
        let Some(buffered) = self.buffered.as_mut() else {
            return vec![event];
        };
        buffered.events.push(event);
        if buffered.events.len() > MAX_GRAPHICS_RESPONSE_EVENTS {
            return self.buffered.take().map_or_else(Vec::new, |b| b.events);
        }
        buffered.payload.push(ch);
        if !buffered.payload.starts_with('G') {
            return self.buffered.take().map_or_else(Vec::new, |b| b.events);
        }
        Vec::new()
    }
}

#[inline]
fn is_apc_boundary(event: &Event, boundary: char) -> bool {
    matches!(
        event,
        Event::Key(KeyEvent {
            code: KeyCode::Char(ch),
            modifiers,
            kind: KeyEventKind::Press,
            ..
        }) if *ch == boundary && *modifiers == KeyModifiers::ALT
    )
}

#[inline]
fn graphics_response_char(event: &Event) -> Option<char> {
    let Event::Key(KeyEvent {
        code: KeyCode::Char(ch), modifiers, kind: KeyEventKind::Press, ..
    }) = event
    else {
        return None;
    };
    (*ch)
        .is_ascii()
        .then_some(*ch)
        .filter(|_| modifiers.is_empty() || *modifiers == KeyModifiers::SHIFT)
}

fn parse_graphics_response(payload: &str) -> Option<GraphicsFenceResponse> {
    let (control, message) = payload.strip_prefix('G')?.split_once(';')?;
    let id = control.split(',').find_map(|field| field.strip_prefix("i="))?.parse::<u32>().ok()?;
    Some(GraphicsFenceResponse { id, ok: message == "OK" })
}

pub(super) trait ProcessingFence: Send + 'static {
    fn prepare(&mut self, _id: u32) {}
    fn cancel(&mut self, _id: u32) {}
    fn wait(&mut self, id: u32, shutdown: &AtomicBool) -> io::Result<()>;
}

impl ProcessingFence for GraphicsFenceWaiter {
    fn prepare(&mut self, id: u32) {
        GraphicsFenceWaiter::prepare(self, id);
    }

    fn cancel(&mut self, id: u32) {
        GraphicsFenceWaiter::cancel(self, id);
    }

    fn wait(&mut self, id: u32, shutdown: &AtomicBool) -> io::Result<()> {
        self.wait_for_shutdown(id, shutdown)
    }
}

#[cfg(test)]
pub(super) struct ClosureProcessingFence<F>(pub(super) F);

#[cfg(test)]
impl<F> ProcessingFence for ClosureProcessingFence<F>
where
    F: FnMut() -> io::Result<()> + Send + 'static,
{
    fn wait(&mut self, _id: u32, shutdown: &AtomicBool) -> io::Result<()> {
        if shutdown.load(Ordering::Acquire) {
            return Err(io::Error::new(
                io::ErrorKind::Interrupted,
                "graphics processing fence wait interrupted by shutdown",
            ));
        }
        (self.0)()
    }
}
