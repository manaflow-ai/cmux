//! The client side of the daemon: connect to the running daemon, or start one (the managed unit,
//! the login session, a detached child) and connect once it serves. `daemon.rs` keeps the
//! detached spawn itself (`spawn_detached`) and the daemon's own `run`.

use super::*;

/// Connect to the daemon, starting one if needed.
pub async fn connect(autostart: bool) -> Result<Arc<Client>> {
    let home = home();
    let path = socket_path();
    connect_with_systemctl("systemctl", &home, &path, autostart, || Client::connect(&path)).await
}

/// Connect a trigger client without forwarding ambient session caller
/// credentials into the daemon connection.
pub async fn connect_without_caller(autostart: bool) -> Result<Arc<Client>> {
    let home = home();
    let path = socket_path();
    connect_with_systemctl("systemctl", &home, &path, autostart, || {
        Client::connect_without_caller(&path)
    })
    .await
}

/// A connected socket to the daemon, starting one if needed, for a client
/// that speaks the wire protocol itself (`acpmux stdio`).
pub async fn connect_stream() -> Result<crate::local_stream::Stream> {
    let home = home();
    let path = socket_path();
    connect_with_systemctl("systemctl", &home, &path, true, || async {
        Ok(crate::local_stream::connect(&path).await?)
    })
    .await
}

/// While the owner record of `home` names a live daemon other than this process (it wrote the
/// record right after taking the lock, before it binds: `supervision::start`), dial it again
/// until it answers, at most [`START_BUDGET`]. `None` at once when no live owner is recorded (a
/// crash left only its record: the caller starts the next one), when the owner dies meanwhile,
/// or at the budget.
pub(super) async fn connect_when_ready<T, F, Fut>(home: &std::path::Path, connect: &F) -> Option<T>
where
    F: Fn() -> Fut,
    Fut: std::future::Future<Output = Result<T>>,
{
    let starting = || {
        supervision::owner(home).is_some_and(|owner| {
            !owner.is_current() && owner.liveness() == cmux_supervise_core::Liveness::Alive
        })
    };
    // A keeper holds the socket and no daemon holds the lock: the dial below would sit in the
    // keeper backlog for the whole budget (8 s per restart, RFD 0082 path 8); the start follows.
    if !starting() || keeper_without_daemon(home) {
        return None;
    }
    // timeout: a daemon that holds the home and never binds is a hung start; the caller's own
    // start path follows, as before this wait.
    let deadline = tokio::time::Instant::now() + START_BUDGET;
    while tokio::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(20)).await;
        let left = deadline.saturating_duration_since(tokio::time::Instant::now());
        if let Ok(Ok(value)) = tokio::time::timeout(left.max(HANDOVER_RETRY), connect()).await {
            return Some(value);
        }
        if !starting() {
            return None;
        }
    }
    None
}

pub(super) async fn connect_with_systemctl<S, T, F, Fut>(
    systemctl: S,
    current_home: &std::path::Path,
    path: &std::path::Path,
    autostart: bool,
    connect: F,
) -> Result<T>
where
    S: AsRef<std::ffi::OsStr> + Clone,
    F: Fn() -> Fut,
    Fut: std::future::Future<Output = Result<T>>,
{
    // Bounded: a holder whose accept loop stopped leaves the dial queued with no answer forever
    // (`daemon/hung_holder.rs`); past it the command waits on, and may replace, that holder.
    let dialed = tokio::time::Instant::now();
    // A keeper holds the stopped daemon's socket and no daemon holds the home (a restart between
    // the old daemon's exit and the next one's start, `daemon/listener_keeper.rs`): a dial would
    // only queue in the keeper's backlog until the bound, so the next daemon starts at once.
    let first = if keeper_without_daemon(current_home) {
        None
    } else {
        Some(tokio::time::timeout(DIAL_BOUND, connect()).await)
    };
    if let Some(Ok(Ok(value))) = first {
        return Ok(value);
    }
    // The dial queued the whole bound against a holder that served before: that time counts as
    // unanswered in `wait_on_holder`, and the holder is not a start in progress to wait for.
    let hung_since =
        (matches!(first, Some(Err(_))) && serving_holder(current_home)).then_some(dialed);
    // A daemon that holds the home and is not serving yet (a restart or an update mid-dial):
    // wait for it to answer instead of failing or starting a second one (F10).
    if hung_since.is_none()
        && let Some(value) = connect_when_ready(current_home, &connect).await
    {
        return Ok(value);
    }
    if !autostart {
        // A managed unit mid-restart (a self-update swap) has no lock holder for a moment: wait
        // for its next daemon instead of failing in that gap.
        if hung_since.is_none()
            && let Some(value) =
                managed_unit_restart_wait(systemctl, current_home, path, &connect).await
        {
            return Ok(value);
        }
        return Err(anyhow!("no acpmux daemon at {} (run `acpmux daemon`)", path.display()));
    }
    // Starting the managed unit can recreate a removed home, just like a detached start.
    if !EXPLICIT_START.load(std::sync::atomic::Ordering::Relaxed) {
        check_autostart(current_home, path)?;
    }
    if let Some(value) = managed_unit_connect_with(systemctl, current_home, path, &connect).await? {
        return Ok(value);
    }
    start_and_connect(current_home, path, connect, hung_since).await
}

/// One dial of the daemon (connect and its hello), which has no limit of its own: the serving
/// stall bound, so a busy daemon at high load still answers inside it.
// timeout: hazard is a dial queued on a socket nobody accepts from; fallback is the holder wait.
#[cfg(unix)]
pub(super) const DIAL_BOUND: Duration = hung_holder::SERVING_STALL;
#[cfg(not(unix))]
pub(super) const DIAL_BOUND: Duration = Duration::from_secs(15);

/// One probe dial against a lock holder that may be hung.
#[cfg(unix)]
const HANDOVER_PROBE_BOUND: Duration = hung_holder::PROBE_BOUND;
#[cfg(not(unix))]
const HANDOVER_PROBE_BOUND: Duration = DIAL_BOUND;

/// How often a command tries again while another daemon holds the lock.
pub(super) const HANDOVER_RETRY: Duration = Duration::from_millis(250);

#[derive(Clone, Copy)]
struct ConnectTiming {
    dial_bound: Duration,
    probe_bound: Duration,
    retry_delay: Duration,
}

impl ConnectTiming {
    const DEFAULT: Self = Self {
        dial_bound: DIAL_BOUND,
        probe_bound: HANDOVER_PROBE_BOUND,
        retry_delay: HANDOVER_RETRY,
    };
}

/// Starts a daemon and connects. When the started daemon found the lock taken (its readiness
/// line says `lockHeld`), another daemon is stopping or starting: the command connects once that
/// one serves, or starts the next daemon once it has exited.
pub(super) async fn start_and_connect<T, F, Fut>(
    current_home: &std::path::Path,
    path: &std::path::Path,
    connect: F,
    hung_since: Option<tokio::time::Instant>,
) -> Result<T>
where
    F: Fn() -> Fut,
    Fut: std::future::Future<Output = Result<T>>,
{
    if !EXPLICIT_START.load(std::sync::atomic::Ordering::Relaxed) {
        check_autostart(current_home, path)?;
    }
    exe_path::check_start()?;
    // A config.json the daemon would refuse (a network listen without its opt-in, WireGuard
    // without its settings): a daemon placed as a launchd job has no readiness line to say so.
    // Say it here.
    if let Some(why) = saved_start_refusal().await {
        return Err(anyhow!(why));
    }
    // The lock's holder serves this home at another socket: a start would wait out its own
    // handover for it (`handover::wait`), and no wait makes it serve this one.
    if let Some(other) = holder_elsewhere_in(current_home, path).await {
        return Err(serves_elsewhere_in(current_home, path, &other));
    }
    start_and_connect_loop(
        current_home,
        path,
        connect,
        start_daemon,
        hung_since,
        ConnectTiming::DEFAULT,
    )
    .await
}

async fn start_and_connect_loop<T, F, Fut, S, StartFut>(
    current_home: &std::path::Path,
    path: &std::path::Path,
    connect: F,
    mut start: S,
    #[cfg_attr(not(unix), allow(unused_variables, unused_mut))] mut hung_since: Option<
        tokio::time::Instant,
    >,
    timing: ConnectTiming,
) -> Result<T>
where
    F: Fn() -> Fut,
    Fut: std::future::Future<Output = Result<T>>,
    S: FnMut() -> StartFut,
    StartFut: std::future::Future<Output = Result<String>>,
{
    loop {
        // A live holder: this command never starts one more `daemon run` behind it (13 queued on
        // one Mac, 2026-11-27); it waits for that one, replacing it once it is proven hung.
        #[cfg(unix)]
        if let Some(c) = wait_on_holder_in(current_home, path, &connect, hung_since.take()).await? {
            return Ok(c);
        }
        let ready = start().await?;
        let held = lock_held(&ready);
        let post_start_bound = if held { timing.probe_bound } else { timing.dial_bound };
        // timeout: hazard is a newly started daemon or racing lock holder whose accept loop is
        // wedged; fallback is `not_ready` (no lock held) or the lock-holder wait loop.
        #[cfg(unix)]
        let dialed = tokio::time::Instant::now();
        let error = match tokio::time::timeout(post_start_bound, connect()).await {
            Ok(Ok(c)) => return Ok(c),
            Ok(Err(e)) => e,
            Err(_) => {
                #[cfg(unix)]
                if held && serving_holder(current_home) {
                    hung_since.get_or_insert(dialed);
                }
                anyhow!(
                    "timed out after {post_start_bound:?} waiting for {} to answer",
                    path.display()
                )
            }
        };
        if !held {
            return Err(not_ready(path, &ready, &error));
        }
        // Another start already waits for the holder and replaces it if it hung
        // (`daemon/hung_holder.rs`): wait with it rather than start one more every retry.
        #[cfg(unix)]
        if hung_holder::says_waiter_stands(&ready) {
            // Bounded: the standing waiter may never replace a holder it may not (cmux16,
            // 2026-11-29: refused 14,196 times); past the budget the command says so.
            let budget = hung_holder::Bounds::current().starting;
            let began = tokio::time::Instant::now();
            while hung_holder::waiter_stands(current_home) {
                let waited = began.elapsed();
                let bound = crate::client_deadline::bound();
                if waited >= budget
                    || (crate::client_deadline::armed().is_some() && waited >= bound)
                {
                    return Err(crate::client_deadline::not_answering(
                        &format!("a dial of {} while another start waits on it", path.display()),
                        waited,
                        lock::live_holder_pid(&current_home.join("daemon.lock")),
                    ));
                }
                tokio::time::sleep(timing.retry_delay).await;
                // Bounded: the holder may be the hung one, whose queue nobody accepts from.
                if let Ok(Ok(c)) = tokio::time::timeout(timing.probe_bound, connect()).await {
                    return Ok(c);
                }
            }
            continue;
        }
        // The lock's holder serves this home at another socket: no wait makes it serve this one.
        if let Some(other) = holder_elsewhere_in(current_home, path).await {
            return Err(serves_elsewhere_in(current_home, path, &other));
        }
        tokio::time::sleep(timing.retry_delay).await;
        // timeout: hazard is a lock holder whose accept loop is wedged; fallback is looping back
        // to `wait_on_holder_in` so the stall bound and client deadline apply.
        #[cfg(unix)]
        let dialed = tokio::time::Instant::now();
        match tokio::time::timeout(timing.probe_bound, connect()).await {
            Ok(Ok(c)) => return Ok(c),
            Ok(Err(_)) => {}
            Err(_) =>
            {
                #[cfg(unix)]
                if serving_holder(current_home) {
                    hung_since.get_or_insert(dialed);
                }
            }
        }
    }
}

/// Whether a listener keeper holds `home`'s socket while no daemon holds its lock.
#[cfg(unix)]
fn keeper_without_daemon(home: &std::path::Path) -> bool {
    listener_keeper::holds(home) && lock::live_holder_pid(&home.join("daemon.lock")).is_none()
}
#[cfg(not(unix))]
fn keeper_without_daemon(_home: &std::path::Path) -> bool {
    false
}

/// Whether the home's lock holder is a daemon that served (its beat says so): a dial that timed
/// out against it is a hung or busy daemon, not a start in progress.
#[cfg(unix)]
fn serving_holder(home: &std::path::Path) -> bool {
    lock::live_holder_pid(&home.join("daemon.lock")).is_some_and(|pid| {
        matches!(hung_holder::beat_of(home, pid), Some((hung_holder::Phase::Serving, _)))
    })
}
#[cfg(not(unix))]
fn serving_holder(_home: &std::path::Path) -> bool {
    false
}

/// While a live daemon holds this home's lock, waits for it to answer (each dial bounded: the
/// holder may be the hung one, whose queue nobody accepts from) instead of starting another.
/// Past the stall rule (`hung_holder::stalled`) the one standing waiter of the home replaces it
/// (`hung_holder::replace`); a command finding another waiter standing keeps waiting for it.
/// `Ok(None)`: no live holder now (none, or it was replaced): the caller may start one.
#[cfg(unix)]
pub(super) async fn wait_on_holder_in<T, F, Fut>(
    current_home: &std::path::Path,
    path: &std::path::Path,
    connect: &F,
    mut hung_since: Option<tokio::time::Instant>,
) -> Result<Option<T>>
where
    F: Fn() -> Fut,
    Fut: std::future::Future<Output = Result<T>>,
{
    let home = current_home.to_path_buf();
    let lock = home.join("daemon.lock");
    let bounds = hung_holder::Bounds::current();
    // timeout: hazard is a holder that keeps beating and never answers; fallback is the error,
    // with the daemon left running (it is not proven hung).
    let budget = bounds.starting + hung_holder::TERM_WAIT * 2 + bounds.probe * 4;
    let began = tokio::time::Instant::now();
    let mut watched: Option<(u32, tokio::time::Instant)> = None;
    let mut said = began;
    loop {
        let Some(pid) = lock::live_holder_pid(&lock) else { return Ok(None) };
        if let Ok(Ok(c)) = tokio::time::timeout(bounds.probe, connect()).await {
            return Ok(Some(c));
        }
        let now = tokio::time::Instant::now();
        let since = match watched {
            Some((p, since)) if p == pid => since,
            _ => {
                // The first holder seen is the one the caller's own dial queued against: its
                // unanswered time began at that dial, so the stall bound is counted once.
                let since = hung_since.take().unwrap_or(now);
                watched = Some((pid, since));
                since
            }
        };
        let unanswered = now - since;
        // A one-shot call (`acpmux ls`) never waits out a holder that does not answer, nor
        // stands as the waiter that replaces it: the bound, then the error naming it
        // (`client_deadline.rs`). 515 of them queued behind one on cmux16.
        if crate::client_deadline::armed().is_some() {
            let bound = crate::client_deadline::bound();
            if unanswered >= bound {
                return Err(crate::client_deadline::not_answering(
                    &format!("a dial of {}", path.display()),
                    unanswered,
                    Some(pid),
                ));
            }
            tokio::time::sleep(HANDOVER_RETRY).await;
            continue;
        }
        // Only a start the person asked for (`acpmux daemon start`) replaces a stalled holder
        // from here. Any other command that dials a daemon (a `bg output` poll, `gh-read`,
        // `new`) waits for it and then fails naming it: a stalled holder is most often a busy
        // daemon on a loaded host, not a dead one, and replacing it ends every chat it serves.
        // 2026-12-06 a `gh-read` and 2026-12-13 an `acpmux bg output` poll loop SIGTERMed the
        // serving daemon this way. The daemon's own starts (`daemon run`: `take_over.rs`,
        // `lock_wait.rs`, `handover.rs`) and `daemon restart` (`cli/shutdown.rs`) still replace
        // a hung holder.
        if may_replace_holder()
            && hung_holder::stalled(unanswered, hung_holder::beat_of(&home, pid), bounds)
        {
            match hung_holder::stand(&home) {
                Ok(_standing) => {
                    let why =
                        format!("daemon {pid} answered no dial for {}s", unanswered.as_secs());
                    match hung_holder::replace(&home, &why).await {
                        Ok(_) => {
                            watched = None;
                            continue;
                        }
                        Err(refusal) => {
                            tracing::warn!(pid, "not replacing the lock holder: {refusal}");
                            watched = Some((pid, tokio::time::Instant::now()));
                        }
                    }
                }
                // Another start stands as the waiter and replaces it: wait with it.
                Err(_waiter) => {}
            }
        }
        if now - began >= budget {
            return Err(anyhow!(
                "daemon {pid} holds {} and has not answered {} for {}s; `acpmux daemon restart` \
                 replaces it",
                lock.display(),
                path.display(),
                (now - began).as_secs()
            ));
        }
        if now - said >= hung_holder::WAITER_SAYS_EVERY {
            said = now;
            tracing::info!(
                pid,
                "waiting for the lock holder; no answer for {}s",
                unanswered.as_secs()
            );
        }
        tokio::time::sleep(HANDOVER_RETRY).await;
    }
}

/// Whether this command may replace a home's stalled lock holder from [`wait_on_holder`]: only
/// `acpmux daemon start` ([`EXPLICIT_START`]).
#[cfg(unix)]
pub(super) fn may_replace_holder() -> bool {
    EXPLICIT_START.load(std::sync::atomic::Ordering::Relaxed)
}

/// Set by `acpmux daemon start`: the person asked for a daemon in this home and at this socket,
/// so [`check_autostart`] (for commands that start one only to be served) does not apply.
pub(super) static EXPLICIT_START: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// This command is `acpmux daemon start` (see [`EXPLICIT_START`]).
pub fn mark_explicit_start() {
    EXPLICIT_START.store(true, std::sync::atomic::Ordering::Relaxed);
}

/// Refuses a start whose home or socket cannot be this command's daemon's
/// ([`crate::config::autostart_refusal`]).
pub(super) fn check_autostart(home: &std::path::Path, path: &std::path::Path) -> Result<()> {
    let configured = crate::config::env_path("ACPMUX_SOCKET")
        .filter(|v| !v.is_empty())
        .map(|_| path.to_path_buf());
    #[cfg(unix)]
    let own = crate::config::socket_path_for(home, None);
    // Windows derives its pipe path its own way; only the missing-home rule applies there.
    #[cfg(not(unix))]
    let own = path.to_path_buf();
    match crate::config::autostart_refusal(
        home,
        crate::config::env_path("ACPMUX_HOME").is_some(),
        configured.as_deref(),
        &own,
    ) {
        Some(why) => Err(anyhow!(why)),
        None => Ok(()),
    }
}

/// Why a daemon started from this home's config.json would refuse to start, or None: the whole
/// start check (`Config::start_refusal`, `config/start_check.rs`), which `config --set` and
/// `_acpmux/reload_config` run too: the WireGuard transport's settings and a `websocket.listen`
/// on a network address without `websocket.allowInsecureNetwork`. `daemon status` shows it when
/// no daemon runs, and a start refuses with it before it spawns one.
pub async fn saved_start_refusal() -> Option<String> {
    let config = crate::config::Config::load().ok()?;
    tokio::task::spawn_blocking(move || config.start_refusal().err().map(|e| format!("{e:#}")))
        .await
        .ok()
        .flatten()
}

/// The refusal when this home's daemon serves `other`, not `path`.
pub(super) fn serves_elsewhere(path: &std::path::Path, other: &std::path::Path) -> anyhow::Error {
    serves_elsewhere_in(&home(), path, other)
}

fn serves_elsewhere_in(
    current_home: &std::path::Path,
    path: &std::path::Path,
    other: &std::path::Path,
) -> anyhow::Error {
    anyhow!(
        "the acpmux daemon that holds {} serves {}, not {}; unset ACPMUX_SOCKET or set it to {}",
        current_home.join("daemon.lock").display(),
        other.display(),
        path.display(),
        other.display()
    )
}

/// The socket a daemon of this home serves, when it is not `path`: the socket its lock records
/// (`lock::holder_socket`), else the home's own, once the daemon answering there says in its
/// status that it is this home's (`home`, `socket`).
#[cfg(unix)]
pub(super) async fn holder_elsewhere(path: &std::path::Path) -> Option<std::path::PathBuf> {
    holder_elsewhere_in(&home(), path).await
}

#[cfg(unix)]
async fn holder_elsewhere_in(
    current_home: &std::path::Path,
    path: &std::path::Path,
) -> Option<std::path::PathBuf> {
    let home = current_home.to_path_buf();
    // A keeper holds the socket and no daemon holds the lock (a restart mid-swap): a dial would
    // sit in the keeper backlog until its bound, and no daemon serves elsewhere.
    if keeper_without_daemon(&home) {
        return None;
    }
    let mut candidates: Vec<std::path::PathBuf> = Vec::new();
    for socket in lock::holder_socket(&home.join("daemon.lock"))
        .into_iter()
        .chain([crate::config::socket_path_for(&home, None)])
    {
        if !lock::same_path(&socket, path)
            && !candidates.iter().any(|existing| lock::same_path(existing, &socket))
        {
            candidates.push(socket);
        }
    }
    for socket in candidates {
        // timeout: hazard is a stopped (suspended) or wedged daemon that accepts and never answers
        // `initialize` or `MUX_STATUS`; fallback is skipping the candidate.
        let Ok(Ok(client)) =
            tokio::time::timeout(hung_holder::PROBE_BOUND, Client::connect(&socket)).await
        else {
            continue;
        };
        let Ok(Ok(status)) = tokio::time::timeout(
            hung_holder::PROBE_BOUND,
            client.request(crate::rpc::method::MUX_STATUS, serde_json::json!({})),
        )
        .await
        else {
            continue;
        };
        let serves =
            |key: &str| status.get(key).and_then(Value::as_str).map(std::path::PathBuf::from);
        if serves("home").as_deref().is_some_and(|h| lock::same_path(h, &home))
            && let Some(serving) = serves("socket").filter(|s| !lock::same_path(s, path))
        {
            return Some(serving);
        }
    }
    None
}

#[cfg(not(unix))]
pub(super) async fn holder_elsewhere(_path: &std::path::Path) -> Option<std::path::PathBuf> {
    None
}

#[cfg(not(unix))]
async fn holder_elsewhere_in(
    _current_home: &std::path::Path,
    _path: &std::path::Path,
) -> Option<std::path::PathBuf> {
    None
}

/// Whether a started daemon's readiness line says another daemon holds the lock.
pub(super) fn lock_held(ready: &str) -> bool {
    serde_json::from_str::<Value>(ready.trim())
        .ok()
        .and_then(|v| v.get("lockHeld").and_then(Value::as_bool))
        == Some(true)
}

/// Start a daemon and wait until it reports readiness or exits. Returns its
/// readiness line (empty when it exited first).
#[cfg(unix)]
pub(super) async fn start_daemon() -> Result<String> {
    start_daemon_with(None).await
}

/// `start_daemon`, with a person key for the daemon (`start_keyed`).
#[cfg(unix)]
pub(super) async fn start_daemon_with(key: Option<zeroize::Zeroizing<String>>) -> Result<String> {
    let path = socket_path();
    // Outside the login session (an ssh client): the daemon goes to the user's GUI
    // session so its agents read the login keychain (`daemon/login_session.rs`). A
    // keyed start (the app's restart over ssh) stays here and says so.
    #[cfg(target_os = "macos")]
    {
        let choice = super::start_exe::current(&home())?;
        crate::config::private_state_dir(&home())?;
        let log = home().join("daemon.log");
        drop(open_daemon_log(&log)?);
        let this = choice.this.clone();
        let (home_dir, keyed) = (home(), key.is_some());
        let placed = tokio::task::spawn_blocking(move || {
            login_session::start_in_login_session(&this, &home_dir, &log, keyed)
        })
        .await
        .map_err(|e| anyhow!("{e}"))?;
        match placed {
            Ok(login_session::Started::Job(job)) => {
                if let Ok(mut log) = open_daemon_log(&crate::config::home().join("daemon.log")) {
                    super::log_start_choice(&mut log, &choice);
                }
                return wait_for_job(&path, job).await;
            }
            Ok(login_session::Started::Running) => return Ok(LOCK_HELD_LINE.to_owned()),
            Ok(login_session::Started::No) => {}
            Ok(login_session::Started::NoGuiLogin) => {
                eprintln!("{}", login_placement::no_gui_login_warning());
                tracing::warn!("{}", login_placement::no_gui_login_warning());
            }
            Ok(login_session::Started::KeyedInPlace) => {
                eprintln!("{}", login_placement::keyed_in_place_warning());
                tracing::warn!("{}", login_placement::keyed_in_place_warning());
            }
            Err(e) => {
                let line = login_placement::start_failed_warning(&format!("{e:#}"));
                eprintln!("{line}");
                tracing::warn!("{line}");
            }
        }
    }
    // Async pipe I/O keeps the client runtime responsive while the detached
    // process writes readiness or closes the pipe on exit.
    let (ready, child_pid) = spawn_detached(key)?;
    let ready =
        tokio::net::unix::pipe::Receiver::from_file(ready).context("wait for acpmux daemon")?;
    // The daemon writes one line to the pipe once its socket is bound, or
    // the pipe reaches end of file when it exits first (another daemon won
    // the lock, bad config). Either way the caller connects once afterwards.
    let wait = async move {
        use tokio::io::AsyncBufReadExt;
        let mut line = String::new();
        tokio::io::BufReader::new(ready).read_line(&mut line).await.map(|_| line)
    };
    // EOF means the detached child exited; a live child keeps the pipe open
    // until it writes readiness. The pipe itself is the liveness signal, so a
    // busy machine never turns a slow but live daemon into a startup failure.
    let mut wait = std::pin::pin!(wait);
    loop {
        match tokio::time::timeout(START_BUDGET, &mut wait).await {
            Ok(read) => return Ok(read?),
            Err(_)
                if lock_has_live_holder(&home().join("daemon.lock"))
                    && live_holder_pid(&home().join("daemon.lock")) != Some(child_pid) =>
            {
                // A live winner may be slow on a busy machine; keep waiting on
                // its lock/pipe liveness instead of failing the caller.
            }
            Err(_) => {
                return Err(anyhow!(
                    "daemon did not come up at {} within {START_BUDGET:?}; see {}",
                    path.display(),
                    home().join("daemon.log").display()
                ));
            }
        }
    }
}
/// The readiness line of a daemon that found the lock taken (`run`).
#[cfg(target_os = "macos")]
pub(super) const LOCK_HELD_LINE: &str = r#"{"ready":false,"lockHeld":true}"#;

/// A daemon started as launchd job `job` has no readiness pipe: its socket answering is its
/// readiness (an empty line; the caller connects). A job that ended before its socket answered
/// most likely found the lock taken by a daemon still stopping (`daemon shutdown`, `host
/// update`): that is reported as [`LOCK_HELD_LINE`], so `start_and_connect` waits for that
/// daemon while it still owns the lock and starts the next one, as it does for a daemon it
/// spawned. launchd is asked every half second; the lock and job state are the liveness signals.
#[cfg(target_os = "macos")]
pub(super) async fn wait_for_job(path: &std::path::Path, job: String) -> Result<String> {
    let deadline = tokio::time::Instant::now() + START_BUDGET;
    let mut tries = 0u32;
    while tokio::time::Instant::now() < deadline {
        if tokio::net::UnixStream::connect(path).await.is_ok() {
            return Ok(String::new());
        }
        tries += 1;
        if tries.is_multiple_of(5) {
            let job = job.clone();
            // timeout: launchd's status probe must not pin the async runtime;
            // a live job is checked again on the next pass.
            let budget = Duration::from_secs(1);
            let running =
                tokio::task::spawn_blocking(move || login_session::job_running(&job, budget))
                    .await
                    .unwrap_or(true);
            if !running && tokio::net::UnixStream::connect(path).await.is_err() {
                return Ok(LOCK_HELD_LINE.to_owned());
            }
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    Err(anyhow!(
        "daemon did not come up at {} within {START_BUDGET:?}; see {}",
        path.display(),
        home().join("daemon.log").display()
    ))
}

/// Windows: CreateProcessW with a handle list (`daemon/windows.rs`).
#[cfg(windows)]
pub(super) async fn start_daemon() -> Result<String> {
    windows::start_daemon(&home(), &daemon_prefix()).await
}

pub(super) fn not_ready(
    path: &std::path::Path,
    ready: &str,
    error: &anyhow::Error,
) -> anyhow::Error {
    if let Some(refused) = exe_path::refused_line(ready) {
        return anyhow!("{refused}");
    }
    let why = if ready.trim().is_empty() {
        "exited before it was ready"
    } else {
        "is ready but refused the connection"
    };
    anyhow!(
        "daemon {why} at {}: {error:#}; see {}",
        path.display(),
        home().join("daemon.log").display()
    )
}

#[cfg(all(test, acpmux_tests_rest, unix))]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    async fn dial_unaccepted(socket: std::path::PathBuf) -> Result<()> {
        let mut stream = tokio::net::UnixStream::connect(&socket).await?;
        stream.write_all(b"hello\n").await?;
        let mut buf = [0u8; 16];
        let _ = stream.read(&mut buf).await?;
        Ok(())
    }

    #[tokio::test]
    async fn start_and_connect_bounds_post_start_dial_against_wedged_listener() {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("acpmux.sock");
        // Keep the listener bound without ever calling accept(), simulating a wedged accept loop.
        let _wedged = tokio::net::UnixListener::bind(&socket).unwrap();
        let timing = ConnectTiming {
            dial_bound: Duration::from_millis(80),
            probe_bound: Duration::from_millis(80),
            retry_delay: Duration::from_millis(10),
        };
        let outcome = tokio::time::timeout(
            Duration::from_secs(1),
            start_and_connect_loop(
                dir.path(),
                &socket,
                || dial_unaccepted(socket.clone()),
                || async { Ok(r#"{"ready":true}"#.to_owned()) },
                None,
                timing,
            ),
        )
        .await;
        let err = outcome
            .expect("post-start dial must be bounded instead of hanging forever")
            .expect_err("wedged listener must fail the dial");
        assert!(err.to_string().contains("timed out"), "{err:#}");
    }

    #[tokio::test]
    async fn start_and_connect_bounds_handover_retry_dial_against_wedged_listener() {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("acpmux.sock");
        // Keep the listener bound without ever calling accept(), simulating a wedged lock holder.
        let _wedged = tokio::net::UnixListener::bind(&socket).unwrap();
        let timing = ConnectTiming {
            dial_bound: Duration::from_millis(80),
            probe_bound: Duration::from_millis(80),
            retry_delay: Duration::from_millis(10),
        };
        let start_calls = Arc::new(AtomicUsize::new(0));
        let connect_calls = Arc::new(AtomicUsize::new(0));

        let start_calls_for_start = Arc::clone(&start_calls);
        let connect_calls_for_connect = Arc::clone(&connect_calls);
        let socket_for_connect = socket.clone();

        let outcome = tokio::time::timeout(
            Duration::from_secs(1),
            start_and_connect_loop(
                dir.path(),
                &socket,
                move || {
                    let call = connect_calls_for_connect.fetch_add(1, Ordering::SeqCst);
                    let socket = socket_for_connect.clone();
                    async move {
                        if call == 0 {
                            Err(anyhow!("transient post-start connect failure"))
                        } else {
                            dial_unaccepted(socket).await
                        }
                    }
                },
                move || {
                    let call = start_calls_for_start.fetch_add(1, Ordering::SeqCst);
                    async move {
                        if call == 0 {
                            Ok(r#"{"ready":false,"lockHeld":true}"#.to_owned())
                        } else {
                            Err(anyhow!("reached next iteration after bounded retry"))
                        }
                    }
                },
                None,
                timing,
            ),
        )
        .await;
        let err = outcome
            .expect("handover retry dial must be bounded instead of hanging forever")
            .expect_err("second start returns sentinel error");
        assert!(err.to_string().contains("reached next iteration"), "{err:#}");
        assert_eq!(connect_calls.load(Ordering::SeqCst), 2);
        assert_eq!(start_calls.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn start_and_connect_bounds_lock_held_dials_against_wedged_listener() {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("acpmux.sock");
        // Keep the listener bound without ever calling accept(), simulating a wedged lock holder.
        let _wedged = tokio::net::UnixListener::bind(&socket).unwrap();
        let timing = ConnectTiming {
            dial_bound: Duration::from_secs(30),
            probe_bound: Duration::from_millis(80),
            retry_delay: Duration::from_millis(10),
        };
        let start_calls = Arc::new(AtomicUsize::new(0));
        let connect_calls = Arc::new(AtomicUsize::new(0));

        let start_calls_for_start = Arc::clone(&start_calls);
        let connect_calls_for_connect = Arc::clone(&connect_calls);
        let socket_for_connect = socket.clone();

        let outcome = tokio::time::timeout(
            Duration::from_secs(1),
            start_and_connect_loop(
                dir.path(),
                &socket,
                move || {
                    connect_calls_for_connect.fetch_add(1, Ordering::SeqCst);
                    dial_unaccepted(socket_for_connect.clone())
                },
                move || {
                    let call = start_calls_for_start.fetch_add(1, Ordering::SeqCst);
                    async move {
                        if call == 0 {
                            Ok(r#"{"ready":false,"lockHeld":true}"#.to_owned())
                        } else {
                            Err(anyhow!("looped after both bounded lockHeld dials"))
                        }
                    }
                },
                None,
                timing,
            ),
        )
        .await;
        let err = outcome
            .expect("both lockHeld dials must use probe_bound instead of hanging")
            .expect_err("second start returns sentinel error");
        assert!(err.to_string().contains("looped after both bounded lockHeld dials"), "{err:#}");
        assert_eq!(connect_calls.load(Ordering::SeqCst), 2);
        assert_eq!(start_calls.load(Ordering::SeqCst), 2);
    }
}
