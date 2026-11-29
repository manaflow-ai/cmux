//! Runs the hub, or starts a detached one on demand as `tmux` does.

use crate::client::Client;
use crate::config::{Config, home, socket_path};
use crate::hub::Hub;
use anyhow::{Context, Result, anyhow};
use serde_json::Value;
use std::sync::{Arc, PoisonError};
use std::time::Duration;

pub(crate) mod exe_path;
#[cfg(any(target_os = "linux", target_os = "macos"))]
pub(crate) mod exe_swap;
mod lock;
#[cfg(unix)]
mod log_cap;
#[cfg(unix)]
mod open_file_limit;
#[cfg(unix)]
pub(crate) use lock::live_holder_pid;
#[cfg(unix)]
pub(crate) use lock::socket_held_by_other;
use lock::{
    DaemonLock, LockHeld, acquire_lock, lock_has_live_holder, same_path, wait_for_lock_release,
    wait_for_lock_release_with_budget,
};
mod running;
pub use running::connect_running;
mod snapshot_clear;
pub(crate) mod start_exe;
pub(crate) use snapshot_clear::clear_peer_snapshots;
mod app_orphan;
pub(crate) use app_orphan::in_dev_bundle;
#[cfg(unix)]
pub(crate) use app_orphan::is_app_acpmux;
// Decided on every platform so its tests run everywhere; used on macOS only.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub(crate) mod login_placement;
#[cfg(target_os = "macos")]
pub(crate) mod login_session;
// Reports to Cloud's socket (Linux); Unix-wide so Macs test it.
#[cfg(unix)]
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
mod cloud_handoff;
// Busy chats feed Cloud idle pause.
#[cfg(unix)]
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
mod cloud_activity;
// A restart request that execs in place with `acpmux.v2` `start` (Unix only).
#[cfg(unix)]
pub(crate) mod handoff;
#[cfg(all(test, unix))]
pub(crate) use cloud_activity::probe as cloud_activity_probe;
// Connect to the daemon, or start one and connect (the client side).
mod connect;
use connect::*;
pub use connect::{
    connect, connect_stream, connect_without_caller, mark_explicit_start, saved_start_refusal,
};
mod handover;
mod home_watch;
#[cfg(unix)]
pub(crate) mod hung_holder;
#[cfg(unix)]
pub(crate) mod listener_handover;
#[cfg(unix)]
pub(crate) mod listener_keeper;
mod managed_unit;
// launchd start stands by for a home holder.
mod launchd_standby;
// Take-over yields to same-build successor.
mod take_over_yield;
use managed_unit::managed_unit_connect_with;
mod take_over;
use take_over::{acquire_daemon_lock, managed_by_acpmux_unit};
mod token_rotation;
pub(crate) use token_rotation::TOKEN_ROTATION;
use token_rotation::{random_token, rotate_saved_token_once};
mod detached_spawn;
#[cfg_attr(not(unix), allow(unused_imports))]
pub(crate) use detached_spawn::STARTER_SESSION_MARKS;
#[cfg(unix)]
pub(crate) use detached_spawn::log_start_choice;
#[cfg(unix)]
use detached_spawn::{open_daemon_log, spawn_detached};
mod notify;
pub(crate) use crate::daemon_parts::first_run_listen;
pub use crate::daemon_parts::{daemon_prefix, set_daemon_prefix};
pub(crate) use crate::owner_exit;
/// Start time; with pid, names a process.
pub use owner_exit::process_start;
mod persist_retry;
mod person_key;
// Retired-build stop, dead-record cleanup.
#[cfg(unix)]
pub(crate) mod prune;
#[cfg(unix)]
pub(crate) use crate::daemon_parts::not_dumpable;
#[cfg(unix)]
use person_key::KEY_READY;
// Read only by provision::enroll_running.
#[cfg(target_os = "linux")]
pub(crate) use person_key::read_key_line;
use person_key::read_person_key;
#[cfg(unix)]
pub use person_key::start_keyed;
// The provisioning exec's person key for the running daemon (Cloud machines).
#[cfg(unix)]
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(crate) mod provision;
pub(crate) mod runtime_stall;
#[cfg(unix)]
mod socket_rebind;
mod stop_causes;
mod stop_watchdog;
#[cfg(unix)]
mod term_backstop;
pub(crate) use stop_watchdog::shutdown_time_left;
pub(crate) mod supervision;
#[cfg(unix)]
pub(crate) use crate::term_sender;
#[cfg(unix)]
use stop_causes::next_signal;
use stop_causes::{AbortOnDrop, store_asks_to_stop};
pub use stop_causes::{EXIT_REPAIR, exit_status};
pub(crate) mod owner_relaunch;
#[cfg(target_os = "linux")]
mod restart_backoff;
pub(crate) mod unused_exit;
#[cfg(target_os = "linux")]
mod watchdog;

/// Holds systemd's watchdog till resume; false: none armed.
pub(crate) fn watchdog_hold() -> bool {
    #[cfg(target_os = "linux")]
    {
        watchdog::hold()
    }
    #[cfg(not(target_os = "linux"))]
    {
        false
    }
}
#[cfg(windows)]
mod windows;

pub struct DaemonOptions {
    pub ws_listen: Option<String>,
    pub ws_token: Option<String>,
    /// `--insecure-network-listen`: non-loopback bind, this run.
    pub insecure_network_listen: bool,
    pub memory: bool,
    /// Readiness JSON line fd, written once bound, then closed.
    pub ready_fd: Option<i32>,
    /// Spawning app's person key fd (`hub/person.rs`), read and closed.
    pub person_key_fd: Option<i32>,
    /// `--allow-dev-origin`: loopback page dev server origins, never saved.
    pub dev_origins: Vec<String>,
    /// `--dev`: a development launch (see `dev_origins_permitted`).
    pub dev: bool,
    /// `--take-over`: systemd's owner; takes home over ([`take_over_holder`]).
    pub take_over: bool,
    /// `--handoff-*`: an in-place restart exec; else None.
    pub handoff: Option<HandoffOptions>,
}

/// In-place restart handover (`daemon/handoff.rs`): lock, unix, WebSocket fds (each
/// checked) and restart count.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct HandoffOptions {
    pub lock_fd: Option<i32>,
    pub unix_fd: Option<i32>,
    pub ws_fd: Option<i32>,
    pub count: u32,
}

pub use crate::config::panic_log_path;

mod panic_hook;
use panic_hook::install_panic_log;
#[cfg(any(test, debug_assertions))]
pub(crate) use panic_hook::test_panic;
#[cfg(debug_assertions)]
use panic_hook::test_panic_in;

mod socket_glue;
use socket_glue::{
    BoundSocketCleanup, narrow_to_owner, remove_bound_socket, socket_handed, write_ready,
};
pub(crate) use socket_glue::{
    HANDOFF_TIMING, commit_handoff, dev_origins_permitted, handoffs, keeps_listeners,
    prepare_handoff,
};

/// WireGuard key-lock poll for `Transport::yield_to_link`; cheap.
const LINK_HANDOFF_EVERY: Duration = Duration::from_secs(2);

/// Shutdown budget (SIGTERM, `_acpmux/shutdown`): then the daemon exits, cutting links
/// and hub tasks so the next binds fast.
pub const SHUTDOWN_BUDGET: Duration = Duration::from_secs(1);

/// [`SHUTDOWN_BUDGET`], plus agent ends on Quit Everything: a cut there orphans an
/// agent (#42296).
pub(crate) fn shutdown_budget(ends_agents: bool) -> Duration {
    if ends_agents {
        SHUTDOWN_BUDGET.saturating_add(crate::hub::AGENT_END_BUDGET)
    } else {
        SHUTDOWN_BUDGET
    }
}

/// `exit_tasks` (CLI's) lives to exit; shutdown saves may use it under the home lock.
pub async fn run(opts: DaemonOptions, exit_tasks: &cmux_scope::Scope) -> Result<()> {
    stop_watchdog::reset();
    tracing::debug!(target: HANDOFF_TIMING, "handoff timing: run");
    // Startup phase origin (`gauges.rs`).
    let gauges = crate::gauges::global();
    // Mem PSI warm for `machine load` (RFD 0182 B1)
    crate::host_pressure::mem_stall::start_global();
    crate::cli::cloud_join::retain_own_machine_consent_requirement()?;
    // The CLI keeps default SIGPIPE; a daemon treats a closed pipe as a write error.
    #[cfg(unix)]
    unsafe {
        libc::signal(libc::SIGPIPE, libc::SIG_IGN);
    }
    // Children spawned pre-ready must not hold the pipe.
    #[cfg(unix)]
    if let Some(fd) = opts.ready_fd.filter(|fd| *fd > 2) {
        unsafe {
            libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
        }
    }
    #[cfg(windows)]
    windows::keep_from_children(opts.ready_fd);
    // Exec restart (`daemon/handoff.rs`): fds cloexec pre-spawn; old kids reaped.
    #[cfg(unix)]
    let mut handed =
        handoff::Handed::take(opts.handoff.as_ref(), &[opts.ready_fd, opts.person_key_fd]);
    #[cfg(unix)]
    let inherited = if opts.handoff.is_some() { handoff::inherited() } else { Vec::new() };
    // Before anything is spawned: the key never reaches a child.
    let person_key = opts.person_key_fd.and_then(read_person_key);
    // Cloud daemon may get the key later: undumpable from start (`daemon/provision.rs`).
    #[cfg(unix)]
    provision::at_start();
    // Unreadable capture fixture stops start: never show host harnesses.
    crate::harness_fixture::check().map_err(|why| anyhow!(why))?;
    let login_env = crate::login_env::requested();
    anyhow::ensure!(
        opts.dev_origins.is_empty() || dev_origins_permitted(cfg!(debug_assertions), opts.dev),
        "--allow-dev-origin is for development only: it needs a debug build or --dev"
    );
    let dev_origins = opts
        .dev_origins
        .iter()
        .map(|origin| crate::server::dev_origin(origin))
        .collect::<Result<Vec<_>>>()?;
    // State holds secrets; older homes used the umask, so narrow first.
    crate::config::private_state_dir(&home())?;
    install_panic_log();
    // Opt-in (`diagnostics.usagePatterns`); counts and kinds only, never text.
    let _ = cmux_usage_patterns::install("acpmux");
    // Opt-in (`diagnostics.shareInstallCounts`): no send or platform call until on.
    crate::install_share::start();
    // Opt-in (`diagnostics.usageSharing`, `usageSharingNoticeAck`): per-turn counts,
    // times, hashed ids; no prompt/tool/file text.
    let _ = cmux_usage_share::install(&home(), Some(crate::hand::pair::hostname()));
    // Before the store, the sockets and any agent: launchd's soft limit is 256.
    #[cfg(unix)]
    open_file_limit::raise();
    let load_config = || -> Result<Config> {
        let mut config = Config::load()?;
        // config.json has the dashboard token: always owner-only.
        narrow_to_owner(&Config::path());
        config.dev_origins = dev_origins.clone();
        crate::login_env::set_extra_allow(config.login_env_allow.clone());
        if opts.memory {
            config.store.mode = crate::config::StoreMode::Memory;
        }
        Ok(config)
    };
    let config = load_config()?;
    // v2 surfaces read once: exec restart uses `start` as read.
    #[cfg(unix)]
    handoff::start(
        config.acpmux_v2.enabled().contains("start"),
        opts.handoff.map_or(0, |handoff| handoff.count),
    );
    if config.harnesses.is_empty() && !login_env {
        tracing::warn!(
            "no harnesses configured; add {{\"harnesses\":{{\"codex\":{{\"argv\":[\"codex-acp\"]}}}}}} to {}",
            Config::path().display()
        );
    }
    // launchd starts in /; cwd is the daemon's folder, never home (LAUNCH-NO-TCC-PROMPTS).
    let _ = std::env::set_current_dir(home());
    exe_path::check_run(opts.ready_fd)?;
    let lock = home().join("daemon.lock");
    // Debug only: a test's daemon dies with its process (`daemon/owner_exit.rs`). Armed
    // before the unbounded lock wait.
    let mut test_owner = std::pin::pin!(owner_exit::test_owner_exit());
    // Exec restart keeps the handed lock if held for this home; no take-over.
    #[cfg(unix)]
    let adopted_lock = handed.lock(&lock);
    #[cfg(not(unix))]
    let adopted_lock: Option<DaemonLock> = None;
    #[cfg(unix)]
    if adopted_lock.is_none() {
        handover::reclaim_from_dev(&lock, &socket_path(), &home()).await;
    }
    // None: another daemon serves; ready sent.
    let lock_wait = async {
        match acquire_daemon_lock(&lock, opts.take_over, opts.ready_fd.is_none()).await {
            Ok(lock) => Ok(Some(lock)),
            Err(e) => {
                // Same-build daemon serves the home: report it and exit.
                if let Some(served) = e.downcast_ref::<take_over_yield::ServedByThisBuild>() {
                    tracing::info!(
                        "{served}; this take-over start exits without asking it to hand over"
                    );
                    if let Some(fd) = opts.ready_fd {
                        write_ready(fd, &served.ready);
                    }
                    return Ok(None);
                }
                // The command that started this daemon waits for the holder (`connect`).
                if let Some(fd) = opts.ready_fd.filter(|_| e.downcast_ref::<LockHeld>().is_some()) {
                    // App's `daemon run` loser reports the winner, exits 0. One waiter a home
                    // (`daemon/hung_holder.rs`) replaces hung holders.
                    #[cfg(unix)]
                    let _standing = match hung_holder::stand(&home()) {
                        Ok(standing) => standing,
                        Err(waiter) => {
                            tracing::info!(
                                "another daemon holds the lock and start {waiter} already waits \
                                 for it; this start exits (exit 0) and leaves the wait to that one"
                            );
                            write_ready(
                                fd,
                                &serde_json::json!({
                                    "ready": false, "lockHeld": true, "waiterStands": true,
                                    "waiter": waiter,
                                }),
                            );
                            return Ok(None);
                        }
                    };
                    tracing::info!("another daemon holds the lock; waiting for its socket or exit");
                    match handover::wait(&home(), &socket_path()).await {
                        Some(handover::Started::Acquired(lock)) => Ok(Some(lock)),
                        Some(handover::Started::Ready(ready)) => {
                            write_ready(fd, &ready);
                            Ok(None)
                        }
                        None => {
                            write_ready(fd, &serde_json::json!({"ready": false, "lockHeld": true}));
                            Err(e)
                        }
                    }
                } else {
                    Err(e)
                }
            }
        }
    };
    let _lock_file = match adopted_lock {
        Some(lock) => lock,
        None => tokio::select! {
            lock = lock_wait => match lock? {
                Some(lock) => lock,
                None => return Ok(()),
            },
            pid = &mut test_owner => {
                tracing::warn!("stopping before it held its lock: its test process {pid} exited");
                return Ok(());
            }
        },
    };
    // Re-read config.json now the home is held: the unbounded lock wait may have rotated
    // the token or settings, which serving or saving would clobber.
    let mut config = load_config()?;
    // Baseline home and lock now: a later replacement is a loss (`daemon/home_watch.rs`).
    let owned_home = home_watch::Owned::now(&[&home(), &lock]);
    // Hold home before any write; the watcher marks replacements before later writes.
    crate::config::hold_home();
    // Bounded log: rotates at start past cap.
    #[cfg(unix)]
    match log_cap::rotate_at_start(&home().join("daemon.log"), log_cap::CAP) {
        Ok(true) => {
            tracing::info!("daemon.log was past {} MiB: moved to daemon.log.1", log_cap::CAP >> 20)
        }
        Ok(false) => {}
        Err(e) => tracing::warn!("daemon.log could not be moved aside: {e:#}"),
    }
    let startup_home_gone =
        tokio::spawn(home_watch::watch(owned_home.clone(), None, &home(), &socket_path()));
    let _startup_home_watch = AbortOnDrop(startup_home_gone.abort_handle());
    // Close dead processes' forwards by owner, never name (`ssh_forward_owners.rs`).
    {
        let ledger = crate::ssh_forward_owners::ledger_dir(&home());
        tokio::task::spawn_blocking(move || {
            let reaped =
                crate::ssh_forward_owners::reap_recorded(std::ffi::OsStr::new("ssh"), &ledger);
            if reaped.ended > 0 {
                tracing::info!(
                    ended = reaped.ended,
                    kept = reaped.kept,
                    "ended leftover ssh forwards"
                );
            }
        });
    }
    // Home gone since the lock: stop before creating anything. Relative homes and non-Unix
    // are never watched.
    if cfg!(unix) && owned_home.is_none() && home().is_absolute() {
        anyhow::bail!("the acpmux home {} went away as this daemon started", home().display());
    }
    // Register stop signals before owner record and ready: an early stop (an update's
    // restart) once killed by default, no end written, so counted a death. Now it waits for
    // shutdown.
    #[cfg(unix)]
    let mut stop_signals = {
        use tokio::signal::unix::{SignalKind, signal};
        let term = signal(SignalKind::terminate()).ok();
        // SIGTERM's sender is named (`daemon/term_sender.rs`) only after tokio registers;
        // else SIGTERM may never stop us.
        if term.is_some() {
            term_sender::record();
            term_backstop::arm();
        }
        (term, signal(SignalKind::interrupt()).ok())
    };
    // Owner record pre-socket: early dialers wait (`connect_when_ready`); the prior
    // owner's end settles once.
    supervision::start(&home());
    // Waiters replace a holder gone silent.
    #[cfg(unix)]
    hung_holder::arm(&home());
    // Update-watch baseline now (F9, `daemon/exe_swap.rs`): later updates are seen.
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    let exe_watch = exe_swap::watch(std::env::args().skip(1).collect());
    // Lifecycle test seam; the home fence blocks writes before the watcher fires.
    #[cfg(debug_assertions)]
    if std::env::var_os("ACPMUX_TEST_HOLD_AFTER_LOCK").is_some() {
        println!("acpmux-test-lock-held");
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
    crate::config::refuse_lost_home(&home())?;
    // `machine-auth` reads agent env here.
    if let Err(e) = crate::cli::machine_auth::record_daemon_env(&home()) {
        tracing::warn!("could not record the daemon's agent env: {e}");
    }
    // Bind before replay; requests wait for the hub and tokens, spawns `finish_startup`. An
    // exec restart keeps its listener (backlog holds dials); a take-over serves the handed
    // ones (`daemon/listener_handover.rs`).
    #[cfg(unix)]
    let mut taken_over = listener_handover::take_received();
    // Service-manager restart: keeper-held listeners (`daemon/listener_keeper.rs`).
    #[cfg(unix)]
    {
        if taken_over.ws.is_none() && taken_over.egress.is_none() {
            let held = listener_keeper::take_held(&home());
            taken_over.ws = held.ws;
            taken_over.egress = held.egress;
        }
        if let Some(egress) = taken_over.egress.take() {
            crate::vault::egress::serve_handed(egress);
        }
    }
    #[cfg(unix)]
    let unix_listener = match (
        handed.unix(&socket_path()),
        taken_over.unix.map(|l| listener_handover::usable(l, &socket_path())),
    ) {
        (Some(listener), _) => listener,
        (None, Some(Ok(l))) => {
            tracing::info!(
                "serving {} handed over by the previous daemon",
                socket_path().display()
            );
            tokio::net::UnixListener::from_std(l)?
        }
        // Close an unserved handed listener before binding, or it fakes a live daemon.
        (None, other) => {
            if let Some(Err(why)) = other {
                tracing::warn!("the handed-over listener is not served ({why}); binding instead");
            }
            let ours_or_gone = listener_handover::listener_is_ours_or_gone;
            crate::server::bind_daemon_unix(&socket_path(), ours_or_gone).await?
        }
    };
    #[cfg(not(unix))]
    let unix_listener = crate::server::bind_unix(&socket_path()).await?;
    #[cfg(unix)]
    handoff::keep_unix(std::os::fd::AsRawFd::as_raw_fd(&unix_listener));
    // Made after the listener is ready; the list tee fills its empty index
    // later. Startup never waits on it or a chat book.
    let mut v2_tasks = tokio::task::JoinSet::new();
    let v2 = v2_handle(&config);
    if let Some(v2) = v2.as_ref()
        && let Some(writer) = v2.take_writer()
    {
        v2_tasks.spawn(async move {
            if let Err(error) = writer.run().await {
                tracing::warn!(%error, "v2 hub writer stopped");
            }
        });
    }
    // The bound socket, read now for the home watch and shutdown removal.
    let bound_socket = home_watch::Owned::now(&[&socket_path()]);
    // Gone already: nothing can reach this daemon, so it stops before the startup.
    if cfg!(unix) && bound_socket.is_none() && socket_path().is_absolute() {
        anyhow::bail!("the acpmux socket {} went away as it was bound", socket_path().display());
    }
    // Binding needs only ownership and listener config; journal open (checkpoint
    // scan, replay) and per-chat store work come after. Requests wait for the hub and auth tokens.
    let _socket_cleanup = BoundSocketCleanup(bound_socket.clone());
    gauges.mark("socket ready");
    #[cfg(unix)]
    hung_holder::beat(hung_holder::Phase::Starting);
    // Debug only: bind and never accept, like the 2026-11-27 hung holder
    // (`daemon/hung_holder.rs`), for replace tests.
    #[cfg(debug_assertions)]
    if let Some(mode) = std::env::var_os("ACPMUX_TEST_HANG_AFTER_BIND") {
        tracing::warn!("test: holding the lock and the bound socket without accepting");
        println!("acpmux-test-hung");
        // `beat`: slow but progressing, never replaced.
        #[cfg(unix)]
        if mode == "beat" {
            loop {
                tokio::time::sleep(Duration::from_millis(200)).await;
                hung_holder::step("test: slow step");
            }
        }
        let _ = mode;
        std::future::pending::<()>().await;
    }
    // A stalled runtime logs and dumps stacks (`daemon/runtime_stall.rs`).
    runtime_stall::start();
    // systemd watchdog: pings while the socket answers hello (`daemon/watchdog.rs`).
    #[cfg(target_os = "linux")]
    watchdog::start(socket_path());
    // Dashboard and WebSocket always run; first run saves a loopback port and
    // random token for a stable URL. Token mandatory (plans/cmux-next/identity.md
    // section 4): a saved listener lacking one gets one.
    rotate_saved_token_once(&mut config);
    let needs_token = config
        .websocket
        .as_ref()
        .is_none_or(|w| w.token.as_deref().is_none_or(|t| t.trim().is_empty()));
    // Only the shared home owns the fixed port; any other home never saves it.
    let shared_home = uses_shared_home();
    let saved_listen = config.websocket.as_ref().map(|w| w.listen.clone());
    let listen_ok =
        saved_listen.as_deref() == Some(first_run_listen(shared_home, saved_listen.as_deref()));
    if needs_token || !listen_ok {
        let kept_token = config
            .websocket
            .as_ref()
            .and_then(|w| w.token.clone())
            .filter(|t| !t.trim().is_empty());
        let (allowed_origins, allowed_hosts, allow_insecure_network) = config
            .websocket
            .as_ref()
            .map(|w| (w.allowed_origins.clone(), w.allowed_hosts.clone(), w.allow_insecure_network))
            .unwrap_or_default();
        config.websocket = Some(crate::config::WebSocketConfig {
            listen: first_run_listen(shared_home, saved_listen.as_deref()).to_owned(),
            token: Some(kept_token.map_or_else(random_token, Ok)?),
            allowed_origins,
            allowed_hosts,
            // A kept token was rotated just above; a new one is new.
            token_rotated: TOKEN_ROTATION,
            allow_insecure_network,
        });
        if let Err(e) = config.save() {
            tracing::warn!("could not save generated web config: {e}");
        }
    }
    let explicit_listen = opts.ws_listen.is_some();
    let ws = opts
        .ws_listen
        .clone()
        .map(|listen| {
            (
                listen,
                opts.ws_token
                    .clone()
                    .filter(|t| !t.trim().is_empty())
                    .or_else(|| config.websocket.as_ref().and_then(|w| w.token.clone())),
            )
        })
        .or_else(|| config.websocket.clone().map(|w| (w.listen, w.token)));

    // config.json's start check (`config/start_check.rs`), shared with `config --set` and
    // `_acpmux/reload_config`. The listener is checked below, where `--listen` may override.
    if let Err(e) = config.settings_refusal() {
        if let Some(fd) = opts.ready_fd {
            write_ready(fd, &serde_json::json!({"ready": false, "refused": format!("{e:#}")}));
        }
        return Err(e);
    }
    // Plain ws:// on a network address leaks the token: opt-in only (`server/ws_auth.rs`).
    let allow_network = opts.insecure_network_listen
        || config.websocket.as_ref().is_some_and(|w| w.allow_insecure_network);
    if let Some((listen, _)) = &ws {
        let from = if explicit_listen { "--listen" } else { "websocket.listen" };
        if let Err(e) = crate::server::check_listen_address(listen, allow_network).await {
            let e = e.context(format!("refusing {from} {listen}"));
            // The launcher shows this refusal (app start-failure notice, `daemon start`).
            if let Some(fd) = opts.ready_fd {
                write_ready(fd, &serde_json::json!({"ready": false, "refused": format!("{e:#}")}));
            }
            return Err(e);
        }
    }

    let store = crate::store::open(&config.store, &home())?;
    gauges.mark("store open");
    tracing::debug!(target: HANDOFF_TIMING, "handoff timing: store open");
    #[cfg(unix)]
    hung_holder::step("store");
    crate::mcp_gateway::start(&home()).await; // before any session starts
    #[cfg(unix)]
    hung_holder::step("mcp gateway");
    #[cfg(unix)]
    crate::mcp_pool::start(&home()).await;
    #[cfg(unix)]
    hung_holder::step("mcp pool");
    let mut moved_listener = false;
    // An exec-in-place restart keeps the WebSocket listener if at this address; else it is closed.
    #[cfg(unix)]
    let exec_ws = match &ws {
        Some((listen, _)) => handed.ws(listen).await,
        None => None,
    };
    #[cfg(unix)]
    drop(handed);
    // A take-over's web listener, if at this address and still allowed; else closed before bind.
    #[cfg(unix)]
    let taken_ws = taken_over.ws.and_then(|l| {
        let (listen, _) = ws.as_ref()?;
        let want: std::net::SocketAddr = listen.parse().ok()?;
        let bound = l.local_addr().ok()?;
        if bound != want || want.port() == 0 || l.set_nonblocking(true).is_err() {
            return None;
        }
        tokio::net::TcpListener::from_std(l).ok()
    });
    #[cfg(unix)]
    let handed_ws = match (exec_ws, taken_ws) {
        (Some(kept), _) => Some(kept),
        (None, Some(l)) => {
            if let Some((listen, _)) = &ws {
                tracing::info!(
                    "web + websocket serving {listen} handed over by the previous daemon"
                );
            }
            Some(l)
        }
        (None, None) => None,
    };
    #[cfg(not(unix))]
    let handed_ws: Option<tokio::net::TcpListener> = None;
    let ws_listener = match (&ws, handed_ws) {
        (Some((_, token)), Some(kept)) => Some((kept, token.clone())),
        // cx-fcaq: a taken `--listen` stops the daemon. A taken configured port moves to a
        // free loopback port, reported and saved; the app reads status and checks the
        // listener, and proofs name their transport, so a squatter relays nothing.
        (Some((listen, token)), None) => match crate::server::bind_ws_with(listen, allow_network)
            .await
        {
            Ok(l) => Some((l, token.clone())),
            Err(e) if explicit_listen => {
                remove_bound_socket(bound_socket.as_ref());
                return Err(e.context(format!(
                    "the WebSocket listener {listen} (--listen) is taken; free the port or choose another"
                )));
            }
            Err(e) => {
                tracing::warn!(
                    "websocket.listen {listen} is taken ({e:#}); listening on a free loopback port"
                );
                match crate::server::bind_ws("127.0.0.1:0").await {
                    Ok(l) => {
                        moved_listener = true;
                        Some((l, token.clone()))
                    }
                    Err(e) => {
                        remove_bound_socket(bound_socket.as_ref());
                        return Err(e.context("no free loopback port for the WebSocket listener"));
                    }
                }
            }
        },
        (None, _) => None,
    };
    #[cfg(unix)]
    if let Some((listener, _)) = &ws_listener {
        handoff::keep_ws(std::os::fd::AsRawFd::as_raw_fd(listener));
    }
    // `--listen 127.0.0.1:0` asked for any free port; report the real one.
    let bound_addr = ws_listener.as_ref().and_then(|(l, _)| l.local_addr().ok());
    // The cmux link sends peers' `acpmux` streams only to this record's listener
    // (`listener_record.rs`), not config.json's port. The guard removes it on every
    // exit, `?` errors and shutdown (dropped first, listener still bound).
    let listener_record = match bound_addr.map(|addr| crate::listener_record::write(&home(), addr))
    {
        Some(Ok(written)) => Some(written),
        Some(Err(e)) => {
            tracing::warn!("could not record the web listener for the cmux link: {e}");
            None
        }
        None => None,
    };
    let bound = bound_addr.map(|a| a.to_string());
    if let (Some(addr), Some((_, token))) = (&bound, &ws) {
        let (allowed_origins, allowed_hosts, allow_insecure_network) = config
            .websocket
            .as_ref()
            .map(|w| (w.allowed_origins.clone(), w.allowed_hosts.clone(), w.allow_insecure_network))
            .unwrap_or_default();
        let token_rotated = config.websocket.as_ref().map_or(0, |w| w.token_rotated);
        // Later saves write the saved token, never this run's `--token`.
        let saved_token = config.websocket.as_ref().and_then(|w| w.token.clone());
        if token != &saved_token {
            config.web_token_override = token.clone();
        }
        config.websocket = Some(crate::config::WebSocketConfig {
            listen: addr.clone(),
            token: saved_token.or_else(|| token.clone()),
            allowed_origins,
            allowed_hosts,
            token_rotated,
            allow_insecure_network,
        });
        // The new port is this home's port from now on.
        if moved_listener && let Err(e) = config.save() {
            tracing::warn!("could not save the moved web listener: {e}");
        }
    }
    let mailbox = crate::mailbox::Mailbox::open(home().join("mailbox"))?;
    let memory_store = config.store.mode == crate::config::StoreMode::Memory;
    // A credential copied from another box (`cli/cloud_join/host_fingerprint.rs`) is marked
    // cloned and gets a new node key before WireGuard and the mesh relay read it.
    // Blocking: may wait bounded on the join lock.
    let settled = tokio::task::spawn_blocking(crate::cli::cloud_join::settle_clone_at_start)
        .await
        .unwrap_or_else(|e| Err(anyhow!("clone check task: {e}")));
    let clone_unsettled = match settled {
        Ok(crate::cli::cloud_join::CloneCheck::Cloned) => {
            tracing::warn!(
                "machine credential was copied from another machine: not used here; this machine has a new node key. Paste a new join line to join it."
            );
            false
        }
        Ok(_) => false,
        Err(e) => {
            // Copied node key (even one a leave unrecorded) not replaced: no WireGuard
            // this run rather than use the original's identity.
            let copied = crate::cli::cloud_join::copied_from_another_box();
            tracing::warn!(copied, "machine clone check failed: {e:#}");
            copied
        }
    };
    if clone_unsettled {
        tracing::warn!(
            "WireGuard transport off for this run: this home was copied from another machine"
        );
        tracing::warn!("hub carrier off for this run: this home was copied from another machine");
    }
    // Joined Linux screen sharing (`cmux_rd.rs`): pinned cmux-rd install and `linux-host
    // enable` once per version, own thread, after the clone check (copies skipped).
    if !memory_store {
        crate::cmux_rd::spawn_at_daemon_start(home());
    }
    // One mesh before Hub starts saved peers; forwards only to the WebSocket
    // listener above, tokens still required.
    let wireguard = if config.transport.wireguard && !clone_unsettled {
        let websocket =
            ws_listener.as_ref().context("WireGuard needs a WebSocket listener")?.0.local_addr()?;
        crate::wireguard::Transport::start(&config, &home(), websocket).await?
    } else {
        None
    };
    // Started before the link, the transport holds the key lock and hands it over once
    // the link serves this node key (`cmux link ensure` waits, `key_lock.rs`).
    if let Some(transport) = wireguard.clone() {
        tokio::spawn(async move {
            transport.yield_to_link(&home(), LINK_HANDOFF_EVERY, SHUTDOWN_BUDGET).await;
        });
    }
    // Migrate legacy grants once per start, including grants without a route.
    let (_, subscription_home) = crate::routes::places(&config);
    drop(tokio::task::spawn_blocking(move || {
        crate::subscription_store::migrate_legacy(&subscription_home);
    }));
    // Serve before reading metadata or logs; exact-id chat reads load on demand.
    let hub = Hub::new_loading_with_wireguard(config, store, mailbox, wireguard.clone());
    #[cfg(unix)]
    hung_holder::step("hub");
    #[cfg(unix)]
    term_backstop::attach(&hub);
    if let Some(v2) = v2.as_ref() {
        let (tee, task) = crate::hub::list_tee::start_v2_tee(hub.clone(), v2.clone());
        hub.install_v2_tee(tee);
        // Links carry the list stream only with `list` and `peers` (`link_v2.rs`).
        hub.link_v2.install(v2.clone());
        v2.hub.set_page_provider(std::sync::Arc::new(crate::hub::list_tee::V1PageProvider::new(
            hub.clone(),
        )));
        v2_tasks.spawn(task);
        // Book tee (`hub/book_tee.rs`): drain and background pass, never awaited.
        if let Some(registry) = v2.registry() {
            let (tee, task) = crate::hub::book_tee::start_book_tee(hub.clone(), registry.clone());
            hub.install_book_tee(tee);
            v2_tasks.spawn(task);
        }
    }
    // A copy's first start marks open log items stopped (`hub/clone_boot.rs`); read before any log.
    let cloned = hub.take_clone_marker(&home()).is_some();
    // Forum log (`forum.rs`): on disk unless memory store; open failure keeps posts in memory.
    // Place-mode cutoff, before answering: unpinned older chats read pinned here, newer
    // Auto (`place_pin.rs`). Some: one-time migration after store load.
    let place_migration =
        if memory_store { None } else { crate::place_pin::start(&home(), crate::store::now_ms()) };
    if !memory_store && let Err(e) = hub.open_forum(&home().join("forum")) {
        tracing::warn!("forum log unavailable, keeping posts in memory: {e:#}");
    }
    // `send --no-wait` messages (`hub/outbox.rs`): saved, resumed after restart.
    if !memory_store {
        // A copy's first start delivers none (the source does): its outbox is set aside, unread.
        if cloned {
            let path = home().join("outbox.json");
            let journal = crate::hub::outbox::journal_path(&path);
            // Journal first: an interrupted start never replays it over an empty snapshot.
            for (from, to) in
                [(journal, "outbox.journal.clone-boot"), (path, "outbox.json.clone-boot")]
            {
                if let Err(e) = crate::home_fs::rename(&from, home().join(to))
                    && e.kind() != std::io::ErrorKind::NotFound
                {
                    tracing::warn!("copied machine's outbox not set aside: {e}");
                }
            }
        }
        let pending = hub.outbox.open(&home().join("outbox.json"));
        // A delivery that ends failed bounces to its sender (`hub/dead_letters.rs`).
        hub.start_bounces();
        crate::hub::register::load_registered();
        // Even if a rename failed, a copied outbox is not ours to deliver.
        if !cloned {
            crate::server::outbox::resume(&hub, pending);
        }
        hub.watches.open(&home().join("watches.json"));
    }
    hub.start_watches();
    // A fleet hold that lifts thaws its chats (`hub/session_hold.rs`).
    hub.start_fleet_thaw();
    // config.json's join (`server/machine_enroll.rs`) starts the team relay
    // (`server/mesh_relay.rs`, on the hub for live sign-in) and the hub carrier
    // (`hub_carrier.rs`) serving relay slot and peer dials. Copies run no carrier.
    // An unfinished sign-out leave runs first: neither starts after leaving.
    let carrier = (!clone_unsettled)
        .then(|| ws_listener.as_ref().and_then(|(l, _)| l.local_addr().ok()))
        .flatten();
    crate::server::machine_enroll::start_joined_at_start(&hub, carrier).await;
    #[cfg(unix)]
    hung_holder::step("joined machines");
    // Older joins state capabilities in the background (`cli/cloud_join/self_capabilities.rs`).
    crate::cli::cloud_join::state_capabilities_at_start(&hub.scope);
    // Joined Mac serves screen shares without the app (`share_host/`).
    #[cfg(target_os = "macos")]
    crate::share_host::start(&hub.scope);
    // On Linux, cmux-rd, set up in the background (`share_host/linux.rs`).
    #[cfg(target_os = "linux")]
    if !clone_unsettled {
        crate::share_host::linux::start(&hub.scope);
    }
    // Macs allowed to approve over the peer link (`hub/mac_approvers.rs`).
    hub.person.macs.open(home().join(crate::hub::mac_approvers::FILE));
    if let Some(key) = person_key {
        // Signed daemon: key only via `_acpmux/person_enroll`; same-uid could inject one.
        if cmux_link::app_caller::signed_app_build() {
            tracing::warn!(
                "--person-key-fd ignored: a signed daemon enrolls the app by its signature"
            );
        } else if let Err(e) = hub.person.install_spawn_key(&key) {
            tracing::warn!("--person-key-fd: {e}");
        }
    }
    // Model catalog (`catalog/`): last good copy now, fetch plus public feed now and hourly.
    // `ACPMUX_CATALOG_FETCH=0`: stored/bundled only.
    let fetch_catalog = !std::env::var("ACPMUX_CATALOG_FETCH").is_ok_and(|v| v == "0");
    let fetcher: Option<std::sync::Arc<dyn crate::catalog::Fetcher>> =
        fetch_catalog.then(|| std::sync::Arc::new(crate::catalog::HttpsFetcher::current()) as _);
    hub.catalog.attach(home().join("catalog"), fetcher);
    if fetch_catalog {
        hub.catalog.attach_feed(std::sync::Arc::new(crate::catalog::feed::FeedFetcher::default()));
    }
    if fetch_catalog {
        let catalog = hub.catalog.clone();
        crate::supervise::restarting("catalog", &hub.fatal, move || catalog.clone().run());
    }
    // No prompt before folder trust (`server/trust_gate.rs`); no home fails closed.
    hub.set_trust_gate(Some(crate::trust::Paths::current().unwrap_or_else(|| {
        let none = std::path::PathBuf::from("/nonexistent/acpmux-no-home");
        crate::trust::Paths {
            claude_json: none.join(".claude.json"),
            codex_config: none.join("config.toml"),
            record: none.join("trust.json"),
            agent_home: None,
            cmux_worktrees: None,
            peer_scratch: None,
        }
    })));
    // `ACPMUX_IDLE_CHILD_SECS`: unused harness lifetime (default 120,
    // `hub::IDLE_CHILD`; 0 keeps all). Agents outlive the daemon unless opted out.
    if let Some(secs) =
        std::env::var("ACPMUX_IDLE_CHILD_SECS").ok().and_then(|v| v.parse::<u64>().ok())
    {
        hub.set_idle_child((secs > 0).then(|| std::time::Duration::from_secs(secs)));
    }
    // `ACPMUX_IDLE_POLICY=adaptive-v1`: per-chat idle (`hub/residency.rs`); else static.
    hub.set_idle_policy(crate::hub::IdlePolicyKind::parse(
        std::env::var("ACPMUX_IDLE_POLICY").ok().as_deref(),
    ));
    // `ACPMUX_PROBE_HARNESSES=a,b`: probe only these (Chief's); unset, all.
    hub.set_probe_only(Hub::probe_only_from_env(
        std::env::var("ACPMUX_PROBE_HARNESSES").ok().as_deref(),
    ));
    // Runaway guard (`hub/agent_pairs.rs`): `ACPMUX_AGENT_PAIR_GUARD=0` off;
    // `ACPMUX_AGENT_PAIR_{ALTERNATIONS,REPEATS,SIMILARITY,MAX_MESSAGES,WINDOW_SECS}` tune.
    hub.set_agent_pair_guard(crate::hub::PairGuard::from_env(|k| std::env::var(k).ok()));
    if !std::env::var("ACPMUX_AGENT_HOSTS").is_ok_and(|v| v == "0") {
        hub.enable_agent_hosts();
    }
    hub.begin_startup(login_env);
    // Pairing tickets and paired machines, hashes only (`crate::pairing`).
    hub.pairing.persist_at(home().join("pairing.json"));
    // ACP Registry and CLI health, off startup (`hub/health_view.rs`).
    hub.start_harness_checks();
    // Uploads past their age cap (`hub/file_uploads.rs`).
    hub.start_upload_sweep();
    // Session disk budgets (`hub/session_budget_watch.rs`); ACPMUX_SESSION_DISK_WATCH=0 off.
    hub.start_session_budget_watch();
    // Over-budget idle evacuation, `autoEvacuate.enabled` only (`hub/auto_evacuate.rs`).
    hub.start_auto_evacuate().await;
    #[cfg(unix)]
    hung_holder::step("auto evacuate");
    // Peer lane death told once to its starter (`hub/lane_death_watch.rs`); ACPMUX_LANE_DEATH_WATCH=0 off.
    hub.start_lane_death_watch();
    // Placed work yields to a returning owner; AutoCloud only (`hub/owner_return.rs`).
    hub.start_owner_return().await;
    #[cfg(unix)]
    hung_holder::step("owner return");
    // `dynamic` sessions yield under contention (`hub/cpu_pressure.rs`); ACPMUX_CPU_PRESSURE=off.
    hub.start_cpu_pressure();
    // Persistent host sender token for verified sends (`sender_token.rs`); failure only logs.
    if let Err(e) = crate::sender_token::ensure(&home()) {
        tracing::warn!("the host sender token: {e}");
    }
    // The pid file only explains drops (`client::closed_error`); a failed write
    // retries, never exits (`daemon/persist_retry.rs`).
    let pid_retry = {
        let (path, pid) = (home().join("daemon.pid"), std::process::id().to_string());
        persist_retry::write_or_retry("daemon.pid", move || {
            crate::config::write_atomic(&path, pid.as_bytes())
        })
    };
    // Token on the hub before the socket serves, so `_acpmux/web_token_rotate` wins.
    let ws_listener = match ws_listener {
        Some((l, token)) => {
            // `needs_token` above gave the saved listener a token.
            let token = token.map_or_else(random_token, Ok)?;
            hub.web_token.set(token.clone());
            Some((l, token))
        }
        None => None,
    };
    // Debug only: `ACPMUX_TEST_DELAY_LOCAL_APP_MS` delays LocalApp token creation (bounded).
    #[cfg(debug_assertions)]
    if let Some(ms) =
        std::env::var("ACPMUX_TEST_DELAY_LOCAL_APP_MS").ok().and_then(|v| v.parse::<u64>().ok())
    {
        tokio::time::sleep(Duration::from_millis(ms.min(5_000))).await;
    }
    // Per-launch LocalApp token (`server/local_app.rs`), bundled pane and `--allow-dev-origin`
    // only. Written before the socket serves: a pane reading `_acpmux/status` then this file
    // got no/old token and stayed remote-origin (Leo, 2026-11-12: his own Claude chat
    // refused on his own Mac). Same for the peer token.
    let local_app = if ws_listener.is_some() {
        let mut pages = vec![crate::server::AGENT_PANE_ORIGIN.to_owned()];
        // The validated `--allow-dev-origin` values (loopback http, a port).
        pages.extend(hub.config.read().await.dev_origins.iter().cloned());
        match crate::server::local_app::LocalAppAuth::create(&home(), &pages) {
            Ok(auth) => Some(std::sync::Arc::new(auth)),
            Err(e) => {
                // Without it the pane is served as remote-origin, never wrongly local.
                tracing::warn!("no LocalApp token this run: {e:#}");
                None
            }
        }
    } else {
        None
    };
    // Per-launch peer token (`server/peer_auth.rs`), read over ssh only.
    let peer = if ws_listener.is_some() {
        match crate::server::peer_auth::PeerAuth::create(&home()) {
            Ok(auth) => Some(std::sync::Arc::new(auth)),
            Err(e) => {
                // Without it a peer is served as Web, never wrongly as Peer.
                tracing::warn!("no peer token this run: {e:#}");
                None
            }
        }
    } else {
        None
    };
    // A re-bound socket replaces the listener (`daemon/socket_rebind.rs`).
    #[cfg(unix)]
    let (rebound_tx, rebound_rx) = tokio::sync::mpsc::channel(1);
    // Copies to hand a take-over start (`daemon/listener_handover.rs`).
    #[cfg(unix)]
    {
        use std::os::fd::AsFd as _;
        listener_handover::offer(
            unix_listener.as_fd(),
            ws_listener.as_ref().map(|(l, _)| l.as_fd()),
        );
    }
    #[cfg(unix)]
    let unix =
        tokio::spawn(socket_rebind::serve(hub.clone(), unix_listener, rebound_rx, v2.clone()));
    // Connections handed over (`server/conn_handover.rs`), served like accepted ones.
    #[cfg(unix)]
    if let Some(side) = taken_over.conns {
        let (hub, v2) = (hub.clone(), v2.clone());
        listener_handover::receive_connections(side, move |stream| {
            crate::server::serve_accepted(hub.clone(), stream, v2.clone());
        });
    }
    #[cfg(not(unix))]
    let unix = tokio::spawn(crate::server::serve_unix(hub.clone(), unix_listener));
    let local_app_file = local_app.as_ref().map(|a| a.path().to_owned());
    let peer_file = peer.as_ref().map(|a| a.path().to_owned());
    let carrier_file = crate::server::carrier::start(&hub, &home()).await;
    #[cfg(unix)]
    hung_holder::step("carrier");
    // Fleet channel updates within a minute (`cli/host_update_watch.rs`), default home only.
    if home() == crate::config::default_home() {
        hub.scope.spawn_until_cancelled("channel watch", crate::cli::hosts::watch_channel());
    }
    let ws_shutdown = hub.ws_shutdown.clone();
    // Opt-in `CMUX_TAILNET_CARRIER`: tailnet peers, whois-admitted (`tailnet_carrier.rs`).
    let tailnet_mode = crate::tailnet_carrier::Mode::from_env();
    if let (Some(addr), Some((_, token)), true) =
        (bound_addr, ws_listener.as_ref(), tailnet_mode != crate::tailnet_carrier::Mode::Off)
    {
        hub.scope.spawn_until_cancelled(
            "tailnet peers",
            crate::tailnet_carrier::serve_peers(
                hub.clone(),
                addr.port(),
                token.clone(),
                crate::server::WsAuth { local_app: local_app.clone(), peer: peer.clone() },
                ws_shutdown.clone(),
                tailnet_mode,
                crate::tailnet_carrier::Gate::cli(),
            ),
        );
    }
    let ws_task = ws_listener.map(|(l, token)| {
        let auth = crate::server::WsAuth { local_app, peer };
        tokio::spawn(crate::server::serve_ws_until(
            hub.clone(),
            l,
            token,
            auth,
            ws_shutdown.clone(),
        ))
    });
    let ready = serde_json::json!({
        "ready": true,
        "pid": std::process::id(),
        "socket": socket_path(),
        "listen": bound,
        "webUrl": crate::hub::web_url(&*hub.config.read().await),
    });
    gauges.mark("requests ready");
    tracing::debug!(target: HANDOFF_TIMING, "handoff timing: requests ready");
    // The web URL carries the token; the log (often a 0644 file) never does.
    tracing::info!(
        "acpmux ready pid={} socket={} listen={}",
        std::process::id(),
        socket_path().display(),
        bound.as_deref().unwrap_or("none")
    );
    #[cfg(not(unix))]
    let ctrl_c = tokio::signal::ctrl_c();
    // Orphaned app (`daemon/app_orphan.rs`), bundle read before ready. Memory store
    // without agent hosts loses chats on stop, so NIGHTLY/Release never stop (cf. `AcpmuxVersionHandoff`).
    let app_orphan = app_orphan::watch(app_orphan::keeps_chats_across_stop(&hub, memory_store));
    // Before ready: a launcher may remove the home (`daemon/home_watch.rs`). Own task, so a
    // home replaced during a signal drain is marked lost before last writes. Ends with this fn.
    let mut home_gone = tokio::spawn(home_watch::watch(
        owned_home.clone(),
        bound_socket.clone(),
        &home(),
        &socket_path(),
    ));
    #[cfg_attr(not(unix), allow(unused_mut))]
    let mut _home_watch = AbortOnDrop(home_gone.abort_handle());
    // The socket as last bound: a re-bind replaces it (`daemon/socket_rebind.rs`).
    let bound_socket = std::sync::Mutex::new(bound_socket);
    #[cfg(unix)]
    let mut rebinds = 0u32;
    // Normal stop when unused for grace or after owner app quit (`daemon/unused_exit.rs`,
    // `daemon/owner_exit.rs`); retired builds wait less (`daemon/prune.rs`).
    let mut unused = std::pin::pin!(unused_exit::unused(Arc::downgrade(&hub), memory_store));
    // Dead daemons' records, cleared periodically (`daemon/prune.rs`).
    #[cfg(unix)]
    let prune_scope = cmux_scope::Scope::new("daemon prune");
    #[cfg(unix)]
    prune_scope.spawn_until_cancelled("daemon prune", prune::every_while_running());
    // Dead masters' sockets (`ssh_master_sockets.rs`): removed on refused connect, every `EVERY`.
    #[cfg(unix)]
    prune_scope.spawn_until_cancelled("ssh master sockets", {
        let dir = home().join("run").join("ssh");
        async move {
            loop {
                let pass = dir.clone();
                let _ =
                    tokio::task::spawn_blocking(move || crate::ssh_master_sockets::sweep(&pass))
                        .await;
                tokio::time::sleep(crate::ssh_master_sockets::EVERY).await;
            }
        }
    });
    // Its home and lock, re-read during the shutdown too.
    #[cfg(unix)]
    let held_home = owned_home.clone();
    let recheck_home = move || {
        if let Some(why) = owned_home.as_ref().and_then(|owned| owned.lost()) {
            if !crate::config::home_lost() {
                tracing::warn!("shutting down: {why}");
            }
            crate::config::mark_home_lost();
        }
    };
    if let Some(fd) = opts.ready_fd {
        write_ready(fd, &ready);
    }
    // Ssh handshakes wait a turn so a big peer fan-out can't starve the first initialize/attach.
    // A minute served resets the restart delay (`daemon/restart_backoff.rs`).
    #[cfg(target_os = "linux")]
    restart_backoff::start(&hub.scope);
    // Turn count file for `host load` when busy (`turns_file.rs`).
    #[cfg(target_os = "linux")]
    hub.start_turns_file();
    {
        let peers = hub.clone();
        hub.scope.spawn_until_cancelled("peer-start-gate", async move {
            tokio::select! {
                _ = peers.wait_local_ready() => {}
                _ = tokio::time::sleep(Duration::from_secs(2)) => {}
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
            peers.start_saved_peers().await;
        });
    }
    // Debug only: `ACPMUX_TEST_HOLD_AFTER_READY_MS` holds after ready (bounded).
    #[cfg(debug_assertions)]
    if let Some(ms) =
        std::env::var("ACPMUX_TEST_HOLD_AFTER_READY_MS").ok().and_then(|v| v.parse::<u64>().ok())
    {
        tokio::time::sleep(Duration::from_millis(ms.min(5_000))).await;
    }
    #[cfg(all(unix, debug_assertions))]
    lock::fork_a_child_for_tests();
    // Profile files hot-reload (no polling); before startup work writes the config.
    hub.start_harness_watch();
    // Shutdown awaits metadata; cancelling adoption must not cancel it.
    let metadata = {
        let loading = hub.clone();
        crate::supervise::once("store load", &hub.fatal, async move {
            let _phase = gauges.phase("store load");
            loading.load_store_async().await;
        })
    };
    hub.begin_startup_work();
    let startup = {
        let (hub, fatal) = (hub.clone(), hub.fatal.clone());
        // A startup that panicked can never finish: the daemon stops for a restart.
        crate::supervise::once("startup", &fatal, async move {
            {
                let _phase = gauges.phase("wait for store");
                hub.wait_store().await;
            }
            // List order first (`list_order.rs`): early list/usage waits only for it, not
            // adoption and all logs. After ready, keeping start instant.
            {
                let _phase = gauges.phase("list order");
                let sorting = hub.clone();
                if let Err(e) = tokio::task::spawn_blocking(move || sorting.sort_list_order()).await
                {
                    tracing::error!("sorting the list order failed: {e}");
                }
            }
            // Pin older chats here once (`hub/place_migrate.rs`), beside startup: thousands
            // of pins on a busy Mac. Until done, unpinned reads pinned; a marker skips reruns.
            if let Some(cutoff) = place_migration {
                let migrating = hub.clone();
                tokio::task::spawn_blocking(move || {
                    migrating.migrate_place_modes(&home(), cutoff);
                });
            }
            #[cfg(debug_assertions)]
            test_panic_in("startup");
            // Debug only: `ACPMUX_TEST_DELAY_LOAD_LOGS_MS` delays log load/adoption (bounded).
            #[cfg(debug_assertions)]
            if let Some(ms) = std::env::var("ACPMUX_TEST_DELAY_LOAD_LOGS_MS")
                .ok()
                .and_then(|v| v.parse::<u64>().ok())
            {
                tokio::time::sleep(Duration::from_millis(ms.min(10_000))).await;
            }
            // Debug only: hold live-log/adoption to prove requests don't wait on startup.
            #[cfg(debug_assertions)]
            if std::env::var_os("ACPMUX_TEST_HOLD_STARTUP").is_some() {
                let held = tokio::task::spawn_blocking(|| {
                    crate::hub::test_hold("ACPMUX_TEST_HOLD_STARTUP")
                });
                let _ = held.await;
            }
            // Agent-start prerequisites (login env, catalog, launchers, vault) run beside chats;
            // a chat waits for them and its own adoption only (`hub/startup.rs`).
            let chats = async {
                // Surviving agents first: logs, then adoption; other logs load after or on request
                // (`hub/log_load.rs`).
                {
                    let _adopted = crate::hub::AdoptionReady(&hub.adoption_ready);
                    let _phase = gauges.phase("live chat logs");
                    hub.load_live_logs_async().await;
                    drop(_phase);
                    let _phase = gauges.phase("adopt agent hosts");
                    hub.adopt_agent_hosts().await;
                    drop(_phase);
                    let _phase = gauges.phase("settle unadopted");
                    hub.settle_unadopted().await;
                }
                {
                    let _phase = gauges.phase("recover workflows");
                    hub.recover_workflows().await;
                }
                {
                    let hub = hub.clone();
                    hub.clone().scope.spawn_until_cancelled("restore-chat-logs", async move {
                        {
                            let _phase = gauges.phase("all chat logs");
                            hub.load_logs_async().await;
                        }
                        if hub.shutting_down() {
                            return;
                        }
                        hub.finish_clone_boot(&home());
                        // Once every log is read: a pass reads only chats whose log is loaded.
                        let _worker = hub.retention_worker();
                        // A chat's sealed segments go cold as they seal (`cold_segments.rs`).
                        let _cold_segments = hub.cold_segments_worker();
                        // A chat's pack seals a segment as its log grows (`pack_as_it_grows.rs`).
                        let _packs = hub.pack_as_it_grows_worker();
                        // Archives inactive chats when set (`hub/inactive_archive.rs`).
                        hub.inactive_archive_worker();
                        // Archives and offloads done chats when set (`hub/session_lifecycle.rs`).
                        hub.lifecycle_worker();
                        // After all logs: re-arm lost deadline wakes, expire untakeable messages
                        // to senders (`hub/inbox_deadline.rs`).
                        let _deadlines = hub.inbox_deadline_worker();
                    });
                }
                // Restore chats Full-access moved off policy mode; a saved revoke may not
                // have applied (`crate::pairing`). New chats already comply (`hold_policy_mode`).
                let _phase = gauges.phase("hold policies");
                hub.hold_policies_again().await;
            };
            let (reloaded, ()) = tokio::join!(hub.prepare_spawns(), chats);
            {
                let _phase = gauges.phase("finish startup");
                hub.finish_startup_after_prepare(reloaded).await;
            }
            // Resume left moves, or explain and pause the fresh Cloud machine (`server/place_set.rs`).
            crate::server::place_set::resume(&hub);
            // Left agents with changed profiles or moved binaries restart between turns
            // (`hub/profile_respawn.rs`, `hub/stale_host_respawn.rs`).
            hub.spawn_startup_respawns();
            // Until shutdown aborts this task, on every path (a signal too).
            hub.run_after_startup().await;
        })
    };
    {
        let hub = hub.clone();
        crate::supervise::restarting("notify", &hub.fatal.clone(), move || {
            notify::notify_loop(hub.clone())
        });
    }
    let weak = Arc::downgrade(&hub);
    // A paused machine or a stopped daemon is noticed on resume (`hub/resume.rs`).
    {
        let weak = weak.clone();
        crate::supervise::restarting("resume", &hub.fatal, move || Hub::resume_loop(weak.clone()));
    }
    // Chats settle on their own by `agents.autoSettle.*` (`hub/auto_settle.rs`).
    {
        let weak = weak.clone();
        crate::supervise::restarting("auto-settle", &hub.fatal, move || {
            Hub::auto_settle_loop(weak.clone())
        });
    }
    // `presence.live` (off by default, `hub/presence_setting.rs`) gates teammate presence.
    {
        let weak = weak.clone();
        crate::supervise::restarting("presence live", &hub.fatal, move || {
            Hub::presence_live_loop(weak.clone())
        });
    }
    // Desktop sessions as chats, `agents.desktopBridge.enabled` (`hub/desktop_bridge.rs`).
    crate::supervise::restarting("desktop bridge", &hub.fatal, move || {
        Hub::desktop_bridge_loop(weak.clone())
    });
    // Wake lag (`gauges.workerLag`): blocked workers show before timeouts.
    let _worker_lag = hub.scope.spawn_until_cancelled(
        "worker-lag-canary",
        crate::gauges::worker_lag_canary(crate::gauges::worker_lag()),
    );
    // Supervised: a panic starts the loop again (`crate::supervise`).
    #[cfg(target_os = "linux")]
    {
        let hub = hub.clone();
        crate::supervise::restarting("cloud hand-off", &hub.fatal.clone(), move || {
            cloud_handoff::handoff_loop(hub.clone())
        });
    }
    // Opt-in usage uploads (`server/chats/team_audit.rs`); idle when off.
    let _usage_upload = hub.scope.spawn_until_cancelled(
        "usage-share-upload",
        crate::server::usage_upload_loop(hub.settings_changes.subscribe()),
    );
    #[cfg(target_os = "linux")]
    {
        let hub = hub.clone();
        crate::supervise::restarting("cloud activity", &hub.fatal.clone(), move || {
            cloud_activity::activity_loop(hub.clone())
        });
    }
    // Laptop Auto holder (`auto_session/laptop.rs`): one Cloud ask, then idle until Auto on.
    #[cfg(unix)]
    let _auto_session = crate::auto_session::laptop::start(hub.clone());
    // Moved executable: make-before-break swap (F9, `daemon/exe_swap.rs`).
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    let _exe_watch = hub.scope.spawn_until_cancelled("exe-swap-watch", {
        let hub = Arc::downgrade(&hub);
        async move {
            exe_watch.await;
            if let Some(hub) = hub.upgrade() {
                tracing::info!("update: exiting for launchd to start the verified replacement");
                supervision::stopping(cmux_supervise_core::StopCause::Update(
                    "launchd executable swap".into(),
                ));
                hub.restart_requested.store(true, std::sync::atomic::Ordering::SeqCst);
                hub.shutdown.notify_waiters();
                hub.shutdown.notify_one();
            }
        }
    });
    // After exec in place, reap the old image's hosts.
    #[cfg(unix)]
    let _handoff_reap = handoff::reap_inherited(inherited, &hub.scope);

    #[cfg(all(unix, feature = "tailnet"))]
    let tailnet = crate::server::tailnet_service::Service::spawn(hub.clone());
    // Store-requested restart (`Store::stop_reason`): frozen checkpoint, replay rewrites logs.
    let mut store_stop = std::pin::pin!(store_asks_to_stop(hub.clone()));
    // Only a request-initiated stop can exec in place.
    #[cfg(unix)]
    let by_request = std::sync::atomic::AtomicBool::new(false);
    let shutdown = async {
        // Each stop logs its cause.
        #[cfg(unix)]
        let mut app_orphan = std::pin::pin!(app_orphan);
        #[cfg(unix)]
        loop {
            let (term, int) = &mut stop_signals;
            tokio::select! {
                // SIGTERM means update or stop: advertise handoff (one retry, then backoff).
                _ = next_signal(term.as_mut()) => {
                    term_backstop::test_hold_unread();
                    let from = term_sender::settled().await.map(term_sender::describe);
                    match &from {
                        Some(from) => tracing::warn!("stopping: SIGTERM from {from} (a restart handoff)"),
                        None => tracing::warn!("stopping: SIGTERM (a restart handoff)"),
                    }
                    supervision::stopping(cmux_supervise_core::StopCause::Intentional(format!(
                        "SIGTERM from {}",
                        from.as_deref().unwrap_or("an unknown sender")
                    )));
                    hub.restart_requested.store(true, std::sync::atomic::Ordering::SeqCst);
                },
                _ = next_signal(int.as_mut()) => {
                    tracing::warn!("stopping: SIGINT");
                    supervision::stopping(cmux_supervise_core::StopCause::Intentional("SIGINT".into()));
                },
                _ = hub.shutdown.notified() => {
                    tracing::warn!("stopping: a client asked it to");
                    by_request.store(true, std::sync::atomic::Ordering::SeqCst);
                },
                // A restart handoff: the next start repairs what the store could not.
                () = &mut store_stop => {},
                // No app build left: agents end; quit/update keeps them (`daemon/app_orphan.rs`).
                end_agents = &mut app_orphan => {
                    if end_agents {
                        let _ = hub.end_agents_at_shutdown(Default::default());
                    }
                },
                // Normal stop, no handoff; a lost socket alone is rebound (`daemon/socket_rebind.rs`).
                Ok(lost) = &mut home_gone => match lost {
                    home_watch::Lost::Socket(why) if rebinds < socket_rebind::MAX_REBINDS => {
                        rebinds += 1;
                        match socket_rebind::rebind(held_home.as_ref(), &socket_path()).await {
                            Ok((listener, bound)) => {
                                tracing::warn!(
                                    "{why}; bound it again ({rebinds} of {})",
                                    socket_rebind::MAX_REBINDS
                                );
                                {
                                    use std::os::fd::AsFd as _;
                                    listener_handover::offer_unix(listener.as_fd());
                                }
                                let _ = rebound_tx.send(listener).await;
                                home_gone = tokio::spawn(home_watch::watch(
                                    held_home.clone(),
                                    bound.clone(),
                                    &home(),
                                    &socket_path(),
                                ));
                                _home_watch = AbortOnDrop(home_gone.abort_handle());
                                *bound_socket.lock().unwrap_or_else(PoisonError::into_inner) =
                                    bound;
                                continue;
                            }
                            Err(e) => {
                                crate::config::mark_socket_lost();
                                tracing::warn!("stopping: {why}; binding it again failed: {e:#}");
                            }
                        }
                    }
                    home_watch::Lost::Socket(why) => {
                        crate::config::mark_socket_lost();
                        tracing::warn!("stopping: {why}, after {rebinds} re-binds");
                        supervision::stopping(cmux_supervise_core::StopCause::SelfStop(why.to_string()));
                    }
                    home_watch::Lost::Stop(why) => {
                        tracing::warn!("stopping: {why}");
                        supervision::stopping(cmux_supervise_core::StopCause::SelfStop(why.to_string()));
                    }
                },
                why = &mut unused => {
                    tracing::info!("stopping: {why}");
                    supervision::stopping(cmux_supervise_core::StopCause::Intentional(why.to_string()));
                },
                // Nothing can use its agents now: they end with it, hosts and harnesses too.
                pid = &mut test_owner => {
                    tracing::warn!("stopping: its test process {pid} exited");
                    let _ = hub.end_agents_at_shutdown(Default::default());
                },
            }
            break;
        }
        #[cfg(not(unix))]
        {
            tokio::select! {
                _ = ctrl_c => {},
                _ = hub.shutdown.notified() => {},
                () = &mut store_stop => {},
                // No app build left: agents end; quit/update keeps them (`daemon/app_orphan.rs`).
                end_agents = app_orphan => {
                    if end_agents {
                        let _ = hub.end_agents_at_shutdown(Default::default());
                    }
                },
                Ok(lost) = &mut home_gone => tracing::warn!("stopping: {lost:?}"),
                why = &mut unused => tracing::info!("stopping: {why}"),
                pid = &mut test_owner => {
                    tracing::warn!("stopping: its test process {pid} exited");
                    let _ = hub.end_agents_at_shutdown(Default::default());
                },
            }
        }
    };
    // Exec restart aborts it (below).
    let unix_accept = unix.abort_handle();
    tokio::select! {
        r = unix => { r??; }
        _ = shutdown => {}
    }
    tracing::info!("shutting down");
    tracing::debug!(target: HANDOFF_TIMING, "handoff timing: stop");
    // Handed over (`daemon/listener_handover.rs`): new connects queue for the successor;
    // open ones drain (`shutdown_drain`), close 1012.
    #[cfg(unix)]
    if listener_handover::handed_to_live() {
        unix_accept.abort();
        hub.restart_requested.store(true, std::sync::atomic::Ordering::SeqCst);
        crate::vault::egress::stop_accepting();
        tracing::info!("listeners handed over: stopped accepting; the next daemon serves them");
    } else if hub.restart_requested.load(std::sync::atomic::Ordering::SeqCst)
        && !listener_keeper::hold_for_next(&home()).is_empty()
    {
        // Manager restart: `daemon/listener_keeper.rs` holds ports; egress dials queue.
        crate::vault::egress::stop_accepting();
    }
    let shutdown_started = tokio::time::Instant::now();
    // Exec-in-place is decided once (`daemon/handoff.rs`). New dials wait in the kept listener's
    // backlog; accepted ones are served; socket, pid, owner record, lock stay.
    #[cfg(unix)]
    let handing_off = handoff::confirm(by_request.load(std::sync::atomic::Ordering::SeqCst));
    #[cfg(not(unix))]
    let handing_off = false;
    if handing_off {
        unix_accept.abort();
        tracing::info!("restart: an exec in place; the listeners stay open for the next image");
    }
    // Unroute cmux-link peers first, lest a new binder of this port pass for us.
    drop(listener_record);
    // Home loss forces agent cleanup pre-fence; a handoff keeps provider retries.
    recheck_home();
    let home_lost = crate::config::home_lost();
    if home_lost {
        let _ = hub.end_agents_at_shutdown(Default::default());
    }
    // Fence continuations before drains yield.
    hub.begin_shutdown();
    // Plan fixed: agent ends add their time.
    let shutdown_deadline = shutdown_started + shutdown_budget(hub.ends_agents_at_shutdown());
    // Timers below can stall; with `start` in `acpmux.v2` a thread exits at 800 ms
    // (`daemon/stop_watchdog.rs`).
    let hard_exit = v2.as_ref().is_some_and(|v2| v2.allows_surfaces(&["start"]));
    let _hard_exit = stop_watchdog::arm(&hub, shutdown_deadline.into_std(), hard_exit);
    let shutdown_left = || shutdown_deadline.saturating_duration_since(tokio::time::Instant::now());
    // Session/transport cleanup cannot consume the writers' entire chance to drain.
    let cleanup_deadline = shutdown_deadline - Duration::from_millis(250);
    // Fence tailnet first: ingress then ends via WebSocket shutdown, not a listener failure.
    #[cfg(all(unix, feature = "tailnet"))]
    let _ = tokio::time::timeout_at(cleanup_deadline, tailnet.fence()).await;
    // Home gone (`daemon/home_watch.rs`): agents end; old paths, maybe another's, stay
    // (`config::mark_home_lost`).
    startup.abort();
    let _ = tokio::time::timeout_at(cleanup_deadline, startup).await;
    // Join ends first (no late relay); last heartbeat clears our address rows.
    let _ = tokio::time::timeout_at(
        cleanup_deadline,
        crate::server::machine_enroll::stop_at_shutdown(&hub),
    )
    .await;
    // 1012 for SIGTERM handoff, update, restart; normal close otherwise.
    let restarting = hub.restart_requested.load(std::sync::atomic::Ordering::SeqCst);
    if restarting {
        ws_shutdown.restart();
    } else {
        ws_shutdown.normal_shutdown();
    }
    let drain_deadline = std::cmp::min(
        cleanup_deadline,
        tokio::time::Instant::now() + crate::server::WS_DRAIN_BUDGET,
    );
    if tokio::time::timeout_at(drain_deadline, ws_shutdown.drained()).await.is_err() {
        tracing::warn!("websocket listeners did not drain before the shutdown deadline");
    }
    if let Some(mut task) = ws_task
        && tokio::time::timeout_at(drain_deadline, &mut task).await.is_err()
    {
        task.abort();
        let _ = tokio::time::timeout_at(cleanup_deadline, task).await;
        tracing::warn!("websocket clients did not drain before the shutdown deadline");
    }
    // After the WebSocket drain: stop and join, bounded.
    #[cfg(all(unix, feature = "tailnet"))]
    let _ = tokio::time::timeout_at(cleanup_deadline, tailnet.shutdown()).await;
    // Bridges outlive the close frames.
    if let Some(transport) = wireguard {
        transport.shutdown(cleanup_deadline).await;
    }
    // A node closes with the daemon, login kept; making the controller refuses racing starts.
    #[cfg(all(unix, feature = "tailnet"))]
    match tokio::time::timeout_at(cleanup_deadline, hub.tailnet_controller().shutdown()).await {
        Ok(Ok(())) => {}
        Ok(Err(error)) => tracing::warn!("embedded tailnet close: {error}"),
        Err(_) => tracing::warn!("embedded tailnet did not close within {SHUTDOWN_BUDGET:?}"),
    }
    hub.stop_idle_reaper();
    let cleanup_took = shutdown_started.elapsed();
    // Unlink our socket only: clients get refused, not a dying daemon.
    recheck_home();
    // Unreadable after bind: left, may be another's (unlink by path races). Off Unix: removed.
    let bound_socket = bound_socket.into_inner().unwrap_or_else(PoisonError::into_inner);
    let socket_ours = bound_socket.as_ref().map_or(!cfg!(unix), |s| s.lost().is_none());
    // Exec keeps it; failed exec removes it.
    #[cfg(unix)]
    if handing_off {
        handoff::keep_socket_ours(socket_ours);
    }
    if socket_ours && !handing_off && !socket_handed() {
        // The home watch runs on through the shutdown: this removal is not a loss.
        home_watch::release_socket();
        let _ = crate::home_fs::remove_file(socket_path());
    }
    // Agents kept for the successor; timeout = kept.
    let mut sessions = {
        let hub = hub.clone();
        exit_tasks.spawn_named("shutdown-sessions", async move {
            // Signals may hit mid-load: snapshot sessions first.
            let _ = metadata.await;
            tracing::debug!(target: HANDOFF_TIMING, "handoff timing: stop has the index");
            if restarting {
                hub.shutdown_for_handoff(true).await
            } else {
                hub.shutdown_for_handoff(false).await
            }
        })
    };
    let mut unfinished_sessions = None;
    let sessions_started = tokio::time::Instant::now();
    if !matches!(tokio::time::timeout_at(cleanup_deadline, &mut sessions).await, Ok(Ok(_))) {
        sessions.abort();
        unfinished_sessions = Some(sessions);
        tracing::warn!("agents did not stop within {SHUTDOWN_BUDGET:?}; exiting anyway");
        // Persistence still runs below, even when session cleanup used its whole grace.
    }
    let sessions_took = sessions_started.elapsed();
    // A take-over that asks gets stateless connections (`server/conn_handover.rs`): readers stop,
    // what was read is answered, sockets move. Precedes the drain.
    #[cfg(unix)]
    if listener_handover::takes_connections() {
        let parked = crate::server::conn_handover::park();
        let moved = listener_handover::hand_connections(parked).await;
        tracing::info!(moved, "handed the connections that hold no state to the next daemon");
    }
    // In-flight requests get "restarting", bounded (`server/shutdown_drain.rs`).
    crate::server::shutdown_drain::drain_in_flight(&hub, cleanup_deadline).await;
    // Hub tasks: cancel, join (`hub/shutdown.rs`).
    hub.close_owned_tasks_until(cleanup_deadline).await;
    let persistence_started = tokio::time::Instant::now();
    let (cleanup_done, cleanup_finished) = tokio::sync::oneshot::channel::<()>();
    let mut persistence = {
        let hub = hub.clone();
        exit_tasks.spawn_named("shutdown-persistence", async move {
            // Abort is cooperative: a final write may run; don't seal or unlock first.
            if let Some(sessions) = unfinished_sessions {
                let _ = sessions.await;
            }
            hub.persist_for_handoff(shutdown_deadline).await;
            // Remove PID/token before a successor locks and reuses the names.
            let _ = cleanup_finished.await;
            // Hold lock and hub while a store fence writes, past timeouts; exec keeps the lock
            // (`daemon/handoff.rs`).
            #[cfg(unix)]
            if handing_off {
                handoff::keep_lock(_lock_file);
            } else {
                drop(_lock_file);
            }
            #[cfg(not(unix))]
            drop(_lock_file);
        })
    };
    // Joined so no retry restores it.
    if let Some(retry) = pid_retry {
        retry.abort();
        let _ = tokio::time::timeout_at(shutdown_deadline, retry).await;
    }
    recheck_home();
    if !crate::config::home_lost() {
        // Exec keeps pid file and owner record; `supervision::start` claims a new epoch.
        if !handing_off {
            supervision::finish(&home(), exit_status());
            let _ = crate::home_fs::remove_file(home().join("daemon.pid"));
        }
        for file in [local_app_file, peer_file, carrier_file].into_iter().flatten() {
            let _ = crate::home_fs::remove_file(file);
        }
    }
    // A stop signal sent mid-restart went unread; checked once here, it turns the exec into
    // an exit (`daemon/handoff.rs`).
    #[cfg(unix)]
    if handing_off {
        let (term, int) = &mut stop_signals;
        let came = tokio::select! {
            biased;
            _ = next_signal(term.as_mut()) => true,
            _ = next_signal(int.as_mut()) => true,
            () = std::future::ready(()) => false,
        };
        if came {
            handoff::signalled();
        }
    }
    // The carrier's registration last, as when the start held it to the end.
    crate::server::machine_enroll::stop_carrier(&hub);
    // Usage counts are written lazily; flush the last here.
    let _ = tokio::time::timeout(
        shutdown_left(),
        tokio::task::spawn_blocking(cmux_usage_patterns::flush),
    )
    .await;
    let _ = cleanup_done.send(());
    // CLI exit would cut writers mid-write (transcript, metadata, ledger, audit): they finish,
    // past the deadline, home locked (Codex review of #42296).
    if tokio::time::timeout_at(shutdown_deadline, &mut persistence).await.is_err() {
        tracing::warn!(
            "persistence still draining at the shutdown deadline; waiting for it with the home locked"
        );
        let _ = persistence.await;
    }
    // Handover dark time (successor binds now).
    let took = shutdown_started.elapsed();
    let phases = format!(
        "shutdown took {} ms: cleanup {} ms, agents {} ms, persistence and release {} ms",
        took.as_millis(),
        cleanup_took.as_millis(),
        sessions_took.as_millis(),
        persistence_started.elapsed().as_millis(),
    );
    if took > shutdown_budget(hub.ends_agents_at_shutdown()) {
        tracing::warn!("{phases}");
    } else {
        tracing::info!("{phases}");
    }
    tracing::info!("stopped");
    Ok(())
}

/// Fallback for a detached daemon that never binds; lock holders check liveness.
// timeout: never-ready child returns.
pub(crate) const START_BUDGET: Duration = Duration::from_secs(8);

/// Test-only bound: dead-socket failures stay prompt.
// timeout: test-only fast-failure assertion.
#[doc(hidden)]
pub const HANDOVER_BUDGET: Duration = Duration::from_secs(20);

/// Exit bound: agents, stop/kill waits, margin.
pub const EXIT_BUDGET: Duration = SHUTDOWN_BUDGET
    .saturating_add(crate::hub::AGENT_END_BUDGET)
    .saturating_add(Duration::from_secs(8));

/// True if the lock frees within [`EXIT_BUDGET`].
pub async fn wait_for_exit() -> bool {
    // timeout: a crashed supervisor may hold the lock forever.
    wait_for_lock_release_with_budget(home().join("daemon.lock"), Some(EXIT_BUDGET)).await
}

pub(crate) use lock::Exited;

/// Wait ≤ [`EXIT_BUDGET`] for `old` to exit: lock freed, or it died with a successor locked.
pub(crate) async fn wait_for_exit_of(old: Option<u32>) -> Exited {
    lock::wait_for_exit_of(home().join("daemon.lock"), old, EXIT_BUDGET).await
}

#[cfg(all(test, unix))]
#[path = "daemon/state_file_tests.rs"]
mod state_file_tests;

/// Use the same home classification for initial launch and CLI restart.
pub(crate) fn uses_shared_home() -> bool {
    is_shared_home(&home())
}

/// Whether `home` is the shared daemon's home (`~/.acpmux`).
pub(crate) fn is_shared_home(home: &std::path::Path) -> bool {
    dirs::home_dir().map(|h| h.join(".acpmux")).as_deref() == Some(home)
}

/// None when `acpmux.v2` is empty; a chat registry only with `books` set and a disk store.
pub(crate) fn v2_handle(config: &Config) -> Option<std::sync::Arc<acpmux_core::life::V2>> {
    if config.acpmux_v2.is_empty() {
        return None;
    }
    let (hub, writer) = acpmux_core::hub::Hub::new(acpmux_book::index::SummaryIndex::new());
    let surfaces: std::collections::HashSet<String> =
        config.acpmux_v2.enabled().into_iter().map(str::to_owned).collect();
    let books = surfaces.contains("books") && config.store.mode != crate::config::StoreMode::Memory;
    let v2 = acpmux_core::life::V2::with_surfaces(hub, writer, surfaces);
    let v2 = if books { v2.with_registry(acpmux_core::registry::Registry::new()) } else { v2 };
    Some(std::sync::Arc::new(v2))
}

#[cfg(test)]
mod keeps_chats_tests;
