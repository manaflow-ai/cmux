//! `cmux carrier serve --machine <vm_id> --socket <path> [dial flags]`: the
//! carrier dial behind a Unix socket, for callers that hand a daemon socket
//! path to the bundled CLI (uploads, a chat start's copy, moves and bring
//! back, access asks, machine update, the phone's link socket).
//!
//! Contract:
//! - The flags and environment are `dial`'s (`--deadline-ms`, `--cloud-api`
//!   or `CMUX_CLOUD_API_URL`, `--cloud-token-file` or
//!   `CMUX_CLOUD_ACCESS_TOKEN`, `--team` or `CMUX_CLOUD_TEAM`), plus
//!   `--socket`: an absolute path that fits a Unix socket address, in a
//!   directory only this user can write.
//! - The socket is claimed like a daemon's: a live socket or any other file
//!   at the path is refused, a stale socket (nothing accepts on it) is
//!   replaced, and the new one is 0600. A `<path>.lock` sibling leases the
//!   path while it serves.
//! - Once listening, stderr gets one JSON line,
//!   `{"ok":true,"socket":PATH,"route":"carrier"}`. A failure before that
//!   writes `dial`'s failure line instead and exits: 64 bad usage or a path
//!   that cannot be claimed (a live listener, a file that is not a socket),
//!   2 no API or credential, 5 no device key.
//! - After the ready line, stderr gets one JSON line per accepted
//!   connection, written before any of its bytes flow:
//!   `{"ok":true,"route":"carrier","vmk"?:"owner"|"team"}` when its dial
//!   connected (`vmk` from the grant's claim, left out when it has none), or
//!   `dial`'s failure line
//!   (`{"ok":false,"error_code":…,"error_detail"?:…,"route":"carrier"}`, with
//!   `dial`'s codes `ticket`, `relay`, `parked_timeout`, `handshake`) when it
//!   did not. Besides those, only one `bad_request` line per stdin line it
//!   could not use, and one `socket` line if the listener fails for good.
//!   No line holds the text `cloud.connect`.
//! - stdin carries JSON lines: `{"access_token":"…"}` replaces the
//!   credential for every later dial (and ticket refresh); sessions already
//!   up stay up. A connection rides the held session only while the
//!   current credential (a stdin token, else the token file re-read at each
//!   connection, else the environment's) names the person who dialed it
//!   (its JWT `sub`, else the whole credential); otherwise it dials a new
//!   one with the current credential, while connections already on the old
//!   one keep it until they end. `{"carrier_answer":{relay, slot,
//!   ticket, expires_at, grant, daemon_key?}}` (a create's or spare claim's
//!   `carrier`) is used by the next dial's first attempt instead of asking
//!   the platform (see `dial --answer-fd`), but only while the credential
//!   current when it arrived is still current: one handed over for another
//!   person is dropped and that dial asks. A later one replaces one no dial
//!   took. Blank lines are skipped; any other line is refused with one
//!   `bad_request` line and changes nothing.
//! - One session per machine ([`held`]): the first accepted connection
//!   dials it, exactly as `dial` does (a fresh grant, the required daemon
//!   key pin, its own deadline, default 180 s, from the accept), and every
//!   later connection opens its own mux control stream on it instead of
//!   dialing again, within its own deadline. A session is dialed again only
//!   once the held one is gone (the daemon no longer has it, it failed for
//!   good, the current credential names another person, or it carried no stream
//!   for two minutes). Connected, the connection carries what a local
//!   daemon socket does: `cmux.protocol/2` lines on its mux control stream.
//!   A connection that gets no stream (its dial failed, or the held session
//!   did not resume before its deadline: `relay`) is closed having written
//!   nothing; the listener keeps serving. At most [`MAX_CONNECTIONS`] are
//!   served at once; one past that is closed.
//! - Route lines go only to `<workspace state dir>/carrier/connect.log`, in
//!   `dial`'s format: stderr gets none. So do the `carrier.phases` lines:
//!   one per dial attempt, and one `phase=stream` line for each connection
//!   carried on the held session.
//! - A quiet socket, `<path>.quiet`, is claimed beside it the same way
//!   (0600, its own `.lock`) when that path fits a Unix socket address: a
//!   connection there rides the held session, and with none it reads the
//!   machine's state first and is closed having written nothing (no stderr
//!   line, one `carrier.quiet` line in the connect log) while the machine is
//!   paused, instead of dialing a carrier that would start it
//!   ([`super::serve_quiet`]). Otherwise it is served as a main-socket
//!   connection is. A quiet socket that cannot be had is skipped (one
//!   connect-log line) and serve goes on with the main one.
//! - It exits 0 when stdin ends (whoever spawned it holds the other end)
//!   or on SIGTERM or SIGINT, and 6 if accepting fails for good. Every exit
//!   after the bind removes the socket; the session is closed on the way
//!   out.
//! - In the hub ([`in_hub`]): `carrier supervise-hub` runs each session's
//!   serve as a task of its own process instead of a child, under the same
//!   contract: stdin's lines come on a channel, its stderr lines go to the
//!   supervisor's reader, SIGTERM is a stop signal, and the environment is the
//!   session's over the hub's. So the app runs one cmux process for every
//!   Cloud machine it links, not one per machine.

use crate::block_on::BlockOnErased as _;
use std::io;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::task::{Context, Poll};
use std::time::Duration;

use cmux_remote::crypto::StaticIdentity;
use cmux_remote::unix_socket::OwnedUnixListener;
use tokio::io::{AsyncBufReadExt as _, AsyncRead, AsyncReadExt as _, AsyncWrite, ReadBuf};
use tokio::net::UnixStream;
use tokio::signal::unix::{Signal, SignalKind, signal};
use tokio::sync::{OwnedSemaphorePermit, Semaphore, mpsc, watch};
use tokio::task::JoinSet;
use tokio::time::Instant;
use zeroize::Zeroizing;

use super::answer::{CarrierSource, HttpSource, Prefetched};
use super::contract::{
    self, BAD_REQUEST, MAX_STDIN_LINE, PhaseTimes, PhasesOf, SOCKET, SOCKET_EXIT, StdinLine,
};
use super::held::{self, Slot};
use super::serve_machine::Env;
use super::serve_quiet::{self, Asleep, Look};
use super::{STDIO_SHUTDOWN_TIMEOUT, ServeArgs, client, reply, route_log};

/// Connections served at once.
pub(super) const MAX_CONNECTIONS: usize = 64;
/// How long open sessions get to close once the listener stops.
const DRAIN_TIMEOUT: Duration = Duration::from_secs(2);
const USAGE: &str = "usage: cmux carrier serve --machine vm_… --socket /absolute/path [--deadline-ms N] [--cloud-api URL] [--cloud-token-file PATH] [--team team_…] [--wg-hub PATH]";

/// Where serve's stderr lines go: the process's stderr, or in the hub the
/// supervisor's reader. Each is one whole line, its newline included.
pub(super) type Reply = Arc<dyn Fn(&str) + Send + Sync>;

/// One serve the hub runs in-process ([`in_hub`]): what a child would get as
/// its argv, environment, stdin, SIGTERM and stderr.
pub(super) struct ServeIo {
    /// The child's argv: `carrier serve --machine … --socket …`.
    pub args: Vec<String>,
    /// The session's environment, over the hub's.
    pub env: Env,
    /// stdin's lines, without their newline; its end is stdin's.
    pub lines: mpsc::UnboundedReceiver<String>,
    /// True (or its sender gone) is SIGTERM.
    pub stopped: watch::Receiver<bool>,
    pub out: Reply,
}

/// What every connection shares.
struct Shared {
    /// stderr.
    out: Reply,
    /// The machine's one session.
    session: Slot,
    machine: String,
    deadline: Duration,
    source: Arc<dyn CarrierSource>,
    /// The same source, for stdin's credential lines.
    http: Arc<HttpSource>,
    identity: StaticIdentity,
    /// stdin's last `carrier_answer`, for the next dial's first attempt,
    /// bound to the credential current when it arrived.
    prefetched: Arc<Prefetched>,
    /// The connect log: route and phases lines.
    log: Arc<dyn Fn(String) + Send + Sync>,
    /// The ssh backup carrier's pieces, for every dial.
    ssh: Arc<super::ssh::SshSetup>,
    /// Whether the machine was last read asleep, for quiet connections.
    asleep: Asleep,
}

/// `cmux carrier serve …`: the exit code.
pub(super) fn run(args: &[String]) -> i32 {
    let Some(ServeArgs { dial, socket }) = super::parse_serve(args) else {
        return super::usage(USAGE);
    };
    let (dial, source, identity) = match super::prepare(dial) {
        Ok(prepared) => prepared,
        Err(code) => return code,
    };
    let runtime = match super::runtime() {
        Ok(runtime) => runtime,
        Err(code) => return code,
    };
    let connect_log = route_log::default_path();
    let who: held::IdentityNow = {
        let source = source.clone();
        Arc::new(move || source.identity())
    };
    let ssh = Arc::new(super::ssh::SshSetup::from_env(dial.wg_hub.clone()));
    let shared = Arc::new(Shared {
        out: Arc::new(reply),
        ssh,
        asleep: Asleep::new(serve_quiet::recheck_time()),
        session: Slot::new(idle_time(), who.clone()),
        machine: dial.machine,
        deadline: dial.deadline,
        source: source.clone(),
        http: source,
        identity,
        prefetched: Arc::new(Prefetched::for_identity(who)),
        log: Arc::new(move |line| {
            if let Some(path) = &connect_log {
                route_log::append(path, &line);
            }
        }),
    });
    let code = runtime.block_on_erased(async move {
        // The handlers are in place before the bind, so a SIGTERM or SIGINT
        // that comes once the socket exists always takes the path that
        // removes it.
        let terminate = signal(SignalKind::terminate()).ok();
        let interrupt = signal(SignalKind::interrupt()).ok();
        let ended = ended(shared.clone(), terminate, interrupt);
        serve(socket, shared, ended).await
    });
    runtime.shutdown_timeout(STDIO_SHUTDOWN_TIMEOUT);
    code
}

/// `carrier serve` as a task of the hub's process: [`run`] with `io`'s argv,
/// environment, stdin, stop signal and stderr in place of the process's.
/// The exit code, as [`run`]'s.
pub(super) async fn in_hub(io: ServeIo) -> i32 {
    let ServeIo { args, env, lines, stopped, out } = io;
    let vars = move |key: &str| env.get(key).cloned().or_else(|| std::env::var(key).ok());
    let parsed = match args.split_first() {
        Some((carrier, rest)) if carrier == "carrier" => super::parse_serve(rest),
        _ => None,
    };
    let Some(ServeArgs { dial, socket }) = parsed else {
        return super::usage_to(&*out, USAGE);
    };
    let (dial, source) = match super::prepare_source(dial, &vars, &*out) {
        Ok(prepared) => prepared,
        Err(code) => return code,
    };
    let identity = match hub_identity(&out).await {
        Ok(identity) => identity,
        Err(code) => return code,
    };
    let root = super::state_root::state_root_in(&vars);
    let connect_log = route_log::path_in(root);
    let who: held::IdentityNow = {
        let source = source.clone();
        Arc::new(move || source.identity())
    };
    let ssh = Arc::new(super::ssh::SshSetup::from_vars(dial.wg_hub.clone(), &vars));
    let shared = Arc::new(Shared {
        out,
        ssh,
        asleep: Asleep::new(serve_quiet::recheck_time_in(&vars)),
        session: Slot::new(idle_time_in(&vars), who.clone()),
        machine: dial.machine,
        deadline: dial.deadline,
        source: source.clone(),
        http: source,
        identity,
        prefetched: Arc::new(Prefetched::for_identity(who)),
        log: Arc::new(move |line| {
            if let Some(path) = &connect_log {
                route_log::append(path, &line);
            }
        }),
    });
    let ended = ended_in(shared.clone(), lines, stopped);
    serve(socket, shared, ended).await
}

/// The device key a serve in the hub dials with, read off the runtime's
/// threads (a Keychain or file read). On a Mac it is the one lasting key
/// every serve child would read, so the hub's process reads it once (a failed
/// read is not kept: the next serve reads again); elsewhere each serve makes
/// its own, as each child did.
async fn hub_identity(out: &Reply) -> Result<StaticIdentity, i32> {
    static KEY: tokio::sync::OnceCell<StaticIdentity> = tokio::sync::OnceCell::const_new();
    let read = || {
        let load = out.clone();
        async move {
            let read = tokio::task::spawn_blocking(move || super::device_identity_or(&*load));
            read.await.unwrap_or_else(|_| {
                let failure = contract::Failure::fatal(contract::Step::Handshake, "no device key");
                Err(super::fail_to(&**out, &failure))
            })
        }
    };
    if cfg!(target_os = "macos") { KEY.get_or_try_init(read).await.cloned() } else { read().await }
}

/// Serves `socket` until `ended` (stdin's end or a signal) or the listener
/// fails for good; the exit code.
async fn serve(socket: PathBuf, shared: Arc<Shared>, ended: impl Future<Output = ()>) -> i32 {
    let listener = match OwnedUnixListener::bind(socket.clone()).await {
        Ok(listener) => listener,
        Err(error) => return super::usage_to(&*shared.out, &error.to_string()),
    };
    let mut quiet = bind_quiet(&socket, &shared).await;
    (shared.out)(&contract::serving_line(&socket.to_string_lossy()));
    let (stop, stopped) = watch::channel(false);
    let permits = Arc::new(Semaphore::new(MAX_CONNECTIONS));
    let mut tasks = JoinSet::new();
    let mut backoff = cmux_remote::unix_socket::accept_backoff();
    let mut quiet_backoff = cmux_remote::unix_socket::accept_backoff();
    tokio::pin!(ended);
    let code = loop {
        tokio::select! {
            () = &mut ended => break 0,
            Some(_) = tasks.join_next(), if !tasks.is_empty() => {}
            accepted = listener.listener().accept() => match accepted {
                Ok((stream, _)) => {
                    backoff.reset();
                    // The deadline runs from the accept, not from when the
                    // task first runs.
                    let deadline = Instant::now() + shared.deadline;
                    // One past the cap is closed at once.
                    if let Ok(permit) = permits.clone().try_acquire_owned() {
                        let task = connection(stream, deadline, shared.clone(), stopped.clone(), permit, false);
                        tasks.spawn(task);
                    }
                }
                Err(error) => match cmux_tui_core::backoff::accept_retry_delay(&mut backoff, &error) {
                    Some(delay) => tokio::time::sleep(delay).await,
                    None => {
                        (shared.out)(&contract::failure_line(SOCKET, Some(&error.to_string())));
                        break SOCKET_EXIT;
                    }
                },
            },
            accepted = accept_on(quiet.as_ref()) => match accepted {
                Ok(stream) => {
                    quiet_backoff.reset();
                    let deadline = Instant::now() + shared.deadline;
                    if let Ok(permit) = permits.clone().try_acquire_owned() {
                        let task = connection(stream, deadline, shared.clone(), stopped.clone(), permit, true);
                        tasks.spawn(task);
                    }
                }
                // The quiet socket failing for good ends it alone: the main
                // socket keeps serving.
                Err(error) => match cmux_tui_core::backoff::accept_retry_delay(&mut quiet_backoff, &error) {
                    Some(delay) => tokio::time::sleep(delay).await,
                    None => {
                        if let Some(gone) = quiet.take() {
                            let _ = gone.cleanup().unlink();
                        }
                        (shared.log)(serve_quiet::skipped_line(&shared.machine, "accept"));
                    }
                },
            },
        }
    };
    if let Some(quiet) = &quiet {
        let _ = quiet.cleanup().unlink();
    }
    let _ = listener.cleanup().unlink();
    let _ = stop.send(true);
    let _ =
        tokio::time::timeout(DRAIN_TIMEOUT, async { while tasks.join_next().await.is_some() {} })
            .await;
    tasks.abort_all();
    let _ = tokio::time::timeout(DRAIN_TIMEOUT, shared.session.close()).await;
    code
}

/// The quiet socket beside `socket`, claimed as the main one is; `None`
/// (with one connect-log line) when its path does not fit or it cannot be
/// claimed.
async fn bind_quiet(socket: &Path, shared: &Shared) -> Option<OwnedUnixListener> {
    let Some(path) = serve_quiet::quiet_path(socket) else {
        (shared.log)(serve_quiet::skipped_line(&shared.machine, "too_long"));
        return None;
    };
    match OwnedUnixListener::bind(path).await {
        Ok(listener) => Some(listener),
        Err(_) => {
            (shared.log)(serve_quiet::skipped_line(&shared.machine, "claim"));
            None
        }
    }
}

/// The next connection on the quiet socket; never, without one.
async fn accept_on(listener: Option<&OwnedUnixListener>) -> io::Result<UnixStream> {
    match listener {
        Some(listener) => listener.listener().accept().await.map(|(stream, _)| stream),
        None => std::future::pending().await,
    }
}

/// How long a session with no stream stays open: [`held::DEFAULT_IDLE`],
/// or `CMUX_CARRIER_SERVE_IDLE_MS` (1 to 3 600 000) when set.
fn idle_time() -> Duration {
    idle_time_in(&super::process_var)
}

/// [`idle_time`], read from `vars`.
fn idle_time_in(vars: super::Vars<'_>) -> Duration {
    vars("CMUX_CARRIER_SERVE_IDLE_MS")
        .and_then(|text| text.trim().parse::<u64>().ok())
        .filter(|ms| (1..=3_600_000).contains(ms))
        .map_or(held::DEFAULT_IDLE, Duration::from_millis)
}

/// Ends when stdin ends or fails, or on SIGTERM or SIGINT. Until then each
/// stdin line is read as a credential or a carrier answer for later dials.
async fn ended(shared: Arc<Shared>, terminate: Option<Signal>, interrupt: Option<Signal>) {
    async fn on(signal: Option<Signal>) {
        match signal {
            Some(mut signal) => {
                signal.recv().await;
            }
            None => std::future::pending().await,
        }
    }
    tokio::select! {
        () = read_stdin(&shared) => {}
        () = on(terminate) => {}
        () = on(interrupt) => {}
    }
}

/// [`ended`] in the hub: when `lines` ends, or `stopped` turns true (or its
/// sender is gone). Until then each line is applied as [`read_stdin`]
/// applies stdin's.
async fn ended_in(
    shared: Arc<Shared>,
    mut lines: mpsc::UnboundedReceiver<String>,
    mut stopped: watch::Receiver<bool>,
) {
    let read = async {
        while let Some(line) = lines.recv().await {
            let line = Zeroizing::new(line);
            if line.len() > MAX_STDIN_LINE {
                (shared.out)(&contract::failure_line(
                    BAD_REQUEST,
                    Some("a stdin line is too long"),
                ));
                continue;
            }
            apply(&shared, line.as_bytes());
        }
    };
    tokio::select! {
        () = read => {}
        _ = stopped.wait_for(|stopped| *stopped) => {}
    }
}

/// Applies stdin's lines until it ends or fails: `{"access_token":"…"}`
/// replaces the credential of later dials (sessions already up keep
/// theirs); `{"carrier_answer":{…}}` is the next connection's first attempt
/// (in place of an earlier one no connection took); anything else gets one
/// `bad_request` line on stderr. A line past [`MAX_STDIN_LINE`] bytes is
/// skipped to its end and refused.
async fn read_stdin(shared: &Shared) {
    let mut stdin = tokio::io::BufReader::new(tokio::io::stdin());
    let mut line = Zeroizing::new(Vec::new());
    loop {
        line.clear();
        let limit = u64::try_from(MAX_STDIN_LINE).unwrap_or(u64::MAX).saturating_add(1);
        match (&mut stdin).take(limit).read_until(b'\n', &mut line).await {
            Ok(0) | Err(_) => return,
            Ok(_) => {}
        }
        let complete = line.last() == Some(&b'\n');
        if !complete && line.len() > MAX_STDIN_LINE {
            // The rest of an overlong line, up to its newline or the end.
            let ended = loop {
                line.clear();
                match (&mut stdin).take(limit).read_until(b'\n', &mut line).await {
                    Ok(0) | Err(_) => break true,
                    Ok(_) if line.last() == Some(&b'\n') => break false,
                    Ok(_) => {}
                }
            };
            (shared.out)(&contract::failure_line(BAD_REQUEST, Some("a stdin line is too long")));
            if ended {
                return;
            }
            continue;
        }
        let text = line.strip_suffix(b"\n").unwrap_or(&line[..]);
        apply(shared, text);
    }
}

/// One stdin line, its newline stripped: a credential, a carrier answer, or
/// one `bad_request` line.
fn apply(shared: &Shared, text: &[u8]) {
    match contract::stdin_line(text) {
        StdinLine::Blank => {}
        // The held session checks the new credential's identity at the
        // next connection ([`held`]).
        StdinLine::Token(token) => shared.http.replace_credential(token),
        StdinLine::Answer(answer) => shared.prefetched.put(*answer),
        StdinLine::Invalid(why) => (shared.out)(&contract::failure_line(BAD_REQUEST, Some(why))),
    }
}

/// One accepted connection: a mux control stream on the machine's session
/// (dialed first if none is held), then its bytes bridged to that stream
/// until either side ends or serve stops. A connection that got its stream
/// writes its ok line on stderr first; one that did not writes its failure
/// line and drops the stream, so the caller reads end of stream.
async fn connection(
    stream: UnixStream,
    deadline: Instant,
    shared: Arc<Shared>,
    mut stopped: watch::Receiver<bool>,
    _permit: OwnedSemaphorePermit,
    quiet: bool,
) {
    let accepted = Instant::now();
    let plan = client::DialPlan {
        machine: shared.machine.clone(),
        source: shared.source.clone(),
        identity: shared.identity.clone(),
        deadline,
        prefetched: shared.prefetched.clone(),
        log: shared.log.clone(),
        phases: shared.log.clone(),
        fresh_sessions: Default::default(),
        progress: None,
        ssh: shared.ssh.clone(),
        ssh_refusal: super::ssh::SshRefusal::default(),
        drill: false,
    };
    let plan = &plan;
    // A quiet connection's dial, when no session is held, first asks
    // whether the machine sleeps; its word on a refusal lands here.
    let hushed = std::sync::Mutex::new(None);
    let (hushed_ref, shared_ref) = (&hushed, &*shared);
    let dial = move || async move {
        if quiet && let Some(refusal) = quiet_look(shared_ref).await {
            *hushed_ref.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(refusal);
            return Err(contract::Failure::fatal(contract::Step::Ticket, "the machine is asleep"));
        }
        client::dial(plan).await
    };
    let outcome = tokio::select! {
        outcome = shared.session.stream(deadline, dial) => outcome,
        _ = stopped.wait_for(|stopped| *stopped) => return,
    };
    let refusal = hushed.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take();
    if outcome.is_err()
        && let Some((seen, cached)) = refusal
    {
        // Closed having written nothing: no stderr line, no dial.
        (shared.log)(serve_quiet::refusal_line(&shared.machine, seen, cached, accepted.elapsed()));
        return;
    }
    let held::Stream { mux, vmk, lease, dialed, opened } = match outcome {
        Ok(stream) => {
            shared.asleep.clear();
            stream
        }
        Err(held::Refused { failure, dialed, opened }) => {
            if !dialed {
                // No dial attempt logged this one: the held session's. Its
                // mux time is the stream open alone; `ms` runs from accept.
                let elapsed = accepted.elapsed();
                let times = PhaseTimes { mux: opened, ..PhaseTimes::default() };
                (shared.log)(contract::phases_line(
                    &shared.machine,
                    PhasesOf::Stream,
                    Some(failure.step),
                    times,
                    elapsed,
                    None,
                ));
            }
            (shared.out)(&contract::failure_line(failure.step.error_code(), Some(&failure.detail)));
            return;
        }
    };
    if !dialed {
        // The dial's own attempts wrote theirs; a stream on the held
        // session writes one line of its own.
        let elapsed = accepted.elapsed();
        let times = PhaseTimes { mux: opened, ..PhaseTimes::default() };
        (shared.log)(contract::phases_line(
            &shared.machine,
            PhasesOf::Stream,
            None,
            times,
            elapsed,
            None,
        ));
    }
    (shared.out)(&contract::served_line(vmk));
    let (reader, writer) = stream.into_split();
    let bytes = Arc::new(ByteCounts::default());
    let reader = CountingReader::new(reader, bytes.clone());
    let writer = CountingWriter::new(writer, bytes.clone());
    tokio::select! {
        _ = mux.bridge(reader, writer) => {}
        _ = stopped.wait_for(|stopped| *stopped) => {}
    }
    (shared.log)(contract::bytes_line(
        &shared.machine,
        bytes.sent.load(Ordering::Relaxed),
        bytes.received.load(Ordering::Relaxed),
    ));
    lease.end().await;
}

/// Counts one connection's payload at the local Unix-socket boundary.  The
/// counter is shared by the reader and writer because the bridge owns both
/// directions and can finish either one first.
#[derive(Default)]
struct ByteCounts {
    sent: AtomicU64,
    received: AtomicU64,
}

struct CountingReader<R> {
    inner: R,
    bytes: Arc<ByteCounts>,
}

impl<R> CountingReader<R> {
    fn new(inner: R, bytes: Arc<ByteCounts>) -> Self {
        Self { inner, bytes }
    }
}

impl<R: AsyncRead + Unpin> AsyncRead for CountingReader<R> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buffer: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let before = buffer.filled().len();
        let result = Pin::new(&mut self.inner).poll_read(cx, buffer);
        if let Poll::Ready(Ok(())) = result {
            let read = buffer.filled().len().saturating_sub(before);
            self.bytes.sent.fetch_add(read as u64, Ordering::Relaxed);
        }
        result
    }
}

struct CountingWriter<W> {
    inner: W,
    bytes: Arc<ByteCounts>,
}

impl<W> CountingWriter<W> {
    fn new(inner: W, bytes: Arc<ByteCounts>) -> Self {
        Self { inner, bytes }
    }
}

impl<W: AsyncWrite + Unpin> AsyncWrite for CountingWriter<W> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buffer: &[u8],
    ) -> Poll<io::Result<usize>> {
        let result = Pin::new(&mut self.inner).poll_write(cx, buffer);
        if let Poll::Ready(Ok(written)) = result {
            self.bytes.received.fetch_add(written as u64, Ordering::Relaxed);
        }
        result
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

/// A quiet connection with no session to ride: `Some((seen, cached))` when
/// it is closed instead of dialing (the machine sleeps, or its state could
/// not be read), `None` when it dials. Runs under the slot's lock (it is
/// the slot's dial), so quiet connections that arrive together share one
/// read.
async fn quiet_look(shared: &Shared) -> Option<(serve_quiet::Seen, bool)> {
    if let Look::Cached(seen) = shared.asleep.look(Instant::now()) {
        return Some((seen, true));
    }
    let status = shared.source.machine_status(&shared.machine).await;
    let status = status.as_deref().map_err(|_| ());
    shared.asleep.saw(Instant::now(), status).map(|seen| (seen, false))
}
