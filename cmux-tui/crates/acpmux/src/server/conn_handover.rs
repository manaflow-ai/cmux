//! A take-over moves the accepted socket connections that hold no state to the next daemon
//! (RFD 0082 path 3; Leo 2026-11-23: "we ought to have more graceful handoffs... and
//! fundamentally be able to reconnect ... faster"). The listener handover
//! (`daemon/listener_handover.rs`) keeps the listen queue open, so no connect is refused; a
//! connection the old daemon had already accepted still ended with it, and its client's next
//! request failed and redialed: one failed request per client per take-over.
//!
//! A connection is plain while every line it sent was a `_acpmux/status` request: it has no
//! `initialize`, no subscription, no session, nothing the old daemon keeps for it, so the next
//! daemon can serve the same socket as a connection it accepted itself. For those, at the stop:
//!
//! 1. [`park`] asks each plain connection's reader to stop. It stops only between lines (nothing
//!    read and not yet parsed) and reads no more: what the client sends from then on waits in the
//!    socket for the next daemon.
//! 2. [`hand`] waits, within [`SETTLE_WITHIN`], for the answers to what each parked connection
//!    already read to be written (and, within [`CAPTURE_WITHIN`], for each capture in progress
//!    to end), and sends each such socket to the next daemon by descriptor.
//!    From then on this daemon writes nothing to it and never shuts it down ([`KeepOpen`]), so
//!    the client reads no end of file. This runs before the stop's drain (`shutdown_drain.rs`),
//!    which refuses what a connection reads after it.
//! 3. The next daemon serves each as an accepted connection (`serve_accepted`).
//!
//! Any other connection (one that said `initialize`, attached a chat, has a line half read, or
//! whose answer did not leave in time) ends as before: its client is told `daemon.restarting`
//! and redials into the queue the next daemon serves. The cost is one map entry per local
//! connection and, until its first other line, one parse of each line.

#![cfg_attr(not(unix), allow(dead_code))]

use std::collections::HashMap;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::io::AsyncWrite;

/// How long [`hand`] waits for the parked connections' readers to stop and answers to leave.
// timeout: a connection not settled then ends as before (its client redials); the stop goes on.
pub(crate) const SETTLE_WITHIN: Duration = Duration::from_millis(100);
/// How long [`hand`] waits for a capture in progress (`conn_capture.rs`): the capture's own
/// bounds, its loop's start, its wait for answers and its writer's fence, and a look to spare.
// timeout: a capture still going then is given up (`Movable::give_up`): its connection ends as
// before, its client told `daemon.restarting`; the stop goes on.
pub(crate) const CAPTURE_WITHIN: Duration = BEGIN_WITHIN
    .saturating_add(super::conn_capture::IDLE_WITHIN)
    .saturating_add(super::conn_capture::FENCE_WITHIN)
    .saturating_add(Duration::from_millis(10));
/// How often that wait looks again: it reads atomics.
const LOOK: Duration = Duration::from_millis(2);

const SERVING: u8 = 0;
const PARKED: u8 = 1;
const KEPT: u8 = 2;
/// An initialized connection's reader parked: its state is being captured (`conn_capture.rs`).
const CAPTURING: u8 = 3;
/// Its state is captured and everything the client is owed is written: it may go.
const CAPTURED: u8 = 4;
/// Its connection loop took the capture up: the reader waits for the end of it.
const BEGUN: u8 = 5;
/// How long a reader of an initialized connection waits for its loop to take the capture up
/// (a loop busy in a request may not for long): then it reads on, as it did before captures.
const BEGIN_WITHIN: Duration = Duration::from_millis(100);

/// The line the capture queues behind a connection's output: the writer that reaches it has
/// written everything before it and writes nothing after (`write_lines`).
pub(crate) const FENCE: &str = "\u{1}cst1-fence\n";

/// One local connection, as the handover sees it.
pub(crate) struct Movable {
    /// The connection's socket. Read only while the reader is parked: it holds the read half
    /// then, so the descriptor is open.
    #[cfg(unix)]
    fd: std::os::fd::RawFd,
    /// Every line so far was a `_acpmux/status` request.
    plain: AtomicBool,
    /// Lines the reader gave the server, each a request that gets one answer.
    forwarded: AtomicU64,
    /// Lines written to the socket.
    written: AtomicU64,
    park: tokio::sync::Notify,
    state: AtomicU8,
    /// Sent to the next daemon: no write, no shutdown.
    moved: AtomicBool,
    /// The stop may move connections that said `initialize` (the next daemon asked for them).
    capture_ok: AtomicBool,
    /// The connection sent a request a frame cannot carry.
    tainted: AtomicBool,
    /// The `initialize` params the connection sent, as the next daemon replays them.
    hello: Mutex<Option<serde_json::Value>>,
    /// The state frame captured for the next daemon.
    captured: Mutex<Option<serde_json::Value>>,
    /// The prompts it read, which a frame carries while they run (`prompt_carry.rs`).
    pub(crate) prompts: super::prompt_carry::Held,
    /// The reader parked an initialized connection: the connection loop captures it.
    capture: tokio::sync::Notify,
    /// The capture was refused: the reader reads on.
    resume: tokio::sync::Notify,
}

static LIVE: Mutex<Option<HashMap<u64, Arc<Movable>>>> = Mutex::new(None);
static NEXT: AtomicU64 = AtomicU64::new(0);

/// A connection's entry among the live ones; dropped with the connection.
pub(crate) struct Watched {
    id: u64,
    pub(crate) movable: Arc<Movable>,
}

impl Drop for Watched {
    fn drop(&mut self) {
        if let Some(live) = LIVE.lock().unwrap_or_else(PoisonError::into_inner).as_mut() {
            live.remove(&self.id);
        }
    }
}

/// Watch a connection just accepted on `stream`.
#[cfg(unix)]
pub(crate) fn watch(stream: &crate::local_stream::Stream) -> Option<Watched> {
    use std::os::fd::AsRawFd as _;
    let movable = Arc::new(Movable {
        fd: stream.as_raw_fd(),
        plain: AtomicBool::new(true),
        forwarded: AtomicU64::new(0),
        written: AtomicU64::new(0),
        park: tokio::sync::Notify::new(),
        state: AtomicU8::new(SERVING),
        moved: AtomicBool::new(false),
        capture_ok: AtomicBool::new(false),
        tainted: AtomicBool::new(false),
        hello: Mutex::new(None),
        captured: Mutex::new(None),
        prompts: Default::default(),
        capture: tokio::sync::Notify::new(),
        resume: tokio::sync::Notify::new(),
    });
    let id = NEXT.fetch_add(1, Ordering::Relaxed);
    LIVE.lock()
        .unwrap_or_else(PoisonError::into_inner)
        .get_or_insert_with(HashMap::new)
        .insert(id, movable.clone());
    Some(Watched { id, movable })
}

/// No descriptor passing off Unix: no connection is watched.
#[cfg(not(unix))]
pub(crate) fn watch(_stream: &crate::local_stream::Stream) -> Option<Watched> {
    None
}

/// Whether `line` is a `_acpmux/status` request with an id: a read that leaves nothing behind
/// on its connection and gets exactly one answer.
fn plain_request(line: &str) -> bool {
    if line.len() > 512 || !line.contains(crate::rpc::method::MUX_STATUS) {
        return false;
    }
    matches!(
        crate::rpc::Message::parse(line),
        Ok(crate::rpc::Message::Request { method, .. }) if method == crate::rpc::method::MUX_STATUS
    )
}

impl Movable {
    /// The reader read `line` (None: one it does not give the server as a request).
    /// A line the restore replays (`conn_capture::replay`): one that is not a plain request
    /// makes the connection no longer plain. A plain one is not counted: its reply is the
    /// replay's, which never reaches the client, so [`Self::settled`] would wait for it.
    pub(crate) fn replayed(&self, line: &str) {
        if !plain_request(line) {
            self.plain.store(false, Ordering::SeqCst);
        }
    }

    pub(crate) fn saw(&self, line: Option<&str>) {
        if !self.plain.load(Ordering::Relaxed) {
            return;
        }
        if line.is_some_and(plain_request) {
            self.forwarded.fetch_add(1, Ordering::SeqCst);
        } else {
            self.plain.store(false, Ordering::SeqCst);
        }
    }

    /// Resolves once the stop asks this connection's reader to park.
    pub(crate) async fn park_asked(&self) {
        self.park.notified().await;
    }

    /// The reader's answer to [`Movable::park_asked`]: it parks (true, and must read no more)
    /// only when the connection is plain and `between_lines` (it holds no byte read and not yet
    /// given to the server); otherwise it reads on as before.
    pub(crate) fn settle(&self, between_lines: bool) -> bool {
        let plain = self.plain.load(Ordering::SeqCst);
        let parks = between_lines && (plain || self.asked_to_capture());
        let state = match (parks, plain) {
            (false, _) => KEPT,
            (true, true) => PARKED,
            (true, false) => CAPTURING,
        };
        self.state.store(state, Ordering::SeqCst);
        if parks && !plain {
            self.capture.notify_one();
        }
        parks
    }

    pub(crate) fn taint(&self) {
        self.tainted.store(true, Ordering::SeqCst);
    }

    pub(crate) fn tainted(&self) -> bool {
        self.tainted.load(Ordering::SeqCst)
    }

    fn asked_to_capture(&self) -> bool {
        self.capture_ok.load(Ordering::SeqCst) && self.hello().is_some() && !self.tainted()
    }

    /// Whether the reader, parked, will not read again (a plain connection): the other kind
    /// waits for [`Movable::resumed`], which a refused capture ends.
    pub(crate) fn stays_parked(&self) -> bool {
        self.state.load(Ordering::SeqCst) == PARKED
    }

    /// Waits for the capture to end. A loop that does not take it up within [`BEGIN_WITHIN`] loses
    /// it: the connection reads on and ends as it did before captures.
    pub(crate) async fn resumed(&self) {
        let waited = tokio::time::timeout(BEGIN_WITHIN, self.resume.notified()).await;
        if waited.is_err()
            && self
                .state
                .compare_exchange(CAPTURING, KEPT, Ordering::SeqCst, Ordering::SeqCst)
                .is_ok()
        {
            return;
        }
        self.resume.notified().await;
    }

    /// The connection loop takes the capture up; false when the reader gave it up meanwhile.
    pub(crate) fn begin(&self) -> bool {
        self.state.compare_exchange(CAPTURING, BEGUN, Ordering::SeqCst, Ordering::SeqCst).is_ok()
    }

    /// The connection said `initialize` with `params` (the last one counts).
    pub(crate) fn note_hello(&self, params: serde_json::Value) {
        *self.hello.lock().unwrap_or_else(PoisonError::into_inner) = Some(params);
    }

    pub(crate) fn hello(&self) -> Option<serde_json::Value> {
        self.hello.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }

    /// Resolves once the reader parked this initialized connection.
    pub(crate) async fn capture_asked(&self) {
        self.capture.notified().await;
    }

    /// The state to send with the connection, queued before its fence.
    pub(crate) fn keep_state(&self, frame: serde_json::Value) {
        *self.captured.lock().unwrap_or_else(PoisonError::into_inner) = Some(frame);
    }

    /// The capture is refused: the connection serves on and ends as before.
    pub(crate) fn refuse(&self) {
        self.state.store(KEPT, Ordering::SeqCst);
        self.resume.notify_one();
    }

    /// The writer reached the fence. True: the capture holds, and nothing of this connection is
    /// written from here. False: [`hand`] gave the capture up first, so the socket stays with
    /// this daemon, which writes on (the `daemon.restarting` answers of the stop's drain).
    pub(crate) fn fenced(&self) -> bool {
        if self.state.compare_exchange(BEGUN, CAPTURED, Ordering::SeqCst, Ordering::SeqCst).is_err()
        {
            return false;
        }
        self.moved.store(true, Ordering::SeqCst);
        true
    }

    /// A capture still in progress (asked, or its loop on it).
    fn capturing(&self) -> bool {
        matches!(self.state.load(Ordering::SeqCst), CAPTURING | BEGUN)
    }

    /// The capture still in progress is taken up by its loop and not given up.
    pub(crate) fn capture_begun(&self) -> bool {
        self.state.load(Ordering::SeqCst) == BEGUN
    }

    /// Give a capture still in progress up: its connection serves on, and a fence its writer
    /// reaches later is no stop ([`Self::fenced`]). Nothing for one captured or never asked.
    pub(crate) fn give_up(&self) -> bool {
        let given_up = [CAPTURING, BEGUN].into_iter().any(|from| {
            self.state.compare_exchange(from, KEPT, Ordering::SeqCst, Ordering::SeqCst).is_ok()
        });
        if given_up {
            self.resume.notify_one();
        }
        given_up
    }

    fn settled(&self) -> bool {
        match self.state.load(Ordering::SeqCst) {
            SERVING => false,
            PARKED => self.written.load(Ordering::SeqCst) >= self.forwarded.load(Ordering::SeqCst),
            CAPTURING | BEGUN => false,
            _ => true,
        }
    }

    fn movable(&self) -> bool {
        match self.state.load(Ordering::SeqCst) {
            PARKED => self.settled(),
            CAPTURED => true,
            _ => false,
        }
    }
}

/// The connections asked to park.
pub(crate) struct Parked(Vec<Arc<Movable>>);

/// Ask every plain connection's reader to park, so it reads nothing the next daemon should
/// answer.
///
/// When the next daemon takes the state of a connection that said `initialize`
/// (`conn_capture.rs`), those are asked too.
pub(crate) fn park() -> Parked {
    let initialized = crate::daemon::listener_handover::takes_initialized();
    let asked: Vec<Arc<Movable>> = LIVE
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .iter()
        .flat_map(HashMap::values)
        .filter(|m| {
            m.plain.load(Ordering::SeqCst) || (initialized && m.hello().is_some() && !m.tainted())
        })
        .cloned()
        .collect();
    for movable in &asked {
        movable.capture_ok.store(initialized, Ordering::SeqCst);
        movable.park.notify_one();
    }
    Parked(asked)
}

/// Give each parked connection whose answers all left to `send` (its socket), in order, until
/// one fails. How many went.
#[cfg(unix)]
pub(crate) async fn hand(
    parked: Parked,
    mut send: impl FnMut(std::os::fd::BorrowedFd<'_>, Option<serde_json::Value>) -> std::io::Result<()>,
) -> usize {
    let started = tokio::time::Instant::now();
    while !parked.0.iter().all(|m| m.settled()) {
        let waited = started.elapsed();
        if waited >= CAPTURE_WITHIN
            || (waited >= SETTLE_WITHIN && !parked.0.iter().any(|m| m.capturing()))
        {
            break;
        }
        tokio::time::sleep(LOOK).await;
    }
    // Decided here, for each, before any goes: a capture still in progress is given up, so its
    // writer never stops at a fence for a socket this does not send. Without it the writer of a
    // capture that ended past this wait stopped writing for good, its socket stayed here, and
    // its client read the connection's end with no answer to its prompt when this daemon exited
    // (a cold take-over, or one on a loaded host: one redial, its chat's records sent again).
    for movable in &parked.0 {
        movable.give_up();
    }
    let mut sent = 0;
    for movable in parked.0.iter().filter(|m| m.movable()) {
        // Before the send: from here this daemon neither writes to the socket nor shuts it down.
        movable.moved.store(true, Ordering::SeqCst);
        // SAFETY: the reader parked ([`Movable::settle`]) and holds its read half for good, so
        // the descriptor is this connection's open socket for the whole call.
        let fd = unsafe { std::os::fd::BorrowedFd::borrow_raw(movable.fd) };
        let state = movable.captured.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Err(e) = send(fd, state) {
            movable.moved.store(false, Ordering::SeqCst);
            tracing::warn!("connection handover stopped after {sent}: {e}");
            break;
        }
        sent += 1;
    }
    sent
}

/// A connection's write half. Counts the lines written; once the connection moved to the next
/// daemon it writes nothing more, and its drop leaves the socket open (dropping a unix write
/// half shuts the socket's write side down, which the next daemon's copy would share).
pub(crate) struct KeepOpen<W> {
    inner: Option<W>,
    movable: Option<Arc<Movable>>,
}

impl<W> KeepOpen<W> {
    pub(crate) fn new(inner: W, movable: Option<Arc<Movable>>) -> Self {
        Self { inner: Some(inner), movable }
    }

    fn moved(&self) -> bool {
        self.movable.as_ref().is_some_and(|m| m.moved.load(Ordering::SeqCst))
    }
}

impl<W> Drop for KeepOpen<W> {
    fn drop(&mut self) {
        if self.moved() {
            std::mem::forget(self.inner.take());
        }
    }
}

fn moved_error() -> std::io::Error {
    std::io::Error::new(std::io::ErrorKind::BrokenPipe, "the connection moved to the next daemon")
}

impl<W: AsyncWrite + Unpin> AsyncWrite for KeepOpen<W> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        if self.moved() {
            return Poll::Ready(Err(moved_error()));
        }
        let this = &mut *self;
        let Some(inner) = this.inner.as_mut() else {
            return Poll::Ready(Err(moved_error()));
        };
        let wrote = Pin::new(inner).poll_write(cx, buf);
        if let (Poll::Ready(Ok(n)), Some(movable)) = (&wrote, &this.movable)
            && movable.plain.load(Ordering::Relaxed)
        {
            let lines = buf.iter().take(*n).filter(|b| **b == b'\n').count() as u64;
            movable.written.fetch_add(lines, Ordering::SeqCst);
        }
        wrote
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        match self.inner.as_mut() {
            Some(inner) => Pin::new(inner).poll_flush(cx),
            None => Poll::Ready(Ok(())),
        }
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        if self.moved() {
            return Poll::Ready(Ok(()));
        }
        match self.inner.as_mut() {
            Some(inner) => Pin::new(inner).poll_shutdown(cx),
            None => Poll::Ready(Ok(())),
        }
    }
}

#[cfg(all(test, acpmux_tests_server, unix))]
mod tests {
    use super::*;
    use tokio::io::AsyncWriteExt as _;

    #[test]
    fn only_status_requests_keep_a_connection_plain() {
        assert!(plain_request(r#"{"jsonrpc":"2.0","id":1,"method":"_acpmux/status","params":{}}"#));
        assert!(!plain_request(r#"{"jsonrpc":"2.0","method":"_acpmux/status"}"#));
        assert!(!plain_request(r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#));
        assert!(!plain_request(
            r#"{"jsonrpc":"2.0","id":1,"method":"session/prompt","params":{"t":"_acpmux/status"}}"#
        ));
    }

    /// A capture its writer had not fenced when the hand-over sent the connections is given up:
    /// its socket did not go, so a fence reached later must not stop its writer (which then
    /// wrote nothing more, and its client read the end with no answer when the daemon exited).
    /// One fenced in time goes.
    #[tokio::test]
    async fn a_capture_fenced_after_the_hand_over_writes_on() {
        for fenced_first in [true, false] {
            let (server, _client) = tokio::net::UnixStream::pair().unwrap();
            let watched = watch(&server).unwrap();
            let movable = watched.movable.clone();
            movable.saw(Some(r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#));
            movable.note_hello(serde_json::json!({}));
            movable.capture_ok.store(true, Ordering::SeqCst);
            assert!(movable.settle(true), "an initialized connection parks for its capture");
            assert!(movable.begin());
            if fenced_first {
                assert!(movable.fenced());
            }
            let started = tokio::time::Instant::now();
            let sent = hand(Parked(vec![movable.clone()]), |_, _| Ok(())).await;
            if fenced_first {
                assert_eq!(sent, 1);
                assert!(started.elapsed() < SETTLE_WITHIN, "a captured connection goes at once");
            } else {
                assert_eq!(sent, 0);
                assert!(started.elapsed() >= CAPTURE_WITHIN, "a capture in progress is waited for");
                assert!(!movable.fenced(), "the given-up capture's fence is no stop");
                assert!(!movable.moved.load(Ordering::SeqCst), "its writer writes on");
            }
        }
    }

    /// A moved connection's write half writes nothing more and leaves the socket open; one that
    /// did not move ends the client's read as it always did.
    #[tokio::test]
    async fn a_moved_write_half_leaves_the_socket_open() {
        use tokio::io::AsyncReadExt as _;
        for moves in [true, false] {
            let (server, mut client) = tokio::net::UnixStream::pair().unwrap();
            let watched = watch(&server).unwrap();
            let (rd, wr) = server.into_split();
            let mut wr = KeepOpen::new(wr, Some(watched.movable.clone()));
            watched.movable.saw(Some(r#"{"jsonrpc":"2.0","id":1,"method":"_acpmux/status"}"#));
            // Not `park()`: that asks every live connection of this test process.
            let parked = Parked(vec![watched.movable.clone()]);
            assert!(!watched.movable.settled(), "its reader has not answered");
            assert!(watched.movable.settle(true));
            assert!(!watched.movable.settled(), "its answer has not left");
            wr.write_all(b"{\"id\":1}\n").await.unwrap();
            assert!(watched.movable.settled());
            if moves {
                let mut seen = 0;
                let sent = hand(parked, |_, _| {
                    seen += 1;
                    Ok(())
                })
                .await;
                assert_eq!((sent, seen), (1, 1));
                assert!(wr.write_all(b"late\n").await.is_err());
            }
            drop(wr);
            let mut got = vec![0u8; 64];
            let n = client.read(&mut got).await.unwrap();
            assert_eq!(&got[..n], b"{\"id\":1}\n");
            let end = tokio::time::timeout(Duration::from_millis(100), client.read(&mut got)).await;
            if moves {
                assert!(end.is_err(), "a moved connection reads no end of file");
            } else {
                assert_eq!(end.unwrap().unwrap(), 0);
            }
            drop(rd);
        }
    }
}
