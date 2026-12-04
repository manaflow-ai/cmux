//! `cmux dev stress-mock`: hundreds of busy Codex chats in a tagged DEV app, driven by
//! `cmux-mock-codex` (no model, no network, no account), so the Mac and the iPhone can be tested
//! under load without spending anyone's usage.
//!
//! ```text
//! cmux dev stress-mock seed   --tag TAG [--count 500] [--groups 8] [--mock PATH] [--speed 1]
//!                             [--approval-timeout 120] [--seed N] [--json]
//! cmux dev stress-mock run    --tag TAG [--rate 2] [--active 80] [--seconds N]
//! cmux dev stress-mock status --tag TAG [--json]
//! cmux dev stress-mock clear  --tag TAG [--json]
//! ```
//!
//! `seed` makes the mock that build's `codex` (`<ACPMUX_HOME>/harnesses/codex.toml`: a DEV build's
//! own folder, read by no other build; a `codex.toml` it had is set aside until `clear`), so nothing
//! above acpmux can tell it from Codex, then
//! makes COUNT chats on it, each in its own background workspace spread over GROUPS sidebar groups
//! (`agent.openSessionWorkspace`, never focused). `run` keeps sending prompts to idle chats at RATE
//! turns a second, at most ACTIVE at once, so turns start and end at random; Ctrl-C stops it. `clear`
//! closes the workspaces, ends their chats and gives the build its Codex back. The made state is in
//! `<ACPMUX_HOME>/stress-mock/state.json`.
//!
//! Only a tagged DEV build is a target (`--tag`): NIGHTLY, release, RC and an untagged DEV build are
//! refused, and so is `/tmp/cmux-debug.sock`. Every socket is derived from the tag, never from the
//! caller's environment, so a command typed in another cmux's terminal cannot reach that cmux.

mod plan;
mod target;

use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use cmux_mock_codex::rng::Rng;
use serde_json::{Value, json};

use super::GlobalArgs;
use super::surface::Surface;
use plan::{PROFILE, Seat};
use target::Target;

const USAGE: &str = "usage: cmux dev stress-mock seed|run|status|clear --tag TAG [options]
  seed    --count N (500) --groups N (8) --mock PATH --speed X (1) --approval-timeout S (120) --seed N (1)
  run     --rate TURNS_PER_SECOND (2) --active N (80) --seconds N (until Ctrl-C)
  status, clear
  every command takes --json";

/// Handles `cmux dev stress-mock ...` before the normal parser; None for any other command.
pub(super) fn run_if_requested(args: &[String], surface: Surface) -> Option<i32> {
    if surface != Surface::Cmux {
        return None;
    }
    let rest = args.strip_prefix(&["dev".to_owned(), "stress-mock".to_owned()])?;
    Some(match Options::parse(rest) {
        Ok(opts) => run(&opts),
        Err(message) => {
            eprintln!("cmux dev stress-mock: {message}\n{USAGE}");
            2
        }
    })
}

#[derive(Debug, Clone, PartialEq)]
struct Options {
    command: String,
    tag: String,
    count: usize,
    groups: usize,
    mock: Option<PathBuf>,
    speed: f64,
    approval_timeout: u64,
    seed: u64,
    rate: f64,
    active: usize,
    seconds: Option<u64>,
    json: bool,
}

impl Options {
    fn parse(args: &[String]) -> Result<Options, String> {
        let (command, flags) = args.split_first().ok_or("no command")?;
        if !["seed", "run", "status", "clear"].contains(&command.as_str()) {
            return Err(format!("unknown command {command}"));
        }
        let mut o = Options {
            command: command.clone(),
            tag: String::new(),
            count: 500,
            groups: 8,
            mock: None,
            speed: 1.0,
            approval_timeout: 120,
            seed: 1,
            rate: 2.0,
            active: 80,
            seconds: None,
            json: false,
        };
        let mut it = flags.iter();
        while let Some(flag) = it.next() {
            if flag == "--json" {
                o.json = true;
                continue;
            }
            let value = it.next().ok_or_else(|| format!("{flag} needs a value"))?;
            let num = |v: &str| v.parse::<f64>().ok().filter(|n| n.is_finite() && *n >= 0.0);
            let bad = || format!("{flag}: {value} is not a valid value");
            match flag.as_str() {
                "--tag" => o.tag = value.clone(),
                "--count" => o.count = value.parse().map_err(|_| bad())?,
                "--groups" => o.groups = value.parse().map_err(|_| bad())?,
                "--mock" => o.mock = Some(PathBuf::from(value)),
                "--speed" => o.speed = num(value).filter(|n| *n > 0.0).ok_or_else(bad)?,
                "--approval-timeout" => o.approval_timeout = value.parse().map_err(|_| bad())?,
                "--seed" => o.seed = value.parse().map_err(|_| bad())?,
                "--rate" => o.rate = num(value).filter(|n| *n > 0.0).ok_or_else(bad)?,
                "--active" => o.active = value.parse().map_err(|_| bad())?,
                "--seconds" => o.seconds = Some(value.parse().map_err(|_| bad())?),
                _ => return Err(format!("unknown flag {flag}")),
            }
        }
        if o.tag.is_empty() {
            return Err(
                "--tag is required: the tagged DEV build to load (e.g. --tag ios-next)".into()
            );
        }
        if o.count > 4000 {
            return Err("--count is at most 4000 (acpmux keeps at most 4096 sessions)".into());
        }
        Ok(o)
    }
}

fn run(o: &Options) -> i32 {
    let home = match std::env::var_os("HOME") {
        Some(h) => PathBuf::from(h),
        None => {
            eprintln!("cmux dev stress-mock: no HOME");
            return 1;
        }
    };
    let target = match Target::of_tag(&o.tag, &home) {
        Ok(t) => t,
        Err(e) => {
            eprintln!("cmux dev stress-mock: {e}");
            return 1;
        }
    };
    let runtime =
        match tokio::runtime::Builder::new_multi_thread().worker_threads(4).enable_all().build() {
            Ok(r) => r,
            Err(e) => {
                eprintln!("cmux dev stress-mock: {e}");
                return 1;
            }
        };
    let result = runtime.block_on(async {
        match o.command.as_str() {
            "seed" => seed(o, &target).await,
            "run" => drive(o, &target).await,
            "clear" => clear(&target).await,
            _ => status(&target),
        }
    });
    match result {
        Ok(summary) => {
            if o.json {
                println!("{summary}");
            } else if let Some(line) = summary.get("say").and_then(Value::as_str) {
                println!("{line}");
            }
            0
        }
        Err(e) => {
            if o.json {
                println!("{}", json!({"ok": false, "error": e}));
            }
            eprintln!("cmux dev stress-mock: {e}");
            1
        }
    }
}

// ------------------------------------------------------------------ state

#[derive(Debug, Default, serde::Serialize, serde::Deserialize)]
struct State {
    tag: String,
    mock: String,
    seats: Vec<Seat>,
}

fn load_state(target: &Target) -> State {
    std::fs::read(target.state_file())
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default()
}

fn save_state(target: &Target, state: &State) -> Result<(), String> {
    let path = target.state_file();
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    }
    let tmp = path.with_extension("json.tmp");
    let bytes = serde_json::to_vec_pretty(state).map_err(|e| e.to_string())?;
    std::fs::write(&tmp, bytes).map_err(|e| format!("{}: {e}", tmp.display()))?;
    std::fs::rename(&tmp, &path).map_err(|e| format!("{}: {e}", path.display()))
}

async fn connect(target: &Target) -> Result<Arc<acpmux::client::Client>, String> {
    acpmux::client::Client::connect(&target.acpmux_socket).await.map_err(|e| {
        format!(
            "cannot reach the {} app's acpmux at {} (is cmux DEV {} running?): {e:#}",
            target.tag,
            target.acpmux_socket.display(),
            target.tag
        )
    })
}

// ------------------------------------------------------------------ seed

async fn seed(o: &Options, target: &Target) -> Result<Value, String> {
    let mock = target::mock_binary(o.mock.as_deref())?;
    let profile = target.write_profile(&mock, o.speed, o.approval_timeout)?;
    let client = connect(target).await?;
    client
        .request(acpmux::rpc::method::MUX_RELOAD_CONFIG, json!({}))
        .await
        .map_err(|e| format!("acpmux did not reload its harnesses: {e:#}"))?;

    let mut state = load_state(target);
    state.tag.clone_from(&target.tag);
    state.mock = mock.to_string_lossy().into_owned();
    let wanted = plan::seats(o.count, o.groups, o.seed);
    for seat in wanted {
        if !state.seats.iter().any(|s| s.key == seat.key) {
            state.seats.push(seat);
        }
    }
    let todo: Vec<usize> = state
        .seats
        .iter()
        .enumerate()
        .filter(|(_, s)| s.session.is_none())
        .map(|(i, _)| i)
        .collect();
    let started = Instant::now();
    let made = AtomicUsize::new(0);
    let failures = std::sync::Mutex::new(Vec::<String>::new());
    let gate = Arc::new(tokio::sync::Semaphore::new(12));
    let mut tasks = tokio::task::JoinSet::new();
    for i in todo {
        let seat = state.seats[i].clone();
        let (client, target, gate) = (client.clone(), target.clone(), gate.clone());
        tasks.spawn(async move {
            let _permit = gate.acquire_owned().await;
            (i, open_seat(&client, &target, &seat).await)
        });
    }
    while let Some(joined) = tasks.join_next().await {
        let Ok((i, result)) = joined else { continue };
        match result {
            Ok(session) => {
                state.seats[i].session = Some(session);
                let n = made.fetch_add(1, Ordering::SeqCst) + 1;
                if n.is_multiple_of(50) {
                    eprintln!(
                        "stress-mock: {n} chats made ({:.0} s)",
                        started.elapsed().as_secs_f64()
                    );
                    save_state(target, &state)?;
                }
            }
            Err(e) => failures.lock().unwrap_or_else(std::sync::PoisonError::into_inner).push(e),
        }
    }
    save_state(target, &state)?;
    let failures = failures.into_inner().unwrap_or_else(std::sync::PoisonError::into_inner);
    let live = state.seats.iter().filter(|s| s.session.is_some()).count();
    let say = format!(
        "stress-mock: {live} mock Codex chats in cmux DEV {} ({} new in {:.0} s, {} failed); profile {}; next: cmux dev stress-mock run --tag {} --rate 2",
        target.tag,
        made.load(Ordering::SeqCst),
        started.elapsed().as_secs_f64(),
        failures.len(),
        profile.display(),
        target.tag,
    );
    if live == 0 && !failures.is_empty() {
        return Err(format!("no chat was made: {}", failures[0]));
    }
    Ok(json!({"ok": true, "say": say, "chats": live, "made": made.load(Ordering::SeqCst),
              "failed": failures.len(), "firstFailure": failures.first(), "profile": profile,
              "mock": mock, "state": target.state_file()}))
}

/// One chat on the mock harness and its background workspace; the chat's session id.
async fn open_seat(
    client: &acpmux::client::Client,
    target: &Target,
    seat: &Seat,
) -> Result<String, String> {
    let cwd = target.workspace_dir(&seat.name);
    std::fs::create_dir_all(&cwd).map_err(|e| format!("{}: {e}", cwd.display()))?;
    let params = json!({
        "cwd": cwd, "mcpServers": [],
        "_meta": {"acpmux": {"harness": PROFILE, "name": seat.name, "policy": "ask",
                             "env": {"CMUX_WORKSPACE_ID": seat.key}}},
    });
    let created = client
        .request(acpmux::rpc::method::SESSION_NEW, params)
        .await
        .map_err(|e| format!("{}: session/new: {e:#}", seat.name))?;
    let session = created["sessionId"].as_str().unwrap_or_default().to_owned();
    if session.is_empty() {
        return Err(format!("{}: acpmux answered no session: {created}", seat.name));
    }
    let mut args = json!({"session": session, "key": seat.key, "name": seat.name});
    if let Some(group) = &seat.group {
        args["group"] = json!(group);
    }
    let global =
        GlobalArgs { app_socket: Some(target.app_socket.clone()), ..GlobalArgs::default() };
    let mut params = super::app::action_run_params(
        "agent.openSessionWorkspace",
        super::app::ActionName::Any,
        "cli",
    );
    params.insert("args".into(), args);
    params.insert("background".into(), json!(true));
    let opened = tokio::task::spawn_blocking(move || {
        super::mcp::agent_app(
            &global,
            "action.run",
            Value::Object(params),
            Duration::from_secs(45),
            None,
        )
    })
    .await
    .map_err(|e| e.to_string())?;
    if let Err(error) = opened {
        let _ = client
            .request(acpmux::rpc::method::MUX_KILL, json!({"sessionId": session, "purge": true}))
            .await;
        return Err(format!("{}: the app did not open its workspace: {error}", seat.name));
    }
    Ok(session)
}

// ------------------------------------------------------------------ run

async fn drive(o: &Options, target: &Target) -> Result<Value, String> {
    let state = load_state(target);
    let sessions: Vec<String> = state.seats.iter().filter_map(|s| s.session.clone()).collect();
    if sessions.is_empty() {
        return Err(format!("no mock chats yet: cmux dev stress-mock seed --tag {}", target.tag));
    }
    let client = connect(target).await?;
    let busy: Arc<std::sync::Mutex<Vec<bool>>> =
        Arc::new(std::sync::Mutex::new(vec![false; sessions.len()]));
    let (started, ended, failed) = (
        Arc::new(AtomicUsize::new(0)),
        Arc::new(AtomicUsize::new(0)),
        Arc::new(AtomicUsize::new(0)),
    );
    let stop = Arc::new(AtomicBool::new(false));
    // Owns the Ctrl-C watcher and every turn; closed when the run ends.
    let scope = cmux_scope::Scope::new("stress-mock");
    {
        let stop = stop.clone();
        scope.spawn_named("stress-mock-ctrl-c", async move {
            let _ = tokio::signal::ctrl_c().await;
            stop.store(true, Ordering::SeqCst);
        });
    }
    let mut rng = Rng::new(o.seed ^ 0x5eed);
    let began = Instant::now();
    let mut last_say = Instant::now();
    eprintln!(
        "stress-mock: driving {} mock chats in cmux DEV {} at {} turns/s, at most {} at once; Ctrl-C stops",
        sessions.len(),
        target.tag,
        o.rate,
        o.active
    );
    while !stop.load(Ordering::SeqCst) && o.seconds.is_none_or(|s| began.elapsed().as_secs() < s) {
        tokio::time::sleep(Duration::from_millis(plan::gap_ms(&mut rng, o.rate))).await;
        let pick = {
            let mut b = busy.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let running = b.iter().filter(|x| **x).count();
            let pick = if running < o.active { plan::pick_idle(&mut rng, &b) } else { None };
            if let Some(i) = pick {
                b[i] = true;
            }
            pick
        };
        if let Some(i) = pick {
            let session = sessions[i].clone();
            let text = plan::prompt(&mut rng);
            let (client, busy, started, ended, failed) =
                (client.clone(), busy.clone(), started.clone(), ended.clone(), failed.clone());
            scope.spawn_named("stress-mock-turn", async move {
                let ok = one_turn(&client, &session, &text).await;
                started.fetch_add(1, Ordering::SeqCst);
                if ok {
                    ended.fetch_add(1, Ordering::SeqCst)
                } else {
                    failed.fetch_add(1, Ordering::SeqCst)
                };
                busy.lock().unwrap_or_else(std::sync::PoisonError::into_inner)[i] = false;
            });
        }
        if last_say.elapsed() >= Duration::from_secs(10) {
            last_say = Instant::now();
            let running = busy
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .iter()
                .filter(|x| **x)
                .count();
            eprintln!(
                "stress-mock: {:.0} s: {running} running, {} turns done, {} failed to start",
                began.elapsed().as_secs_f64(),
                ended.load(Ordering::SeqCst),
                failed.load(Ordering::SeqCst)
            );
        }
    }
    let _ = scope.close(Duration::from_secs(5)).await;
    let say = format!(
        "stress-mock: stopped after {:.0} s: {} turns done, {} failed to start",
        began.elapsed().as_secs_f64(),
        ended.load(Ordering::SeqCst),
        failed.load(Ordering::SeqCst)
    );
    Ok(
        json!({"ok": true, "say": say, "turns": ended.load(Ordering::SeqCst), "failed": failed.load(Ordering::SeqCst)}),
    )
}

/// Sends `text` to `session` and waits until its turn ends (or 10 minutes pass). False when acpmux
/// refused the prompt.
async fn one_turn(client: &Arc<acpmux::client::Client>, session: &str, text: &str) -> bool {
    let id = uuid::Uuid::new_v4().to_string();
    if acpmux::deliver::deliver(client.clone(), session, text, &id, false, None).await.is_err() {
        return false;
    }
    // Wait for the turn to start, then to end: "ready" alone would answer at once for a chat whose
    // prompt is still queued.
    let wait = |until: Value, ms: u64| {
        client.request(
            acpmux::rpc::method::MUX_WAIT,
            json!({"sessions": [session], "until": until, "timeoutMs": ms}),
        )
    };
    let _ = wait(json!(["running", "closed"]), 30_000).await;
    let _ = wait(json!(["ready", "closed"]), 600_000).await;
    true
}

// ------------------------------------------------------------------ status, clear

fn status(target: &Target) -> Result<Value, String> {
    let state = load_state(target);
    let live = state.seats.iter().filter(|s| s.session.is_some()).count();
    let groups: std::collections::BTreeSet<&str> =
        state.seats.iter().filter_map(|s| s.group.as_deref()).collect();
    let say = format!(
        "stress-mock: cmux DEV {}: {live} mock chats in {} groups; mock {}; acpmux {}",
        target.tag,
        groups.len(),
        if state.mock.is_empty() { "-" } else { &state.mock },
        target.acpmux_socket.display()
    );
    Ok(json!({"ok": true, "say": say, "chats": live, "groups": groups, "mock": state.mock,
              "acpmux": target.acpmux_socket, "app": target.app_socket, "state": target.state_file()}))
}

async fn clear(target: &Target) -> Result<Value, String> {
    let mut state = load_state(target);
    let client = connect(target).await?;
    let socket = cmux_tui_core::server::try_default_socket_path(&target.app_session)
        .map_err(|e| format!("the {} app's daemon socket: {e:#}", target.tag))?;
    let global = GlobalArgs { socket: Some(socket), ..GlobalArgs::default() };
    let (mut closed, mut ended) = (0, 0);
    for seat in &mut state.seats {
        let request = json!({"cmd": "close-workspace", "key": seat.key, "end_terminals": true});
        let g = global.clone();
        if let Ok(Ok(Ok(_))) =
            tokio::task::spawn_blocking(move || super::ext::daemon_call(&g, request)).await
        {
            closed += 1;
        }
        if let Some(session) = seat.session.take()
            && client
                .request(
                    acpmux::rpc::method::MUX_KILL,
                    json!({"sessionId": session, "purge": true}),
                )
                .await
                .is_ok()
        {
            ended += 1;
        }
    }
    let _ = std::fs::remove_file(target.state_file());
    let _ = std::fs::remove_dir_all(target.projects());
    // The build's Codex is its own again.
    target.restore_profile()?;
    let _ = client.request(acpmux::rpc::method::MUX_RELOAD_CONFIG, json!({})).await;
    let say = format!(
        "stress-mock: cmux DEV {}: closed {closed} workspaces, ended {ended} chats",
        target.tag
    );
    Ok(json!({"ok": true, "say": say, "closed": closed, "ended": ended}))
}

/// Exposed for tests: the options a command line parses to.
#[cfg(test)]
fn parse_for_test(args: &[&str]) -> Result<Options, String> {
    Options::parse(&args.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>())
}

#[cfg(test)]
#[path = "stress_mock_tests.rs"]
mod tests;
