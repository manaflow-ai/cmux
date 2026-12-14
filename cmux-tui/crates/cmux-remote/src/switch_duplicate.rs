//! Duplicate send during a switch (RFD 0164 A5).
//!
//! When a session moves to a new carrier (a redial, or A4's make before break), the
//! interactive lane is sent on both the new and the old carrier for a short window, and
//! the receiver keeps whichever copy lands first: the lane sequence the session already
//! has deduplicates them. A switch that moved off a link that was only suspected, or that
//! came back, onto a slower route then does not make keystrokes and their echo wait for
//! the slower route.
//!
//! Off unless `CMUX_REMOTE_DUPLICATE_MS` names the window (unset or 0: off). Off, no
//! link is wrapped and a switch closes the old carrier at once, as before. On, every
//! session link is a [`PumpedLink`], so a switch can stop the old session's reader
//! without closing its carrier, and the new session reads a [`DuplicatingLink`]: the new
//! carrier, plus the old one until the window ends, when the old session (and its
//! carrier) is closed. A peer without the flag closes the old carrier at its commit, so
//! a copy sent there is lost and nothing else changes.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use cmux_remote_protocol::Lane;
use cmux_scope::Scope;
use tokio::sync::{Mutex, mpsc, watch};
use tokio::time::Instant;

use crate::link::{FrameLink, LinkError};

const UNSET: u64 = u64::MAX;
static WINDOW_OVERRIDE_MS: AtomicU64 = AtomicU64::new(UNSET);
/// Frames a pump reads ahead of its session. The carrier below keeps its own ingress caps.
const PUMP_FRAMES: usize = 64;
/// Copies queued for the old carrier. A full queue drops the copy: the new carrier has it.
const COPY_FRAMES: usize = 64;
/// How long a close waits for a link's own task to stop (it stops at the cancel).
const TASK_CLOSE: Duration = Duration::from_millis(100);
// Wire frame header offsets (cmux-remote-protocol `frame.rs`).
const HEADER_BYTES: usize = 60;
const LANE_OFFSET: usize = 5;
const GENERATION_OFFSET: usize = 24;

/// The duplicate window, or `None` (off). `CMUX_REMOTE_DUPLICATE_MS`, read once.
pub fn window() -> Option<Duration> {
    let ms = match WINDOW_OVERRIDE_MS.load(Ordering::Acquire) {
        UNSET => *env_window_ms(),
        ms => ms,
    };
    (ms > 0).then(|| Duration::from_millis(ms))
}

fn env_window_ms() -> &'static u64 {
    static FROM_ENV: OnceLock<u64> = OnceLock::new();
    FROM_ENV.get_or_init(|| {
        std::env::var("CMUX_REMOTE_DUPLICATE_MS")
            .ok()
            .and_then(|ms| ms.trim().parse::<u64>().ok())
            .unwrap_or(0)
    })
}

/// Tests: set the window for this process (`Some(ZERO)`: off), `None` back to the env.
#[doc(hidden)]
pub fn set_window_for_tests(window: Option<Duration>) {
    let ms = window.map_or(UNSET, |window| window.as_millis().min(u128::from(UNSET - 1)) as u64);
    WINDOW_OVERRIDE_MS.store(ms, Ordering::Release);
}

fn frame_lane(frame: &[u8]) -> Option<u8> {
    if frame.len() < HEADER_BYTES {
        return None;
    }
    frame.get(LANE_OFFSET).copied()
}

fn frame_generation(frame: &[u8]) -> Option<u64> {
    if frame.len() < HEADER_BYTES {
        return None;
    }
    let bytes = frame.get(GENERATION_OFFSET..)?.first_chunk::<8>()?;
    Some(u64::from_be_bytes(*bytes))
}

type Received = Result<Option<Bytes>, LinkError>;

/// A carrier read by its own task, so its session's reader can be stopped (retired)
/// without closing it, and a successor can go on reading it.
pub(crate) struct PumpedLink {
    inner: Arc<dyn FrameLink>,
    incoming: Mutex<mpsc::Receiver<Received>>,
    retired: watch::Sender<bool>,
    /// Owns the pump; dropping the link cancels it.
    tasks: Scope,
}

impl PumpedLink {
    pub(crate) fn new(inner: Arc<dyn FrameLink>) -> Arc<Self> {
        let (sender, incoming) = mpsc::channel(PUMP_FRAMES);
        let reader = inner.clone();
        let tasks = Scope::new("cmux-remote pumped link");
        tasks.spawn_until_cancelled("pump", async move {
            loop {
                let received = reader.receive().await;
                let more = matches!(received, Ok(Some(_)));
                if sender.send(received).await.is_err() || !more {
                    return;
                }
            }
        });
        Arc::new(Self {
            inner,
            incoming: Mutex::new(incoming),
            retired: watch::channel(false).0,
            tasks,
        })
    }

    /// Stop the session reading this link (its reader gets [`LinkError::Closed`] and the
    /// session reports a stale generation); the carrier stays open for a successor.
    pub(crate) fn retire(&self) {
        self.retired.send_replace(true);
    }

    pub(crate) fn is_retired(&self) -> bool {
        *self.retired.borrow()
    }

    /// Read on, retired or not (the successor's read of the old carrier).
    async fn receive_any(&self) -> Received {
        let mut incoming = self.incoming.lock().await;
        incoming.recv().await.unwrap_or(Err(LinkError::Closed))
    }
}

#[async_trait]
impl FrameLink for PumpedLink {
    fn description(&self) -> &str {
        self.inner.description()
    }

    fn maximum_frame_bytes(&self) -> usize {
        self.inner.maximum_frame_bytes()
    }

    fn terminal_control_drain_active(&self) -> bool {
        self.inner.terminal_control_drain_active()
    }

    fn frame_version(&self) -> u8 {
        self.inner.frame_version()
    }

    fn inbound_frames(&self) -> Option<watch::Receiver<u64>> {
        self.inner.inbound_frames()
    }

    fn answers_probes(&self) -> bool {
        self.inner.answers_probes()
    }

    async fn send(&self, frame: Bytes) -> Result<(), LinkError> {
        self.inner.send(frame).await
    }

    async fn receive(&self) -> Received {
        let mut retired = self.retired.subscribe();
        // Every await below is cancel safe: the lock queues fairly and `recv` loses nothing.
        let mut incoming = tokio::select! {
            biased;
            _ = retired.wait_for(|retired| *retired) => return Err(LinkError::Closed),
            incoming = self.incoming.lock() => incoming,
        };
        tokio::select! {
            biased;
            _ = retired.wait_for(|retired| *retired) => Err(LinkError::Closed),
            received = incoming.recv() => received.unwrap_or(Err(LinkError::Closed)),
        }
    }

    async fn close(&self) -> Result<(), LinkError> {
        let closed = self.inner.close().await;
        let _ = self.tasks.close(TASK_CLOSE).await;
        closed
    }
}

/// The new carrier of a switch, plus the old one until `until`: interactive frames are
/// sent on both, and the old carrier's frames of this generation are read beside the new.
pub(crate) struct DuplicatingLink {
    primary: Arc<PumpedLink>,
    secondary: Arc<PumpedLink>,
    generation: u64,
    until: Instant,
    copies: mpsc::Sender<Bytes>,
    secondary_open: std::sync::atomic::AtomicBool,
    /// Owns the copy sender; it ends with the window or the link.
    tasks: Scope,
}

impl DuplicatingLink {
    pub(crate) fn new(
        primary: Arc<PumpedLink>,
        secondary: Arc<PumpedLink>,
        generation: u64,
        window: Duration,
    ) -> Arc<Self> {
        let (copies, mut queued) = mpsc::channel::<Bytes>(COPY_FRAMES);
        let until = Instant::now() + window;
        let old = secondary.clone();
        let tasks = Scope::new("cmux-remote duplicating link");
        tasks.spawn_until_cancelled("copies", async move {
            loop {
                let frame = tokio::select! {
                    biased;
                    () = tokio::time::sleep_until(until) => return,
                    frame = queued.recv() => match frame { Some(frame) => frame, None => return },
                };
                // A copy that fails costs nothing: the new carrier has the frame.
                if old.send(frame).await.is_err() {
                    return;
                }
            }
        });
        Arc::new(Self {
            primary,
            secondary,
            generation,
            until,
            copies,
            secondary_open: std::sync::atomic::AtomicBool::new(true),
            tasks,
        })
    }

    pub(crate) fn until(&self) -> Instant {
        self.until
    }

    /// The next frame and whether the old carrier brought it.
    pub(crate) async fn receive_tagged(&self) -> Result<Option<(Bytes, bool)>, LinkError> {
        loop {
            let reading_old =
                self.secondary_open.load(Ordering::Acquire) && Instant::now() < self.until;
            if !reading_old {
                return Ok(self.primary.receive().await?.map(|frame| (frame, false)));
            }
            tokio::select! {
                biased;
                received = self.primary.receive() => {
                    return Ok(received?.map(|frame| (frame, false)));
                }
                received = self.secondary.receive_any() => match received {
                    Ok(Some(frame)) if frame_generation(&frame) == Some(self.generation) => {
                        return Ok(Some((frame, true)));
                    }
                    // A frame of the old generation was replayed on the new carrier.
                    Ok(Some(_)) => {}
                    Ok(None) | Err(_) => self.secondary_open.store(false, Ordering::Release),
                },
                () = tokio::time::sleep_until(self.until) => {}
            }
        }
    }
}

#[async_trait]
impl FrameLink for DuplicatingLink {
    fn description(&self) -> &str {
        self.primary.description()
    }

    fn maximum_frame_bytes(&self) -> usize {
        self.primary.maximum_frame_bytes()
    }

    fn terminal_control_drain_active(&self) -> bool {
        self.primary.terminal_control_drain_active()
    }

    fn frame_version(&self) -> u8 {
        self.primary.frame_version()
    }

    fn inbound_frames(&self) -> Option<watch::Receiver<u64>> {
        self.primary.inbound_frames()
    }

    fn answers_probes(&self) -> bool {
        self.primary.answers_probes()
    }

    async fn send(&self, frame: Bytes) -> Result<(), LinkError> {
        if frame_lane(&frame) == Some(Lane::Interactive as u8) && Instant::now() < self.until {
            let _ = self.copies.try_send(frame.clone());
        }
        self.primary.send(frame).await
    }

    async fn receive(&self) -> Received {
        Ok(self.receive_tagged().await?.map(|(frame, _)| frame))
    }

    async fn close(&self) -> Result<(), LinkError> {
        let (primary, _) = tokio::join!(self.primary.close(), self.secondary.close());
        let _ = self.tasks.close(TASK_CLOSE).await;
        primary
    }
}
