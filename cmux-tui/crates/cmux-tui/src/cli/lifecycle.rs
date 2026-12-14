use std::io::{BufRead, BufReader, Read, Write};
use std::time::{Duration, Instant};

use cmux_tui_core::platform::transport;
use serde_json::{Value, json};

use super::{GlobalArgs, OutputMode};
use crate::local_owner::CarriedLaunch;
use cmux_json::JsonSet as _;

const RESPONSE_LIMIT: usize = 16 * 1024 * 1024;

#[derive(Clone, Debug)]
pub(super) struct ServerPlan {
    pub action: ServerAction,
    pub session: Option<String>,
}

#[derive(Clone, Debug)]
pub(super) enum ServerAction {
    Status,
    Stats,
    /// `terminal_reap_grace` reaches only an owner this call spawns; a
    /// running owner keeps the grace it was started with.
    Ensure {
        terminal_reap_grace: Option<Duration>,
        /// Test harnesses: the spawned owner ends with this pid (`local_owner::exit_with`).
        exit_with_pid: Option<crate::local_owner::ExitWith>,
        /// Private app contract (P8 3b-2): read the app's install key from
        /// stdin and hand it to an owner this call spawns.
        install_key_stdin: bool,
        /// Private app contract (cx-n3bs): while the owner restores, print
        /// one `{"progress":"restoring",...}` JSON line per progress interval
        /// on stdout before the result, so the app bounds its wait by
        /// progress instead of a fixed timeout.
        progress: bool,
        /// Private app contract (cx-hnmbt.2): an owner this call spawns
        /// opens its loopback WebSocket listener (`--ws-loopback`).
        websocket: Option<crate::local_owner::EnsureWebSocket>,
        /// Private app contract (cx-jniyz, the app's "Restart cmux-tui"):
        /// first stop an owner that accepts but does not answer `identify`
        /// (`local_owner::replace_if_unresponsive`), then ensure as usual.
        replace_unresponsive: bool,
        /// Private app contract (RFD 0082 path 4, the app's version
        /// handoff): spawn an owner that takes the session over warm from
        /// this `PID:GENERATION` owner (`--take-over-from`), which the app
        /// did not stop.
        take_over_from: Option<String>,
    },
    Stop {
        force: bool,
        end_terminals: bool,
        /// How long to wait for an owner that still restores its session
        /// (`--restore-wait-seconds`, default `local_owner::RESTORE_DEADLINE`).
        restore_wait: Duration,
        /// `--if-idle`: stop only while no other client is connected and no
        /// terminal is live (`daemon-stop-if-idle-v1`); else exit 1 and say
        /// what uses the daemon. An owner without the capability keeps
        /// running and the stop exits 4.
        if_idle: bool,
    },
    /// The daemon swap (HQ#7149 R4): stop the owner as an update hands it off
    /// (its terminal hosts live on), wait for it to exit, then ensure an owner
    /// from this binary, which adopts them. A daemon edit reaches the running
    /// session with every terminal kept. Starts an owner when none runs.
    Restart {
        force: bool,
        restore_wait: Duration,
    },
    ReloadConfig,
    /// cx-ossub: rewrite the session's registry into a compact file with
    /// incremental auto-vacuum while no owner runs (refused while one does).
    /// Needs an explicit `--session`; `--state-dir` overrides the default
    /// state root (`CMUX_TUI_STATE_DIR` or the platform default).
    CompactRegistry {
        state_dir: Option<std::path::PathBuf>,
    },
    /// Private app contract: before an update hands the running owner off,
    /// the new build folds what its first start would (the agent roster at a
    /// new reducer version) into a side file beside the registry, read-only
    /// and beside the owner, which keeps serving. The new owner adopts it.
    /// Needs an explicit `--session`; `--state-dir` as for compact-registry.
    PremigrateRegistry {
        state_dir: Option<std::path::PathBuf>,
        max_duration: Option<Duration>,
    },
}

pub(super) fn run(mut global: GlobalArgs, plan: ServerPlan) -> i32 {
    if global.machine.is_some() {
        return usage_error(
            crate::localization::catalog().local_server.machine_not_supported,
            global.output,
        );
    }
    if let Some(session) = plan.session {
        if global.session.as_deref().is_some_and(|global| global != session) {
            return usage_error(
                crate::localization::catalog().local_server.session_conflict,
                global.output,
            );
        }
        global.session = Some(session);
    }
    if let Some(session) = global.session.as_deref()
        && !valid_session_name(session)
    {
        return usage_error(
            crate::localization::catalog().machine_agent.invalid_session,
            global.output,
        );
    }
    let expected_session = global.session.clone();
    if let ServerAction::CompactRegistry { state_dir } = plan.action {
        return run_compact_registry(expected_session, state_dir, global.output);
    }
    if let ServerAction::PremigrateRegistry { state_dir, max_duration } = plan.action {
        return run_premigrate_registry(expected_session, state_dir, max_duration, global.output);
    }
    let (socket, socket_is_derived) = match super::wire::resolve_socket_with_origin(&global) {
        Ok(resolved) => resolved,
        Err(error) => {
            // The resolver's typed refusal passes through unchanged.
            let failure = super::wire::resolve_failure(&error);
            if failure["code"] == "socket.no_daemon" {
                return super::wire::print_local_error(
                    &failure,
                    global.output,
                    super::wire::RESOLVE_FAILURE_EXIT,
                );
            }
            if let Some(session) = global.session.as_deref()
                && cmux_tui_core::server::validate_session_name(session).is_err()
            {
                return local_error_with_details(
                    "usage.invalid",
                    crate::localization::catalog().local_server.invalid_session,
                    json!({"reason": "invalid_session"}),
                    global.output,
                    2,
                );
            }
            return local_error_with_details(
                "server.unavailable",
                crate::localization::catalog().local_server.connect_failed,
                json!({"reason": "socket_path_unavailable"}),
                global.output,
                3,
            );
        }
    };
    let socket_output = socket.to_string_lossy().into_owned();
    if let ServerAction::Ensure {
        terminal_reap_grace,
        exit_with_pid,
        install_key_stdin,
        progress,
        websocket,
        replace_unresponsive,
        take_over_from,
    } = plan.action
    {
        // Read before anything else: stdin is the app's pipe, never argv/env.
        let install_key = match install_key_stdin.then(read_install_key_from_stdin).transpose() {
            Ok(key) => key,
            Err(_) => {
                let message = crate::localization::catalog().local_server.install_key_invalid;
                return local_error("server.install_key_invalid", message, global.output, 1);
            }
        };
        return run_ensure(
            expected_session,
            (terminal_reap_grace, exit_with_pid),
            install_key,
            (socket, socket_is_derived),
            (progress, replace_unresponsive),
            (websocket, None, take_over_from),
            global.output,
        );
    }
    // A restart is a stop that keeps the terminals, then an ensure.
    let restart = matches!(plan.action, ServerAction::Restart { .. });
    let action = match plan.action {
        ServerAction::Restart { force, restore_wait } => {
            ServerAction::Stop { force, end_terminals: false, restore_wait, if_idle: false }
        }
        action => action,
    };
    // The new owner takes the stopped owner's session (its `identify`), so a
    // restart by `--socket` alone never starts a "main" owner beside it.
    // It starts with the stopped owner's launch flags and environment.
    let ensure_after_stop = |session: Option<String>, stopped: Option<Stopped>| {
        run_ensure(
            session,
            (None, None),
            None,
            (socket.clone(), socket_is_derived),
            (false, false),
            (None, stopped, None),
            global.output,
        )
    };
    if let ServerAction::Stop { force, end_terminals, restore_wait, if_idle } = action {
        let stop = StopWait {
            socket: &socket,
            socket_is_derived,
            session: expected_session.as_deref(),
            limit: restore_wait,
            retry_flags: (force, end_terminals, if_idle),
            restart,
            output: global.output,
        };
        if let Err(exit_code) = stop.wait_for_restore() {
            return exit_code;
        }
    }
    // A session that is starting, being replaced, or restoring answers in a
    // moment: wait for it here instead of telling the person to run the
    // command again. Only the connect and `identify` repeat, and neither
    // changes anything in the session.
    let mut patience =
        cmux_tui_core::retry::Patience::new("the cmux session to start", LIFECYCLE_CONNECT_WAIT);
    // Set once an owner answered on the socket and then went away: the next
    // owner binds it in a moment, so a missing listener is worth waiting for.
    let mut owner_seen = false;
    let (mut connection, identity, deadline) = loop {
        let stream = match cmux_tui_core::server::connect_session_socket(&socket, socket_is_derived)
        {
            Ok(stream) => stream,
            Err(error) if restart && is_absent(&error) => {
                return ensure_after_stop(expected_session, None);
            }
            Err(error) if matches!(action, ServerAction::Stop { .. }) && is_absent(&error) => {
                // A start lock an earlier owner left goes too.
                let removed = remove_start_lock(&socket);
                return print_success(
                    json!({
                        "status":"not_running",
                        "session":expected_session,
                        "socket":socket_output,
                        "removed":removed,
                        "message":crate::localization::catalog().local_server.not_running,
                    }),
                    global.output,
                );
            }
            Err(error) => {
                if (connect_may_pass_later(&error) || (owner_seen && is_absent(&error)))
                    && patience.sleep(None)
                {
                    continue;
                }
                return local_error(
                    "server.unavailable",
                    crate::localization::catalog().local_server.connect_failed,
                    global.output,
                    3,
                );
            }
        };
        let mut connection = BufReader::new(stream);
        let deadline = Instant::now() + Duration::from_secs(10);
        // `restore_progress`: an owner still restoring answers it at once
        // (`lifecycle_ready: false` with its restore phase) instead of parking
        // the request until the restore ends, which read as a busy session.
        let request = json!({"id":1,"cmd":"identify","restore_progress":true});
        let identity = match exchange(&mut connection, request, deadline) {
            Ok(identity) => identity,
            // A timeout is a busy session, not a foreign one: say so, or the
            // reader restarts a healthy session with another build.
            Err(ExchangeError::Timeout) => {
                return local_error(
                    "server.busy",
                    crate::localization::catalog().local_server.identity_timeout,
                    global.output,
                    3,
                );
            }
            // The owner closed the connection before it answered (it is
            // stopping for a restart, or still binding): ask the next one.
            Err(ExchangeError::Closed | ExchangeError::Transport) => {
                owner_seen = true;
                if patience.sleep(None) {
                    continue;
                }
                return local_error(
                    "server.unavailable",
                    crate::localization::catalog().local_server.communication_failed,
                    global.output,
                    3,
                );
            }
            Err(_) => {
                return local_error(
                    "server.identity_failed",
                    crate::localization::catalog().local_server.identity_failed,
                    global.output,
                    3,
                );
            }
        };
        if identity.get("app").and_then(Value::as_str) == Some("cmux-tui")
            && identity.get("lifecycle_ready") == Some(&Value::Bool(false))
        {
            // Still starting: it takes lifecycle commands once it is ready.
            if patience.sleep(None) {
                continue;
            }
            let message = crate::localization::catalog().local_server.starting;
            // Still retryable for a program that can wait longer.
            let mut details = json!({"reason":"starting"});
            if let Some(restore) = identity.get("restore")
                && let Some(object) = details.as_object_mut()
            {
                object.insert("restore".to_owned(), restore.clone());
            }
            let error = json!({"code":"server.unavailable","message":message,"details":details,"retryable":true});
            return super::wire::print_local_error(&error, global.output, 3);
        }
        break (connection, identity, deadline);
    };
    if identity["app"] != "cmux-tui" {
        return local_error(
            "server.wrong_owner",
            crate::localization::catalog().local_server.wrong_owner,
            global.output,
            1,
        );
    }
    match identity.get("lifecycle_ready") {
        Some(Value::Bool(_)) | None => {}
        Some(_) => {
            return local_error(
                "server.invalid_identity",
                crate::localization::catalog().local_server.invalid_identity,
                global.output,
                3,
            );
        }
    }
    let actual_session = identity["session"].as_str().unwrap_or_default();
    if actual_session.is_empty() {
        return local_error(
            "server.invalid_identity",
            crate::localization::catalog().local_server.invalid_identity,
            global.output,
            3,
        );
    }
    let Some(pid) = identity["pid"].as_u64().and_then(|pid| u32::try_from(pid).ok()) else {
        return local_error(
            "server.invalid_identity",
            crate::localization::catalog().local_server.invalid_identity,
            global.output,
            3,
        );
    };
    let Some(generation) = identity["generation"].as_str().filter(|value| !value.is_empty()) else {
        return local_error(
            "server.invalid_identity",
            crate::localization::catalog().local_server.invalid_identity,
            global.output,
            3,
        );
    };
    if expected_session.as_deref().is_some_and(|expected| actual_session != expected) {
        return local_error(
            "server.different_session",
            crate::localization::catalog().local_server.different_session,
            global.output,
            1,
        );
    }

    match action {
        ServerAction::Ensure { .. }
        | ServerAction::CompactRegistry { .. }
        | ServerAction::PremigrateRegistry { .. }
        | ServerAction::Restart { .. } => {
            unreachable!(
                "ensure, compact-registry, premigrate-registry and restart return before the \
                 lifecycle exchange"
            )
        }
        // A wedged owner answers identify, but serves no workspace change: the
        // app runs `server status` first and ensures only when it fails, so
        // say it is not running and the app's ensure replaces it (#32621).
        ServerAction::Status
            if cmux_tui_core::server::connect_session_socket(&socket, socket_is_derived)
                .is_ok_and(|stream| crate::local_owner::is_wedged(stream, None)) =>
        {
            local_error(
                "server.wedged",
                crate::localization::catalog().local_server.wedged,
                global.output,
                3,
            )
        }
        ServerAction::Status => print_success(
            json!({
                "status":"running",
                "session":actual_session,
                "socket":socket_output,
                "pid":pid,
                "generation":generation,
                "message":crate::localization::catalog().local_server.running,
                "screen_detection":crate::screen_detection_status::of_daemon(&identity),
            }),
            global.output,
        ),
        ServerAction::Stats => {
            let supports_stats = identity
                .get("capabilities")
                .and_then(Value::as_array)
                .is_some_and(|capabilities| {
                    capabilities.iter().any(|capability| capability == "server-stats-v1")
                });
            match exchange(&mut connection, json!({"id":2,"cmd":"server-stats"}), deadline) {
                Ok(stats) => print_success(stats, global.output),
                Err(ExchangeError::Rejected(_error)) if !supports_stats => local_error(
                    "server.stats_unsupported",
                    crate::localization::catalog().local_server.stats_unsupported,
                    global.output,
                    1,
                ),
                Err(ExchangeError::Rejected(error)) => local_error_with_details(
                    "server.stats_rejected",
                    &error,
                    json!({"error":error}),
                    global.output,
                    1,
                ),
                Err(_) => local_error(
                    "server.stats_failed",
                    crate::localization::catalog().local_server.communication_failed,
                    global.output,
                    3,
                ),
            }
        }
        ServerAction::ReloadConfig => {
            let result =
                match exchange(&mut connection, json!({"id":2,"cmd":"reload-config"}), deadline) {
                    Ok(result) => result,
                    Err(ExchangeError::Rejected(_)) => {
                        return local_error(
                            "server.reload_failed",
                            crate::localization::catalog().local_server.reload_rejected,
                            global.output,
                            1,
                        );
                    }
                    Err(_) => {
                        return local_error(
                            "server.reload_failed",
                            crate::localization::catalog().local_server.communication_failed,
                            global.output,
                            3,
                        );
                    }
                };
            if result.get("reloaded").and_then(Value::as_bool) != Some(true) {
                return local_error(
                    "server.invalid_response",
                    crate::localization::catalog().local_server.invalid_response,
                    global.output,
                    3,
                );
            };
            print_success(
                json!({
                    "reloaded":true,
                    "session":actual_session,
                    "warnings":result.get("warnings").and_then(Value::as_array).cloned().unwrap_or_default(),
                    "message":crate::localization::catalog().local_server.reloaded,
                }),
                global.output,
            )
        }
        ServerAction::Stop { force, end_terminals, if_idle, .. } => {
            // An owner without `if_idle` ignores the field and stops however
            // busy it is: it keeps running instead (the Rex docs' exit 4).
            if if_idle
                && !identity.get("capabilities").and_then(Value::as_array).is_some_and(|values| {
                    values.iter().any(|value| value == "daemon-stop-if-idle-v1")
                })
            {
                return local_error(
                    "server.if_idle_unsupported",
                    &super::fix_command::refused_with_fix(
                        crate::localization::catalog().local_server.if_idle_unsupported,
                        &super::fix_command::this_cli(),
                        std::path::Path::new(&socket_output),
                    ),
                    global.output,
                    4,
                );
            }
            if end_terminals
                && !identity["capabilities"]
                    .as_array()
                    .is_some_and(|values| values.iter().any(|value| value == "terminal-reap-v1"))
            {
                return local_error(
                    "server.end_terminals_unsupported",
                    &super::fix_command::refused_with_fix(
                        crate::localization::catalog().local_server.end_terminals_unsupported,
                        &super::fix_command::this_cli(),
                        std::path::Path::new(&socket_output),
                    ),
                    global.output,
                    1,
                );
            }
            // Ending hosts waits for each one to exit, so allow more time.
            let deadline =
                if end_terminals { Instant::now() + Duration::from_secs(120) } else { deadline };
            if force
                && !identity.get("capabilities").and_then(Value::as_array).is_some_and(|values| {
                    values.iter().any(|value| value == "daemon-handoff-force-v1")
                })
            {
                return local_error(
                    "server.force_unsupported",
                    &super::fix_command::refused_with_fix(
                        crate::localization::catalog().local_server.force_unsupported,
                        &super::fix_command::this_cli(),
                        std::path::Path::new(&socket_output),
                    ),
                    global.output,
                    1,
                );
            }
            // A restart of an owner that hands over warm sends no stop: the
            // new owner asks for the listener and the session itself and
            // views resume where they were (RFD 0082 path 4). Older owners
            // and `--force` stop first and the new owner restores.
            if restart && !force && supports(&identity, DAEMON_TAKEOVER_CAPABILITY) {
                let stopped = Stopped {
                    pid,
                    launch: CarriedLaunch::of_owner(pid),
                    take_over_from: Some(format!("{pid}:{generation}")),
                };
                drop(connection);
                return ensure_after_stop(Some(actual_session.to_owned()), Some(stopped));
            }
            // Read while the old owner still runs: the new one repeats it.
            let launch = restart.then(|| CarriedLaunch::of_owner(pid));
            let mut request = json!({
                "id":2,
                "cmd":"shutdown-daemon",
                "pid":pid,
                "generation":generation,
                "force":force,
                "end_terminals":end_terminals,
                // An attached TUI reconnects after a restart and exits
                // after a stop (the daemon repeats it on its notice).
                "restart":restart,
            });
            if if_idle {
                request.set("if_idle", json!(true));
            }
            let reply = match exchange_reply(&mut connection, request, deadline) {
                // A busy daemon refused the stop and keeps serving: say
                // what uses it (exit 1, as the Rex docs' `--if-idle`).
                Ok(reply)
                    if reply.get("ok") != Some(&Value::Bool(true))
                        && reply.get("error_code").and_then(Value::as_str)
                            == Some("daemon_busy") =>
                {
                    return local_error_with_details(
                        "server.in_use",
                        reply
                            .get("error")
                            .and_then(Value::as_str)
                            .unwrap_or("the daemon is in use"),
                        reply.get("error_details").cloned().unwrap_or(Value::Null),
                        global.output,
                        1,
                    );
                }
                Ok(reply) => reply_result(reply),
                Err(error) => Err(error),
            };
            let result = match reply {
                Ok(result) => result,
                Err(ExchangeError::Rejected(_)) => {
                    return local_error(
                        "server.stop_failed",
                        crate::localization::catalog().local_server.stop_rejected,
                        global.output,
                        1,
                    );
                }
                Err(_) => {
                    return local_error(
                        "server.stop_failed",
                        crate::localization::catalog().local_server.communication_failed,
                        global.output,
                        3,
                    );
                }
            };
            if result["accepted"] != true {
                return local_error(
                    "server.invalid_response",
                    crate::localization::catalog().local_server.invalid_response,
                    global.output,
                    3,
                );
            }
            if let Err(message) = wait_for_close(&mut connection, deadline) {
                return local_error("server.stop_incomplete", &message, global.output, 3);
            }
            if let Some(launch) = launch {
                // The old owner closes its socket before it exits; the new
                // owner starts once the old process is gone.
                if let Err(message) = wait_for_exit(pid, Instant::now() + Duration::from_secs(10)) {
                    return local_error("server.stop_incomplete", &message, global.output, 3);
                }
                let stopped = Stopped { pid, launch, take_over_from: None };
                return ensure_after_stop(Some(actual_session.to_owned()), Some(stopped));
            }
            // A running owner never holds the start lock (only a bind does),
            // and the owner already closed its socket: remove the lock now.
            // No pid wait: a parent that has not reaped the owner keeps a
            // zombie, and kill(pid, 0) succeeds for a zombie.
            let removed = remove_start_lock(&socket);
            let mut stopped = json!({
                "status":"stopped",
                "accepted":true,
                "session":actual_session,
                "pid":pid,
                "generation":generation,
                "ended_terminals":result["ended_terminals"].as_u64(),
                "removed":removed,
                "message":if end_terminals {
                    crate::localization::catalog().local_server.stopped_terminals_ended
                } else {
                    crate::localization::catalog().local_server.stopped
                },
            });
            // Every terminal ended, so nothing is left to resume: the
            // terminal and resume state goes too, and every other store of
            // the session stays. A plain stop keeps it (`agent resume`
            // needs it). The owner names its directory only when it ended
            // every terminal without keeping the layout.
            if let (true, Some(session_dir), Some(fields)) = (
                end_terminals,
                result.get("session_dir").and_then(Value::as_str),
                stopped.as_object_mut(),
            ) {
                fields.extend(super::command::end_stopped_terminal_state(
                    actual_session,
                    std::path::Path::new(session_dir),
                    Instant::now() + Duration::from_secs(10),
                ));
            }
            print_success(stopped, global.output)
        }
    }
}

/// What a stop knows of an owner that is not ready yet.
#[derive(Clone, Copy)]
enum RestorePhase {
    /// The owner restores its session (registry, terminal hosts): it says so
    /// in its identity (`restore`), or (an older owner) holds the connection
    /// unanswered, as one too busy to answer does.
    Restoring,
    /// The owner answered `lifecycle_ready: false` (its pid when it said):
    /// it restored and finishes its startup, and refuses `shutdown-daemon`.
    Starting(Option<u64>),
}

impl RestorePhase {
    fn name(self) -> &'static str {
        match self {
            Self::Restoring => "restoring",
            Self::Starting(_) => "starting",
        }
    }

    fn starting(self) -> bool {
        matches!(self, Self::Starting(_))
    }

    fn pid(self) -> Option<u64> {
        match self {
            Self::Restoring => None,
            Self::Starting(pid) => pid,
        }
    }
}

/// `server stop`'s wait for an owner that is still restoring.
///
/// Since d674e3164cc (cx-n3bs) an owner binds its socket before it restores
/// its session and holds every connection unanswered until the restore
/// ends; then `identify` says `lifecycle_ready: false` until its startup
/// ends, and `shutdown-daemon` is refused until then. A stop that met such
/// an owner used to give up after its 10 s identify deadline (or at once on
/// `lifecycle_ready: false`), so a stop during a slow restore never stopped
/// the owner. The stop now waits up to `limit`: by default the 2 minutes
/// `server ensure` gives a live owner's restore (`RESTORE_DEADLINE`, the
/// restore's own bound on the client side), so a stop never gives up on an
/// owner an ensure would still wait for.
struct StopWait<'a> {
    socket: &'a std::path::Path,
    socket_is_derived: bool,
    session: Option<&'a str>,
    limit: Duration,
    /// `--force`, `--end-terminals` and `--if-idle`, repeated in the retry
    /// command.
    retry_flags: (bool, bool, bool),
    /// A `server restart`'s stop: the retry command restarts, never only stops.
    restart: bool,
    output: OutputMode,
}

/// How long one read waits before the stop checks its bound and its
/// progress report again.
const STOP_WAIT_SLICE: Duration = Duration::from_secs(1);

/// The pause before a stop asks an owner that said `lifecycle_ready: false`
/// again. The socket has no readiness event for a client that did not start
/// the owner (`local_owner` polls the same way), so the stop re-asks.
const STOP_POLL_INTERVAL: Duration = Duration::from_millis(50);

impl StopWait<'_> {
    /// Returns once the owner on the socket is ready (or gone, or answers
    /// in a way the lifecycle exchange reports itself); `Err` with the exit
    /// code once it printed why the stop gives up.
    fn wait_for_restore(&self) -> Result<(), i32> {
        let started = Instant::now();
        let deadline = started + self.limit;
        let mut reported: Option<Instant> = None;
        let mut connects = 0_u32;
        'connect: loop {
            connects += 1;
            if connects > 1 {
                // A connection closed under the wait: past the bound, or for
                // an owner that keeps closing, the lifecycle exchange reports
                // what the socket does now.
                if Instant::now() >= deadline {
                    return Ok(());
                }
                std::thread::sleep(STOP_POLL_INTERVAL);
            }
            let Ok(stream) =
                cmux_tui_core::server::connect_session_socket(self.socket, self.socket_is_derived)
            else {
                // Absent or unreachable: the lifecycle exchange reports it.
                return Ok(());
            };
            let mut connection = BufReader::new(stream);
            let mut id = 0_u64;
            loop {
                id += 1;
                let request = json!({
                    "id": format!("stop-wait-{id}"),
                    "cmd": "identify",
                    "restore_progress": true,
                });
                let sent = writeln!(connection.get_mut(), "{request}")
                    .and_then(|()| connection.get_mut().flush());
                if sent.is_err() {
                    // A parked connection the owner dropped (its park cap)
                    // or an owner that exited: ask again on a new one.
                    continue 'connect;
                }
                let phase = loop {
                    let slice = deadline.max(Instant::now() + STOP_POLL_INTERVAL);
                    let slice = slice.min(Instant::now() + STOP_WAIT_SLICE);
                    match read_reply(&mut connection, &request["id"], slice) {
                        Ok(identity) => match identity.get("lifecycle_ready") {
                            // The owner answers while it restores (restoring.rs).
                            Some(Value::Bool(false)) if identity.get("restore").is_some() => {
                                break RestorePhase::Restoring;
                            }
                            Some(Value::Bool(false)) => {
                                break RestorePhase::Starting(
                                    identity.get("pid").and_then(Value::as_u64),
                                );
                            }
                            _ => return Ok(()),
                        },
                        Err(ExchangeError::Timeout) => {}
                        Err(ExchangeError::Closed | ExchangeError::Transport) => {
                            continue 'connect;
                        }
                        // A refused or malformed identify: the lifecycle
                        // exchange reports it with its own codes.
                        Err(_) => return Ok(()),
                    }
                    self.report(RestorePhase::Restoring, started, &mut reported);
                    if Instant::now() >= deadline {
                        return Err(self.give_up(RestorePhase::Restoring, started));
                    }
                };
                self.report(phase, started, &mut reported);
                if Instant::now() >= deadline {
                    return Err(self.give_up(phase, started));
                }
                std::thread::sleep(STOP_POLL_INTERVAL);
            }
        }
    }

    /// One progress line on stderr once the wait passes a slice, then one
    /// per `local_owner::PROGRESS_INTERVAL` (a quick owner start is silent).
    fn report(&self, phase: RestorePhase, started: Instant, reported: &mut Option<Instant>) {
        let now = Instant::now();
        let waited = now.duration_since(started);
        let due = match *reported {
            None => waited >= STOP_WAIT_SLICE,
            Some(last) => {
                now.duration_since(last) + STOP_POLL_INTERVAL
                    >= crate::local_owner::PROGRESS_INTERVAL
            }
        };
        if !due {
            return;
        }
        *reported = Some(now);
        let message = crate::localization::catalog().local_server.stop_waiting(
            phase.starting(),
            waited.as_secs(),
            self.limit.as_secs(),
        );
        let mut stderr = std::io::stderr().lock();
        let _ = match self.output {
            OutputMode::Quiet => return,
            OutputMode::Json | OutputMode::JsonLines => writeln!(
                stderr,
                "{}",
                json!({
                    "progress": "restoring",
                    "session": self.session,
                    "phase": phase.name(),
                    "pid": phase.pid(),
                    "waited_ms": u64::try_from(waited.as_millis()).unwrap_or(u64::MAX),
                    "message": message,
                })
            ),
            OutputMode::Human => writeln!(stderr, "{message}"),
        };
    }

    /// Prints why the stop gives up (`server.stop_restoring`, retryable)
    /// and the command that retries with a longer wait; the exit code.
    fn give_up(&self, phase: RestorePhase, started: Instant) -> i32 {
        let waited = started.elapsed();
        let longer = (self.limit * 2).max(crate::local_owner::RESTORE_DEADLINE);
        let cli = super::fix_command::this_cli();
        let mut retry = if self.restart {
            super::fix_command::restart_daemon_in_place(&cli, self.socket)
        } else {
            super::fix_command::stop_daemon(&cli, self.socket)
        };
        let (force, end_terminals, if_idle) = self.retry_flags;
        if force {
            retry.push_str(" --force");
        }
        if end_terminals {
            retry.push_str(" --end-terminals");
        }
        if if_idle {
            retry.push_str(" --if-idle");
        }
        retry.push_str(&format!(" --restore-wait-seconds {}", longer.as_secs().min(3600)));
        let message = crate::localization::catalog().local_server.stop_gave_up(
            phase.starting(),
            waited.as_secs(),
            &retry,
        );
        super::wire::print_local_error(
            &json!({
                "code": "server.stop_restoring",
                "message": message,
                "details": {
                    "reason": "restoring",
                    "phase": phase.name(),
                    "pid": phase.pid(),
                    "session": self.session,
                    "waited_ms": u64::try_from(waited.as_millis()).unwrap_or(u64::MAX),
                    "retry": retry,
                },
                "retryable": true,
            }),
            self.output,
            3,
        )
    }
}

/// The reply to the request `id` on `connection`, skipping events and
/// other replies, before `deadline`.
fn read_reply(
    connection: &mut BufReader<Box<dyn transport::Stream>>,
    id: &Value,
    deadline: Instant,
) -> Result<Value, ExchangeError> {
    loop {
        let Some(response) = read_response(connection, deadline)? else {
            return Err(ExchangeError::Closed);
        };
        if response.get("event").is_some() || &response["id"] != id {
            continue;
        }
        if response["ok"] == true {
            return Ok(response.get("data").cloned().unwrap_or(Value::Null));
        }
        let error =
            response.get("error").and_then(Value::as_str).unwrap_or("request rejected").to_string();
        return Err(ExchangeError::Rejected(error));
    }
}

/// Reads the install key straight from standard input (descriptor 0, or
/// the stdin handle on Windows): no buffered stdin copy outlives it; the
/// parsed key is zeroized on drop.
fn read_install_key_from_stdin() -> std::io::Result<cmux_tui_core::server::FrontendKey> {
    #[cfg(unix)]
    let stdin = {
        use std::os::fd::AsFd;
        std::fs::File::from(std::io::stdin().as_fd().try_clone_to_owned()?)
    };
    #[cfg(windows)]
    let stdin = {
        use std::os::windows::io::AsHandle;
        std::fs::File::from(std::io::stdin().as_handle().try_clone_to_owned()?)
    };
    cmux_tui_core::server::read_frontend_key(stdin)
}

/// `server ensure`: connect to a ready owner, spawning a detached one when
/// nothing serves the socket. Reports `running` for an owner that already
/// existed and `started` for one this call spawned. `socket` is the socket
/// path and whether it was derived from the session name; the owner pair is
/// the reap grace and `--exit-with-pid`, the flag pair `--restore-progress`
/// and `--replace-unresponsive`. `stopped` is the owner a `server restart`
/// stopped and its launch: an owner this call starts repeats that launch and
/// reports `restarted` with the carried flags.
/// The owner a `server restart` replaces: its pid, its launch, and the
/// `PID:GENERATION` the new owner takes it over from when it hands over warm.
struct Stopped {
    pid: u32,
    launch: CarriedLaunch,
    take_over_from: Option<String>,
}

/// Whether the owner's `identify` lists `capability`.
fn supports(identity: &Value, capability: &str) -> bool {
    identity
        .get("capabilities")
        .and_then(Value::as_array)
        .is_some_and(|values| values.iter().any(|value| value == capability))
}

#[cfg(unix)]
const DAEMON_TAKEOVER_CAPABILITY: &str = cmux_tui_core::server::DAEMON_TAKEOVER_CAPABILITY;
#[cfg(not(unix))]
const DAEMON_TAKEOVER_CAPABILITY: &str = "daemon-takeover-v1";

fn run_ensure(
    expected_session: Option<String>,
    (terminal_reap_grace, exit_with_pid): (Option<Duration>, Option<crate::local_owner::ExitWith>),
    install_key: Option<cmux_tui_core::server::FrontendKey>,
    (socket, socket_is_derived): (std::path::PathBuf, bool),
    (progress, replace_unresponsive): (bool, bool),
    (websocket, stopped, app_take_over): (
        Option<crate::local_owner::EnsureWebSocket>,
        Option<Stopped>,
        Option<String>,
    ),
    output: OutputMode,
) -> i32 {
    let messages = &crate::localization::catalog().local_server;
    let socket_output = socket.to_string_lossy().into_owned();
    let (previous_pid, launch, take_over_from) = match stopped {
        Some(Stopped { pid, launch, take_over_from }) => (Some(pid), Some(launch), take_over_from),
        None => (None, None, app_take_over),
    };
    let mut spec = crate::local_owner::OwnerSpec {
        session: expected_session.clone().unwrap_or_else(|| "main".to_string()),
        socket,
        socket_is_derived,
        state: None,
        term: None,
        initial_host_colors: None,
        terminal_reap_grace,
        exit_with_pid,
        install_key,
        // The app's Chief owner: the brain tools socket this client was
        // started with (taken out of its environment at start).
        chief_tools_socket: crate::startup_env::chief_tools_socket(),
        // ...and the Chief brains the app gave it (taken out at start too).
        chief_brains: cmux_tui_core::chief_brains::taken(),
        websocket,
        carried_env: Vec::new(),
        take_over_from,
    };
    let carried_flags = launch.as_ref().map(CarriedLaunch::flags);
    if let Some(launch) = launch {
        launch.apply(&mut spec);
    }
    // A shell's `cmux` of an app names no state directory: the app's own
    // session goes to the app's state, as the app starts it (app_owner_state_dir).
    #[cfg(unix)]
    if spec.state.is_none() {
        spec.state = crate::app_identity::app_owner_state_dir(&spec.session);
    }
    let replaced = if replace_unresponsive {
        match crate::local_owner::replace_if_unresponsive(&spec) {
            Ok(replaced) => replaced.map(|replaced| replaced.pid),
            Err(error) => {
                let details = match &error {
                    crate::local_owner::ReplaceError::Signal(error) => {
                        json!({"reason": error.to_string()})
                    }
                    _ => json!({}),
                };
                return local_error_with_details(
                    error.code(),
                    messages.replace_refused,
                    details,
                    output,
                    3,
                );
            }
        }
    } else {
        // A wedged owner answers `identify`, so the app never sees it stuck and
        // never asks for the replace: every ensure replaces it (#32621). A
        // replace that fails leaves the normal ensure to report the owner.
        crate::local_owner::replace_if_wedged(&spec).ok().flatten().map(|replaced| replaced.pid)
    };
    let deadline = Instant::now() + crate::local_owner::ENSURE_DEADLINE;
    let report = |restoring: &crate::local_owner::Restoring| {
        print_progress(&spec.session, restoring);
    };
    let reporter = if progress {
        crate::local_owner::RestoreProgress::new(&report)
    } else {
        crate::local_owner::RestoreProgress::silent()
    };
    match crate::local_owner::ensure_owner(&spec, expected_session.as_deref(), deadline, &reporter)
    {
        Ok(ensured) => {
            let (status, message, ready) = match &ensured {
                crate::local_owner::Ensured::Running(ready) => ("running", messages.running, ready),
                crate::local_owner::Ensured::Started(ready) if replaced.is_some() => {
                    ("replaced", messages.replaced, ready)
                }
                crate::local_owner::Ensured::Started(ready) if previous_pid.is_some() => {
                    ("restarted", messages.restarted, ready)
                }
                crate::local_owner::Ensured::Started(ready) => ("started", messages.started, ready),
            };
            let mut result = json!({
                "status":status,
                "session":ready.session,
                "socket":socket_output,
                "pid":ready.pid,
                "generation":ready.generation,
                "message":message,
            });
            if let Some(pid) = replaced {
                result.set("replaced_pid", json!(pid));
            }
            if let Some(pid) = previous_pid {
                result.set("previous_pid", json!(pid));
            }
            if let Some(flags) = &carried_flags {
                result.set("carried_launch", json!(flags));
            }
            // A restart is done when the kept terminals run again: the new
            // owner answers first and adopts their hosts after (R41).
            if previous_pid.is_some() && matches!(ensured, crate::local_owner::Ensured::Started(_))
            {
                let adopted = wait_for_adoption(&spec.socket, spec.socket_is_derived);
                result.set("terminals", adopted.counts());
                if !adopted.listed || !adopted.not_running.is_empty() {
                    let text = if adopted.listed {
                        messages
                            .restart_terminals_not_running
                            .replace("{count}", &adopted.not_running.len().to_string())
                            .replace("{terminals}", &adopted.not_running.join(", "))
                    } else {
                        messages.restart_terminals_unknown.to_owned()
                    };
                    // The top-level message says what is wrong; the success
                    // text ("every terminal was kept") would contradict it.
                    if let Some(result) = result.as_object_mut() {
                        result.remove("message");
                    }
                    result.set("not_running", json!(adopted.not_running));
                    return local_error_with_details(
                        "server.terminals_not_running",
                        &text,
                        result,
                        output,
                        3,
                    );
                }
            }
            print_success(result, output)
        }
        Err(error) => {
            let message = messages.ensure_failed(&error);
            let (code, exit_code) = match error {
                crate::local_owner::EnsureError::Spawn(_error) => ("server.spawn_failed", 3),
                crate::local_owner::EnsureError::NotReady => ("server.unavailable", 3),
                crate::local_owner::EnsureError::RestoreTimeout => ("server.restore_timeout", 3),
                crate::local_owner::EnsureError::Busy => ("server.busy", 3),
                crate::local_owner::EnsureError::WrongOwner => ("server.wrong_owner", 1),
                crate::local_owner::EnsureError::DifferentSession => {
                    ("server.different_session", 1)
                }
                crate::local_owner::EnsureError::DifferentState => ("server.different_state", 1),
                crate::local_owner::EnsureError::InvalidIdentity => ("server.invalid_identity", 3),
                crate::local_owner::EnsureError::UnsupportedProtocol => {
                    ("server.unsupported_protocol", 3)
                }
            };
            // The app learns that the old owner is gone even when the new
            // one did not start.
            let details = replaced.map_or_else(|| json!({}), |pid| json!({"replaced_pid": pid}));
            local_error_with_details(code, &message, details, output, exit_code)
        }
    }
}

/// How long a restart waits for the new owner to run every kept terminal.
const ADOPTION_DEADLINE: Duration = Duration::from_secs(30);

/// The terminals of a restarted owner, by lifecycle, once none is adopting
/// (or at [`ADOPTION_DEADLINE`]): `not_running` are the ids still adopting
/// or launching then; `listed` is false when the owner could not be read.
#[derive(Debug, Default)]
struct Adopted {
    /// Whether the new owner listed its terminals at all.
    listed: bool,
    running: usize,
    exited: usize,
    not_running: Vec<String>,
}

impl Adopted {
    fn counts(&self) -> Value {
        json!({"running": self.running, "exited": self.exited, "not_running": self.not_running.len()})
    }

    /// From a `list-terminals` answer, and whether no terminal is still
    /// being adopted or launched.
    fn settled(listed: &Value) -> (Self, bool) {
        let mut adopted = Self { listed: true, ..Self::default() };
        for row in listed.get("terminals").and_then(Value::as_array).into_iter().flatten() {
            match row.get("lifecycle").and_then(Value::as_str) {
                Some("running") => adopted.running += 1,
                Some("exited") => adopted.exited += 1,
                Some("adopting" | "launching") => adopted.not_running.push(
                    row.get("terminal_id").and_then(Value::as_str).unwrap_or_default().to_owned(),
                ),
                _ => {}
            }
        }
        let settled = adopted.not_running.is_empty();
        (adopted, settled)
    }
}

/// Waits until the owner at `socket` adopted every kept terminal (none is
/// `adopting` or `launching`), up to [`ADOPTION_DEADLINE`].
fn wait_for_adoption(socket: &std::path::Path, socket_is_derived: bool) -> Adopted {
    let deadline = Instant::now() + ADOPTION_DEADLINE;
    let mut last = Adopted::default();
    let Ok(stream) = cmux_tui_core::server::connect_session_socket(socket, socket_is_derived)
    else {
        return last;
    };
    let mut connection = BufReader::new(stream);
    let mut id = 0_u64;
    loop {
        id += 1;
        let Ok(listed) =
            exchange(&mut connection, json!({"id": id, "cmd": "list-terminals"}), deadline)
        else {
            return last;
        };
        let (adopted, settled) = Adopted::settled(&listed);
        if settled || Instant::now() + ADOPTION_POLL >= deadline {
            return adopted;
        }
        last = adopted;
        std::thread::sleep(ADOPTION_POLL);
    }
}

/// The pause between two terminal lists while a restart waits for adoption.
const ADOPTION_POLL: Duration = Duration::from_millis(25);

/// One restore progress line on stdout (`server ensure --restore-progress`). The
/// result stays the last JSON line, so a reader that takes the last line
/// still reads the result. `restore` is the owner's own report (phase,
/// done, total, elapsed_ms, last_advance_ms) when it gave one: a restore
/// whose `last_advance_ms` moves is working, however long it takes.
fn print_progress(session: &str, restoring: &crate::local_owner::Restoring) {
    use std::io::Write as _;
    let mut line = json!({
        "progress": "restoring",
        "session": session,
        "pid": restoring.pid,
        "waited_ms": u64::try_from(restoring.waited.as_millis()).unwrap_or(u64::MAX),
    });
    if let Some(restore) = &restoring.restore {
        line.set("restore", restore.clone());
    }
    let mut stdout = std::io::stdout().lock();
    let _ = writeln!(stdout, "{line}").and_then(|()| stdout.flush());
}

fn valid_session_name(session: &str) -> bool {
    !session.is_empty()
        && session.len() <= 64
        && session.chars().all(|character| !character.is_control() && !character.is_whitespace())
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum ExchangeError {
    Transport,
    Timeout,
    Closed,
    InvalidResponse,
    Rejected(String),
}

fn exchange(
    connection: &mut BufReader<Box<dyn transport::Stream>>,
    request: Value,
    deadline: Instant,
) -> Result<Value, ExchangeError> {
    exchange_reply(connection, request, deadline).and_then(reply_result)
}

/// The whole reply to `request` (`ok`, `data`, `error`, `error_code`,
/// `error_details`), a refusal included: for a caller that tells refusals
/// apart by their `error_code`.
fn exchange_reply(
    connection: &mut BufReader<Box<dyn transport::Stream>>,
    request: Value,
    deadline: Instant,
) -> Result<Value, ExchangeError> {
    require_time_remaining(connection, deadline)?;
    writeln!(connection.get_mut(), "{request}")
        .and_then(|()| connection.get_mut().flush())
        .map_err(exchange_io_error)?;
    loop {
        let Some(response) = read_response(connection, deadline)? else {
            return Err(ExchangeError::Closed);
        };
        if response.get("event").is_some()
            || response.get("id").unwrap_or(&Value::Null)
                != request.get("id").unwrap_or(&Value::Null)
        {
            continue;
        }
        return Ok(response);
    }
}

/// A reply's `data`, or its refusal as [`ExchangeError::Rejected`].
fn reply_result(response: Value) -> Result<Value, ExchangeError> {
    if response.get("ok") == Some(&Value::Bool(true)) {
        return Ok(response.get("data").cloned().unwrap_or(Value::Null));
    }
    let error =
        response.get("error").and_then(Value::as_str).unwrap_or("request rejected").to_string();
    Err(ExchangeError::Rejected(error))
}

fn read_response(
    connection: &mut BufReader<Box<dyn transport::Stream>>,
    deadline: Instant,
) -> Result<Option<Value>, ExchangeError> {
    require_time_remaining(connection, deadline)?;
    let mut bytes = Vec::new();
    match connection.by_ref().take((RESPONSE_LIMIT + 2) as u64).read_until(b'\n', &mut bytes) {
        Ok(0) => return Ok(None),
        Ok(_) => {}
        Err(error)
            if matches!(
                error.kind(),
                std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock
            ) =>
        {
            return Err(ExchangeError::Timeout);
        }
        Err(error) => return Err(exchange_io_error(error)),
    }
    if bytes.len() > RESPONSE_LIMIT || !bytes.ends_with(b"\n") {
        return Err(ExchangeError::InvalidResponse);
    }
    bytes.pop();
    if bytes.last() == Some(&b'\r') {
        bytes.pop();
    }
    serde_json::from_slice(&bytes).map(Some).map_err(|_| ExchangeError::InvalidResponse)
}

fn require_time_remaining(
    connection: &mut BufReader<Box<dyn transport::Stream>>,
    deadline: Instant,
) -> Result<(), ExchangeError> {
    let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
        return Err(ExchangeError::Timeout);
    };
    if remaining.is_zero() {
        return Err(ExchangeError::Timeout);
    }
    connection
        .get_mut()
        .set_read_timeout(Some(remaining))
        .and_then(|()| connection.get_mut().set_write_timeout(Some(remaining)))
        .map_err(exchange_io_error)
}

fn exchange_io_error(error: std::io::Error) -> ExchangeError {
    if matches!(error.kind(), std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock) {
        ExchangeError::Timeout
    } else if matches!(
        error.kind(),
        std::io::ErrorKind::BrokenPipe
            | std::io::ErrorKind::ConnectionAborted
            | std::io::ErrorKind::ConnectionReset
            | std::io::ErrorKind::NotConnected
            | std::io::ErrorKind::UnexpectedEof
    ) {
        ExchangeError::Closed
    } else {
        ExchangeError::Transport
    }
}

/// How long a lifecycle command waits for a session that is starting,
/// being replaced or restoring before it names the cause.
const LIFECYCLE_CONNECT_WAIT: Duration = Duration::from_secs(20);

/// Whether a later connect to the session socket can pass: an interrupted,
/// reset or backed-up connect can. No listener at all (`NotFound`,
/// `ConnectionRefused`) means no session runs there, and `daemon status` says
/// so at once; a permission error never passes.
fn connect_may_pass_later(error: &std::io::Error) -> bool {
    use std::io::ErrorKind;
    matches!(
        error.kind(),
        ErrorKind::Interrupted
            | ErrorKind::WouldBlock
            | ErrorKind::TimedOut
            | ErrorKind::ConnectionReset
            | ErrorKind::ConnectionAborted
    )
}

fn is_absent(error: &std::io::Error) -> bool {
    matches!(error.kind(), std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused)
}

fn wait_for_close(
    connection: &mut BufReader<Box<dyn transport::Stream>>,
    deadline: Instant,
) -> Result<(), String> {
    loop {
        match read_response(connection, deadline) {
            Ok(None) => return Ok(()),
            Ok(Some(event)) => {
                if event.get("event").is_some() {
                    continue;
                }
                return Err(crate::localization::catalog()
                    .local_server
                    .unexpected_after_stop
                    .to_string());
            }
            Err(ExchangeError::Closed | ExchangeError::Transport) => return Ok(()),
            Err(error) => {
                let messages = &crate::localization::catalog().local_server;
                return Err(if error == ExchangeError::Timeout {
                    messages.stop_timeout.to_string()
                } else {
                    messages.communication_failed.to_string()
                });
            }
        }
    }
}

/// Waits until the stopped owner `pid` has exited, so the owner a restart
/// starts never meets the old one still holding the session.
fn wait_for_exit(pid: u32, deadline: Instant) -> Result<(), String> {
    #[cfg(unix)]
    {
        let Ok(pid) = libc::pid_t::try_from(pid) else {
            return Ok(());
        };
        // EPERM means another user's process holds the pid now: the owner
        // is gone. So is a zombie.
        while cmux_process::pid::running(pid) {
            if Instant::now() >= deadline {
                return Err(crate::localization::catalog().local_server.stop_timeout.to_string());
            }
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    #[cfg(not(unix))]
    let _ = (pid, deadline);
    Ok(())
}

/// After a stop (not a restart), removes what only a running owner needs:
/// the socket's start lock (`<socket>.spawn-lock`, cmux-tui-core
/// `remove_socket_start_lock`). The session's saved state stays after a
/// plain stop (`cmux session <name> reset-state` removes it); a stop with
/// `--end-terminals` removes its terminal and resume state only
/// (`end_stopped_terminal_state`). Returns the removed path, or none when
/// there is no lock file or a start holds it for 500 ms.
fn remove_start_lock(socket: &std::path::Path) -> Vec<String> {
    let lock = cmux_tui_core::server::socket_start_lock_path(socket);
    let deadline = Instant::now() + Duration::from_millis(500);
    match cmux_tui_core::server::remove_socket_start_lock(socket, deadline) {
        Ok(true) => vec![lock.display().to_string()],
        Ok(false) | Err(_) => Vec::new(),
    }
}

fn usage_error(message: &str, output: OutputMode) -> i32 {
    local_error("usage.invalid", message, output, 2)
}

/// `server compact-registry --session <name> [--state-dir <path>]`: offline,
/// with the owner's session locks, so it needs no socket. The session is
/// never guessed: a wrong default would compact another session than the one
/// the user stopped. Exit 3 with `server.compact_owner_running` while an
/// owner holds the session.
fn run_compact_registry(
    expected_session: Option<String>,
    state_dir: Option<std::path::PathBuf>,
    output: OutputMode,
) -> i32 {
    let messages = &crate::localization::catalog().local_server;
    let Some(session) = expected_session else {
        return local_error("usage.invalid", messages.registry_compact_needs_session, output, 2);
    };
    let Some(root) = state_dir.or_else(cmux_tui_core::platform::workspace_state_dir) else {
        return local_error_with_details(
            "server.compact_no_registry",
            messages.registry_compact_no_registry,
            json!({"session": session, "reason": "no_state_dir"}),
            output,
            3,
        );
    };
    match cmux_tui_core::compact_registry(&root, &session) {
        Ok(compaction) => print_success(
            json!({
                "status": "compacted",
                "session": session,
                "path": compaction.path.to_string_lossy(),
                "before_bytes": compaction.before_bytes,
                "after_bytes": compaction.after_bytes,
                "warning": compaction.warning,
                "message": messages.registry_compacted,
            }),
            output,
        ),
        Err(cmux_tui_core::RegistryCompactError::NoRegistry(path)) => local_error_with_details(
            "server.compact_no_registry",
            messages.registry_compact_no_registry,
            json!({"session": session, "path": path.to_string_lossy()}),
            output,
            3,
        ),
        Err(cmux_tui_core::RegistryCompactError::OwnerRunning(error)) => local_error_with_details(
            "server.compact_owner_running",
            messages.registry_compact_owner_running,
            json!({"session": session, "reason": format!("{error:#}")}),
            output,
            3,
        ),
        Err(cmux_tui_core::RegistryCompactError::Failed(error)) => local_error_with_details(
            "server.compact_failed",
            messages.registry_compact_failed,
            json!({"session": session, "reason": format!("{error:#}")}),
            output,
            1,
        ),
    }
}

/// `server premigrate-registry --session <name> [--state-dir <path>]
/// [--max-seconds <n>]`: read-only beside the running owner, so it needs no
/// socket and takes no session lock. A run stopped by `--max-seconds` or a
/// signal saves its progress, and the next run resumes it; both exit 0.
fn run_premigrate_registry(
    expected_session: Option<String>,
    state_dir: Option<std::path::PathBuf>,
    max_duration: Option<Duration>,
    output: OutputMode,
) -> i32 {
    let messages = &crate::localization::catalog().local_server;
    let Some(session) = expected_session else {
        return local_error("usage.invalid", messages.registry_premigrate_needs_session, output, 2);
    };
    let Some(root) = state_dir.or_else(cmux_tui_core::platform::workspace_state_dir) else {
        return print_success(json!({"status": "nothing_to_do", "session": session}), output);
    };
    let stopped = crate::shutdown_requested;
    let control = cmux_tui_core::PremigrateControl::new(max_duration, &stopped);
    match cmux_tui_core::premigrate_registry(&root, &session, &control) {
        Ok(cmux_tui_core::PremigrateOutcome::NoRegistry(path)) => {
            eprintln!("cmux-tui: premigrate: no saved registry, nothing to do");
            print_success(
                json!({"status": "nothing_to_do", "session": session,
                       "path": path.to_string_lossy()}),
                output,
            )
        }
        Ok(cmux_tui_core::PremigrateOutcome::AlreadyRunning(path)) => {
            eprintln!("cmux-tui: premigrate: already running for this registry");
            print_success(
                json!({"status": "already_running", "session": session,
                       "path": path.to_string_lossy()}),
                output,
            )
        }
        Ok(cmux_tui_core::PremigrateOutcome::Done(roster)) => print_success(
            json!({
                "status": if roster.complete { "done" } else { "partial" },
                "session": session,
                "path": roster.registry.to_string_lossy(),
                "agent_roster": {
                    "version": roster.version,
                    "up_to_date": roster.up_to_date,
                    "from_cursor": roster.from_cursor,
                    "cursor": roster.cursor,
                    "head": roster.head,
                    "complete": roster.complete,
                    "records_folded": roster.records_folded,
                    "elapsed_ms": roster.elapsed_ms,
                    "stop_reason": roster.stop_reason,
                    "side_file": roster.side_file.to_string_lossy(),
                },
                "output_cleanup": {"outcome": "deferred"},
            }),
            output,
        ),
        Err(error) => local_error_with_details(
            "server.premigrate_failed",
            messages.registry_premigrate_failed,
            json!({"session": session, "reason": format!("{error:#}")}),
            output,
            1,
        ),
    }
}

fn local_error(code: &str, message: &str, output: OutputMode, exit_code: i32) -> i32 {
    local_error_with_details(code, message, json!({}), output, exit_code)
}

fn local_error_with_details(
    code: &str,
    message: &str,
    details: Value,
    output: OutputMode,
    exit_code: i32,
) -> i32 {
    super::wire::print_local_error(
        &json!({"code":code,"message":message,"details":details,"retryable":false}),
        output,
        exit_code,
    )
}

fn print_success(value: Value, output: OutputMode) -> i32 {
    super::wire::print_local_success(&value, output)
}

#[cfg(test)]
#[path = "lifecycle_tests.rs"]
mod tests;
