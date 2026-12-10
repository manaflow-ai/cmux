//! A client link's life across remote sessions, as types: `Connecting -> Linked -> Lost ->
//! Relinking -> Linked`.
//!
//! A carrier drop is not a state here: the session's own connection redials it and resumes the
//! session (`ClientConnection`), whatever the drop's cause. A session is lost when the daemon no
//! longer has it: a network cut longer than the daemon's resume lease
//! (`cmux_remote::daemon::DEFAULT_RESUME_LEASE`), or a host daemon that restarted or was
//! replaced (its sidecar, which held the session, ends with it). The terminals live on in the
//! host's mux owner either way. A link that may relink ([`relinks`]) then opens a new session
//! with the same identity, routes and daemon key, on the same local socket, so its owner (the
//! app's machine link, `remote connect --headless`) re-attaches to the same terminals with no
//! action by a person. A link that may not ends with the lost session, as before.
//!
//! Each state is its own type, and a transition consumes the state it leaves: a lost session
//! cannot be served again, a relink starts only from a lost session, and only a connect or a
//! relink makes a linked one. An illegal transition does not compile, since the state has no
//! method for it (`Link<Lost>` has no `linked`, `Link<Linked>` no `relink`, `Link<Connecting>`
//! no `lost`).
//!
//! Every linked session goes out on one watch channel, which the runtime's handle reads
//! (`ClientRuntimeHandle::subscribe_sessions`): the owner sees the new session as it is linked.

use std::sync::Arc;

use anyhow::anyhow;
use cmux_remote::bridge::serve_mux_bridge;
use cmux_remote::connection::ClientConnection;
use cmux_remote::crypto::ClientAuthMode;
use cmux_remote::service::ServiceMultiplexer;
use cmux_remote_protocol::SessionId;
use tokio::sync::{oneshot, watch};

use super::client_socket::ClientSocketLease;
use super::{ClientRuntimeOptions, wait_for_fatal, wait_for_shutdown};

/// One remote session of a link: its connection, the services over it, and the route it rode.
#[derive(Clone)]
pub struct LinkedSession {
    pub connection: Arc<ClientConnection>,
    pub multiplexer: Arc<ServiceMultiplexer>,
    pub route: String,
}

impl LinkedSession {
    /// The daemon no longer has this session (it outlived the resume lease, or the daemon that
    /// held it ended: a restart or an update, whose new daemon refuses to resume it). Permanent
    /// for this session: only a new one continues, and a new session cures it. A refusal (a
    /// revoked device, a changed key) is not this: the relink's own dial ends on it.
    pub fn gone(&self) -> bool {
        self.connection.session_unavailable() || self.multiplexer.session_unavailable()
    }
}

/// The first dial is in flight; no session yet.
pub(super) struct Connecting;

/// A session is up and served on the local socket.
pub(super) struct Linked {
    session: LinkedSession,
    published: watch::Sender<LinkedSession>,
}

/// The daemon lost the session; why, as the session's services said it.
pub(super) struct Lost {
    session: LinkedSession,
    reason: String,
    published: watch::Sender<LinkedSession>,
}

/// A new session is being dialed for a lost one.
pub(super) struct Relinking {
    published: watch::Sender<LinkedSession>,
}

/// A client link in state `S`.
pub(super) struct Link<S> {
    state: S,
}

impl Link<Connecting> {
    pub(super) fn connecting() -> Self {
        Self { state: Connecting }
    }

    /// The first connect succeeded. Returns the receiver of every session this link links.
    pub(super) fn linked(
        self,
        session: LinkedSession,
    ) -> (Link<Linked>, watch::Receiver<LinkedSession>) {
        let (published, sessions) = watch::channel(session.clone());
        (Link { state: Linked { session, published } }, sessions)
    }
}

impl Link<Linked> {
    pub(super) fn session(&self) -> &LinkedSession {
        &self.state.session
    }

    /// The daemon lost the session.
    pub(super) fn lost(self, reason: String) -> Link<Lost> {
        let Linked { session, published } = self.state;
        Link { state: Lost { session, reason, published } }
    }
}

impl Link<Lost> {
    pub(super) fn session(&self) -> &LinkedSession {
        &self.state.session
    }

    pub(super) fn reason(&self) -> &str {
        &self.state.reason
    }

    /// Start a new session for the lost one. The lost session's connection is closed: nothing
    /// redials it any more.
    pub(super) async fn relink(self) -> Link<Relinking> {
        let Lost { session, published, .. } = self.state;
        let _ = session.connection.close().await;
        Link { state: Relinking { published } }
    }
}

impl Link<Relinking> {
    /// The new session is up; its owner sees it on the sessions channel.
    pub(super) fn linked(self, session: LinkedSession) -> Link<Linked> {
        let Relinking { published } = self.state;
        published.send_replace(session.clone());
        Link { state: Linked { session, published } }
    }
}

/// The options of a relink's dial: a new session id; the follow-up auth (an invitation was
/// spent on the first connect, which enrolled this client); the daemon key the lost session
/// proved, so a relink never reaches another daemon; and no `--upgrade` and no SSH bootstrap (the
/// host already has the binary the link ran, and a probe could reinstall over a binary a person
/// replaced on purpose). The reconnect policy is the link's own: with no bound (the default) a
/// cut of any length ends linked again; a bound the owner set still ends the link.
pub(super) fn relink_options(
    options: &ClientRuntimeOptions,
    lost: &LinkedSession,
) -> ClientRuntimeOptions {
    let mut next = options.clone();
    next.session = SessionId(*uuid::Uuid::new_v4().as_bytes());
    if matches!(next.auth, ClientAuthMode::Invitation { .. }) {
        next.auth = ClientAuthMode::Enrolled;
    }
    next.expected_daemon = Some(lost.connection.daemon_public_key());
    next.daemon_took_ik = lost.connection.daemon_takes_ik();
    next.ssh_bootstrap.upgrade = false;
    next.ssh_bootstrap.forced_command = true;
    next
}

/// A session that lived at least this long before it was lost is relinked at once.
const RELINK_STABLE: std::time::Duration = std::time::Duration::from_secs(60);
/// The first wait before a relink after a session that lived less than [`RELINK_STABLE`].
const RELINK_FIRST_BACKOFF: std::time::Duration = std::time::Duration::from_secs(1);
/// The longest wait between relinks.
const RELINK_MAX_BACKOFF: std::time::Duration = std::time::Duration::from_secs(30);

/// How long to wait before the next relink. A session that lived [`RELINK_STABLE`] relinks at
/// once (a daemon restart, a long cut: the terminal must be usable again in under a second). A
/// daemon that keeps losing new sessions (a crash loop) gets a doubling wait, so the link does
/// not open session after session on it.
pub(super) fn relink_backoff(
    lived: std::time::Duration,
    previous: std::time::Duration,
) -> std::time::Duration {
    if lived >= RELINK_STABLE {
        std::time::Duration::ZERO
    } else if previous.is_zero() {
        RELINK_FIRST_BACKOFF
    } else {
        previous.saturating_mul(2).min(RELINK_MAX_BACKOFF)
    }
}

/// How serving one session ended.
pub(super) enum Served {
    /// The owner asked the runtime to stop.
    Shutdown,
    /// The session's services stopped, with the reason they gave.
    Ended(String),
    /// The local socket's bridge stopped on its own.
    BridgeStopped(anyhow::Error),
}

/// Serve `session` on the link's local socket until the owner stops the runtime or the session's
/// services stop. The socket stays bound across sessions: a caller that connects while a relink
/// dials waits in the listen queue and is served by the next session.
pub(super) async fn serve_session(
    session: &LinkedSession,
    socket: &Arc<ClientSocketLease>,
    shutdown: &mut watch::Receiver<bool>,
) -> Served {
    let (bridge_shutdown_tx, bridge_shutdown_rx) = oneshot::channel();
    let multiplexer = session.multiplexer.clone();
    let listener = socket.clone();
    let mut bridge = tokio::spawn(async move {
        serve_mux_bridge(multiplexer, listener.listener(), bridge_shutdown_rx).await;
    });
    let mut fatal = session.multiplexer.subscribe_fatal();
    let served = tokio::select! {
        _ = wait_for_shutdown(shutdown) => Served::Shutdown,
        message = wait_for_fatal(&mut fatal) => Served::Ended(message),
        result = &mut bridge => Served::BridgeStopped(match result {
            Ok(()) => anyhow!("local remote-control bridge stopped unexpectedly"),
            Err(error) => anyhow!("local remote-control bridge failed: {error}"),
        }),
    };
    let _ = bridge_shutdown_tx.send(());
    if !bridge.is_finished() {
        let _ = bridge.await;
    }
    served
}

/// The stderr line a link writes when the daemon lost its session and it opens a new one.
pub(super) const RELINKING_LINE: &str = "remote connect: the host no longer has this session";
