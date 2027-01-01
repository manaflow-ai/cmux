//! `carrier serve`'s one session per machine: the first accepted connection
//! dials it, and every connection after it opens its own mux control stream
//! on it instead of dialing again. A session is dialed again only when the
//! held one is gone: the daemon no longer has it (past its resume lease),
//! its reader failed for good, a credential for another person replaced
//! the one it was dialed with, or it sat with no stream for the idle time.
//!
//! The dial runs under the slot's lock, so connections accepted while it
//! runs wait for it and share its session; one whose own deadline passes
//! while it waits fails at `ticket`. A failed dial fails only its own
//! connection: the next waiting one dials itself, as each did before.
//!
//! Identity: each session records who dialed it, the [`Identity`] of the
//! credential current when its dial began (the JWT `sub`, else a digest of
//! the whole credential), whichever source that credential came from: a
//! stdin token line, the token file (re-read on every connection) or the
//! environment. A connection rides the held session only when the current
//! credential's identity is the same, read again before the session is
//! picked, after a dial finishes and after a stream opens, so a dial or a
//! stream that another person's credential overtook is never handed out.
//! A session no longer current takes no new stream; the streams already on
//! it keep it until they end, and the last one closes it. Nothing here
//! waits on stdin, and stdin never waits on the slot.
//!
//! Idle close: when a session's last stream ends, it is closed once it has
//! carried no stream for [`DEFAULT_IDLE`] (one timer per idle spell, which
//! does nothing if a stream started meanwhile). A machine nothing uses
//! keeps no relay links open; the next connection dials as before.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::time::Duration;

use cmux_remote::bridge::OpenedMuxControl;
use cmux_remote::connection::ClientConnection;
use cmux_remote::service::ServiceMultiplexer;
use tokio::sync::Mutex;
use tokio::time::Instant;

use super::client::Dialed;
use super::contract::{Failure, Step, Vmk};

/// How long a session with no stream stays open: the daemon's default
/// resume lease, so a burst of uploads or file asks rides one session.
pub(super) const DEFAULT_IDLE: Duration = Duration::from_secs(120);

/// How long a new stream waits on an already-held session before failing fast.
/// Above [`super::client::RESUME_DEADLINE`] (10 s) so a short resume blip still
/// rides the existing session, and well below the 180 s dial deadline so a
/// blackholed machine does not hang every attach for three minutes. Timing out
/// never retires the held session: existing streams stay open and the session
/// keeps resuming in the background.
pub(super) const HELD_OPEN_TIMEOUT: Duration = Duration::from_secs(15);

/// The held session and how many connections it carries.
pub(super) struct Held {
    connection: Arc<ClientConnection>,
    multiplexer: Arc<ServiceMultiplexer>,
    vmk: Option<Vmk>,
    streams: AtomicUsize,
    /// Bumped by each stream start: an idle close armed before it does
    /// nothing.
    epoch: AtomicU64,
    /// No new stream may start on it (idle, or no longer the current
    /// credential's).
    retired: AtomicBool,
    closed: AtomicBool,
    /// Who dialed it: the credential current when its dial began.
    identity: Option<Identity>,
}

impl Held {
    fn retired(&self) -> bool {
        self.retired.load(Ordering::Acquire)
    }

    /// Whether `now` (the current credential's identity) is the one that
    /// dialed it. A session whose dial had no readable credential is no
    /// one's to share.
    fn serves(&self, now: Option<&Identity>) -> bool {
        self.identity.is_some() && self.identity.as_ref() == now
    }

    fn alive(&self) -> bool {
        !self.retired()
            && !self.closed.load(Ordering::Acquire)
            && !self.connection.session_unavailable()
            && !self.multiplexer.session_unavailable()
            && self.multiplexer.subscribe_fatal().borrow().is_none()
    }

    /// Closes the session once, however many callers ask.
    async fn close(&self) {
        if self.closed.swap(true, Ordering::AcqRel) {
            return;
        }
        self.multiplexer.shutdown().await;
        let _ = self.connection.close().await;
    }
}

type Shared = Arc<Mutex<Option<Arc<Held>>>>;

/// Who a credential names (`answer::HttpSource::identity`).
pub(super) type Identity = String;

/// The current credential's identity, read afresh on each call.
pub(super) type IdentityNow = Arc<dyn Fn() -> Option<Identity> + Send + Sync>;

/// The machine's session, if one is held.
pub(super) struct Slot {
    held: Shared,
    idle: Duration,
    open_timeout: Duration,
    identity: IdentityNow,
}

/// One connection's claim on the held session. [`Lease::end`] gives it
/// back; the last one back arms the idle close (or closes a retired
/// session at once).
pub(super) struct Lease {
    held: Arc<Held>,
    slot: Shared,
    idle: Duration,
}

/// Why a connection got no stream. `dialed`: the failure is a dial's,
/// whose attempts wrote their own route and phases lines; otherwise it
/// came from the held session (or the wait for another connection's dial)
/// and nothing has logged it yet.
pub(super) struct Refused {
    pub failure: Failure,
    pub dialed: bool,
    /// How long the held session's stream open ran before it failed (zero
    /// when it failed waiting for the slot or a dial).
    pub opened: Duration,
}

impl Refused {
    fn waiting(failure: Failure) -> Self {
        Self { failure, dialed: false, opened: Duration::ZERO }
    }
}

/// A connection's mux control stream, ready to carry.
pub(super) struct Stream {
    pub mux: OpenedMuxControl,
    pub vmk: Option<Vmk>,
    pub lease: Lease,
    /// Whether this connection dialed the session (else it rode a held one).
    pub dialed: bool,
    /// On a held session, how long its stream took to open once the slot
    /// handed the session over (the wait for the slot or another
    /// connection's dial is not in it). Zero for a dial's own stream, whose
    /// attempt line has its steps.
    pub opened: Duration,
}

impl Slot {
    pub(super) fn new(idle: Duration, identity: IdentityNow) -> Self {
        Self { held: Arc::new(Mutex::new(None)), idle, open_timeout: HELD_OPEN_TIMEOUT, identity }
    }

    #[cfg(test)]
    fn with_open_timeout(idle: Duration, open_timeout: Duration, identity: IdentityNow) -> Self {
        Self { held: Arc::new(Mutex::new(None)), idle, open_timeout, identity }
    }

    fn lease(&self, held: &Arc<Held>) -> Lease {
        held.streams.fetch_add(1, Ordering::AcqRel);
        held.epoch.fetch_add(1, Ordering::AcqRel);
        Lease { held: held.clone(), slot: self.held.clone(), idle: self.idle }
    }

    /// A mux control stream for one connection: on the held session when it
    /// is alive, else on a session `dial` makes (and the slot then holds).
    /// Everything stays inside `deadline`; `dial` keeps it itself.
    pub(super) async fn stream<F, Fut>(
        &self,
        deadline: Instant,
        mut dial: F,
    ) -> Result<Stream, Refused>
    where
        F: FnMut() -> Fut,
        Fut: Future<Output = Result<Dialed, Failure>>,
    {
        // A held session that turns out gone when its stream is refused is
        // dropped once and the next pass dials; a session retired while its
        // dial or its stream open was in flight is never handed out, and the
        // next pass dials with the current credential. The deadline bounds
        // every pass.
        let mut refused_once = false;
        loop {
            if Instant::now() >= deadline {
                return Err(Refused::waiting(Failure::deadline(Step::Ticket)));
            }
            let mut guard = tokio::time::timeout_at(deadline, self.held.lock())
                .await
                .map_err(|_| Refused::waiting(Failure::deadline(Step::Ticket)))?;
            let now = (self.identity)();
            match guard.as_ref() {
                Some(held) if held.alive() && held.serves(now.as_ref()) => {
                    let held = held.clone();
                    let lease = self.lease(&held);
                    drop(guard);
                    let opening = Instant::now();
                    match on_held(&held, lease, deadline, self.open_timeout, &self.identity).await {
                        Ok(stream) => return Ok(Stream { opened: opening.elapsed(), ..stream }),
                        Err(Some(failure)) => {
                            return Err(Refused {
                                opened: opening.elapsed(),
                                ..Refused::waiting(failure)
                            });
                        }
                        Err(None) if held.retired() || !held.serves((self.identity)().as_ref()) => {
                            continue;
                        }
                        Err(None) if !refused_once => {
                            refused_once = true;
                            continue;
                        }
                        Err(None) => {
                            return Err(Refused::waiting(Failure::fatal(
                                Step::Handshake,
                                "the held session refused a stream twice",
                            )));
                        }
                    }
                }
                // Gone, or another person's: no new stream; its last stream
                // closes it. One with none left closes off the slot's lock,
                // so neither this dial nor the connections waiting on it
                // wait for the close (the deadline does not bound it).
                Some(_) => {
                    if let Some(gone) = guard.take() {
                        gone.retired.store(true, Ordering::Release);
                        if gone.streams.load(Ordering::Acquire) == 0 {
                            tokio::spawn(async move { gone.close().await });
                        }
                    }
                }
                None => {}
            }
            let Dialed { connection, multiplexer, mux, vmk, .. } = dial()
                .await
                .map_err(|failure| Refused { dialed: true, ..Refused::waiting(failure) })?;
            let held = Arc::new(Held {
                connection,
                multiplexer,
                vmk,
                streams: AtomicUsize::new(0),
                epoch: AtomicU64::new(0),
                retired: AtomicBool::new(false),
                closed: AtomicBool::new(false),
                identity: now,
            });
            // Dialed with a credential another person's replaced meanwhile:
            // closed, never handed out.
            // Closed off the lock, as above.
            if (self.identity)() != held.identity {
                tokio::spawn(async move {
                    mux.close().await;
                    held.close().await;
                });
                continue;
            }
            let lease = self.lease(&held);
            *guard = Some(held);
            return Ok(Stream { mux, vmk, lease, dialed: true, opened: Duration::ZERO });
        }
    }

    /// Closes the held session (serve is stopping).
    pub(super) async fn close(&self) {
        let held = self.held.lock().await.take();
        if let Some(held) = held {
            held.close().await;
        }
    }
}

fn held_open_deadline(deadline: Instant, now: Instant, open_timeout: Duration) -> Instant {
    now.checked_add(open_timeout).map_or(deadline, |bound| deadline.min(bound))
}

/// A stream on a held session. `Err(None)`: the session is gone or was
/// retired meanwhile (the caller dials); `Err(Some(_))`: this connection's
/// failure.
async fn on_held(
    held: &Arc<Held>,
    lease: Lease,
    deadline: Instant,
    open_timeout: Duration,
    identity: &IdentityNow,
) -> Result<Stream, Option<Failure>> {
    let open_deadline = held_open_deadline(deadline, Instant::now(), open_timeout);
    match tokio::time::timeout_at(open_deadline, OpenedMuxControl::open(&held.multiplexer)).await {
        // Retired, or another person's credential arrived, while the stream
        // opened: not handed out; the caller dials with the current one.
        Ok(Ok(mux)) if held.retired() || !held.serves(identity().as_ref()) => {
            mux.close().await;
            lease.end().await;
            Err(None)
        }
        Ok(Ok(mux)) => {
            Ok(Stream { mux, vmk: held.vmk, lease, dialed: false, opened: Duration::ZERO })
        }
        // The session is gone (the daemon lost it) or its reader failed for
        // good: it takes no new stream, and the caller dials a fresh session.
        Ok(Err(_)) => {
            held.retired.store(true, Ordering::Release);
            lease.end().await;
            Err(None)
        }
        // The session is resuming (the relay or the machine is away) and did
        // not answer within `open_timeout` (or this connection's deadline).
        // Fail fast without retiring the held session so existing streams stay
        // open and the session keeps resuming in the background.
        Err(_) => {
            lease.end().await;
            Err(Some(Failure::deadline(Step::Relay)))
        }
    }
}

impl Lease {
    /// The connection is done with the session.
    pub(super) async fn end(self) {
        let Self { held, slot, idle } = self;
        if held.streams.fetch_sub(1, Ordering::AcqRel) != 1 {
            return;
        }
        if held.retired() {
            held.close().await;
            return;
        }
        let armed = held.epoch.load(Ordering::Acquire);
        tokio::spawn(async move {
            tokio::time::sleep(idle).await;
            let mut guard = slot.lock().await;
            // A stream started since (or one is still open): not idle.
            if held.streams.load(Ordering::Acquire) != 0
                || held.epoch.load(Ordering::Acquire) != armed
            {
                return;
            }
            held.retired.store(true, Ordering::Release);
            if guard.as_ref().is_some_and(|current| Arc::ptr_eq(current, &held)) {
                *guard = None;
            }
            drop(guard);
            held.close().await;
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn held_open_timeout_exceeds_resume_deadline() {
        assert!(HELD_OPEN_TIMEOUT > super::super::client::RESUME_DEADLINE);
    }

    #[test]
    fn held_open_deadline_caps_long_dial_deadline_at_open_timeout() {
        let now = Instant::now();
        let long_deadline = now + Duration::from_secs(180);
        assert_eq!(
            held_open_deadline(long_deadline, now, HELD_OPEN_TIMEOUT),
            now + HELD_OPEN_TIMEOUT
        );
    }

    #[test]
    fn held_open_deadline_preserves_shorter_caller_deadline() {
        let now = Instant::now();
        let short_deadline = now + Duration::from_secs(3);
        assert_eq!(held_open_deadline(short_deadline, now, HELD_OPEN_TIMEOUT), short_deadline);
    }

    #[cfg(unix)]
    #[tokio::test(start_paused = true)]
    async fn on_held_fails_fast_at_open_timeout_without_retiring_the_held_session() {
        use std::collections::BTreeMap;

        use cmux_remote::connection::{ClientConnectionConfig, ReconnectPolicy};
        use cmux_remote::crypto::{ClientAuthMode, StaticIdentity};
        use cmux_remote::daemon::{RemoteDaemon, serve_unix};
        use cmux_remote::identity::AuthDatabase;
        use cmux_remote::provider::{ConnectRequest, TransportProvider, UnixProvider};
        use cmux_remote::service::EndpointRole;
        use cmux_remote::session::SessionLimits;
        use cmux_remote_protocol::{LanePolicy, SessionId};
        use url::Url;

        let dir = tempfile::tempdir().unwrap();
        let auth = AuthDatabase::load_or_create(dir.path(), "held-open-timeout", false).unwrap();
        let expected = auth.identity().public_key();
        let (daemon, mut accepted) = RemoteDaemon::new(auth, SessionLimits::default());
        // Answer heartbeats so the session stays alive, but never answer MuxControl opens
        // (matching a silent/blackholed relay link).
        tokio::spawn(async move {
            while let Some(conn) = accepted.recv().await {
                tokio::spawn(async move { while let Ok(Some(_)) = conn.receive().await {} });
            }
        });
        let sock = dir.path().join("daemon.sock");
        let server = serve_unix(daemon, &sock, 65_535).await.unwrap();
        let group = UnixProvider::new(65_535)
            .connect(ConnectRequest {
                endpoint: Url::from_file_path(&sock).unwrap(),
                session: SessionId([9; 16]),
                lane_policy: LanePolicy::Single,
                routing: BTreeMap::new(),
            })
            .await
            .unwrap();
        let connection = ClientConnection::connect(
            group,
            ClientConnectionConfig {
                sleep: cmux_remote::connection::FarSleep::Untold("a test machine never pauses"),
                identity: StaticIdentity::generate().unwrap(),
                expected_daemon: Some(expected),
                auth: ClientAuthMode::Carrier,
                device_name: "held-open-timeout".into(),
                session: SessionId([9; 16]),
                lane_policy: LanePolicy::Single,
                limits: SessionLimits::default(),
                reconnect: ReconnectPolicy::default(),
            },
        )
        .await
        .unwrap();
        let multiplexer = ServiceMultiplexer::new(connection.clone(), EndpointRole::Client);

        let identity: IdentityNow = Arc::new(|| Some("user-a".to_owned()));
        let slot = Slot::with_open_timeout(DEFAULT_IDLE, HELD_OPEN_TIMEOUT, identity);
        let held = Arc::new(Held {
            connection,
            multiplexer,
            vmk: None,
            streams: AtomicUsize::new(0),
            epoch: AtomicU64::new(0),
            retired: AtomicBool::new(false),
            closed: AtomicBool::new(false),
            identity: Some("user-a".to_owned()),
        });
        *slot.held.lock().await = Some(held.clone());

        let deadline = Instant::now() + Duration::from_secs(180);
        let err = match slot
            .stream(deadline, || async {
                panic!("a timed-out held stream open must not retire or re-dial the session")
            })
            .await
        {
            Ok(_) => panic!("silent held session unexpectedly opened a stream"),
            Err(err) => err,
        };

        assert!(!err.dialed);
        assert_eq!(err.failure.step, Step::Relay);
        assert!(err.opened >= HELD_OPEN_TIMEOUT, "opened too early: {:?}", err.opened);
        assert!(
            err.opened < Duration::from_secs(30),
            "hung near the 180 s dial deadline instead of failing fast: {:?}",
            err.opened
        );
        assert!(!held.retired(), "timing out must not retire the held session");
        assert!(held.alive(), "held session must stay alive to keep resuming");
        assert_eq!(held.streams.load(Ordering::Acquire), 0, "lease was not released");

        slot.close().await;
        server.shutdown().await.unwrap();
    }
}
