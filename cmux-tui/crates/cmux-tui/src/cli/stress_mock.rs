//! `cmux dev stress-mock`: hundreds of busy Codex chats in a tagged DEV app, driven by
//! `cmux-mock-codex` (no model, no network, no account), so the Mac and the iPhone can be tested
//! under load without spending anyone's usage.
//!
//! ```text
//! cmux dev stress-mock seed   --tag TAG [--count 500] [--groups 8] [--mock PATH] [--speed 1]
//!                             [--approval-timeout 120] [--seed N] [--terminals 0] [--browsers 0]
//!                             [--json]
//! cmux dev stress-mock run    --tag TAG [--rate 2] [--active 80] [--seconds N] [--churn S]
//! cmux dev stress-mock status --tag TAG [--json]
//! cmux dev stress-mock clear  --tag TAG [--json]
//! ```
//!
//! `seed` gives the mock a harness of its own, `codex-mock` (`codex-mock.toml` in
//! `<ACPMUX_HOME>/harnesses`: a DEV build's own folder, read by no other build), beside the
//! build's Codex: a Codex chat a person starts while the rig runs is the real Codex, never the mock
//! (2026-12-05 00:42Z: with the mock in Codex's own ids, Aziz's phone chat sat on "Starting
//! agent"). It stops unless acpmux then lists the mock under that id and under no other. Then it
//! makes COUNT chats on it, each in its own background workspace spread over GROUPS sidebar groups
//! (`agent.openSessionWorkspace`, never focused); `--terminals` and `--browsers` add that many
//! workspaces beside them, each a terminal that keeps drawing (`top`, `vm_stat`, a build log) or
//! a browser tab on a public page, in the same groups. `run` keeps sending prompts to idle chats at RATE
//! turns a second, at most ACTIVE at once, so turns start and end at random; with `--churn S` it
//! also retires one chat every S seconds (its workspace closed through the app's daemon, its chat
//! ended) and opens a new one in its place, with no profile write and no config reload. Ctrl-C
//! stops it. When the DEV app is replaced and relaunched (a new DEV build), `run` connects again
//! and goes on. `clear` closes the workspaces (the terminals and pages too), ends their chats and
//! every other chat acpmux still has on the mock or in the rig's project folders, checks that
//! none is left, and only then takes the mock's profile off; one it could not end stays listed
//! and `clear` fails, so it can be run again. The made state is in
//! `<ACPMUX_HOME>/stress-mock/state.json`.
//!
//! Only a tagged DEV build is a target (`--tag`): NIGHTLY, release, RC and an untagged DEV build are
//! refused, and so is `/tmp/cmux-debug.sock`. Every socket is derived from the tag, never from the
//! caller's environment, so a command typed in another cmux's terminal cannot reach that cmux.

mod plan;
mod target;

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use cmux_mock_codex::rng::Rng;
use serde_json::{Value, json};

use super::GlobalArgs;
use super::surface::Surface;
use plan::{Extra, PROFILE, Seat, Shows};
use target::Target;

const USAGE: &str = "usage: cmux dev stress-mock seed|run|status|clear --tag TAG [options]
  seed    --count N (500) --groups N (8) --mock PATH --speed X (1) --approval-timeout S (120) --seed N (1)
          --terminals N (0) --browsers N (0): busy terminals and live pages beside the chats
  run     --rate TURNS_PER_SECOND (2) --active N (80) --seconds N (until Ctrl-C)
          --churn SECONDS (0, off): retire one chat and open a new one every SECONDS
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
    /// `run --churn`: seconds between two retire-and-open steps; 0 is off.
    churn: u64,
    terminals: usize,
    browsers: usize,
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
            churn: 0,
            terminals: 0,
            browsers: 0,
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
                "--churn" => o.churn = value.parse().map_err(|_| bad())?,
                "--terminals" => o.terminals = value.parse().map_err(|_| bad())?,
                "--browsers" => o.browsers = value.parse().map_err(|_| bad())?,
                _ => return Err(format!("unknown flag {flag}")),
            }
        }
        if o.tag.is_empty() {
            return Err(
                "--tag is required: the tagged DEV build to load (e.g. --tag ios-next)".into()
            );
        }
        if o.terminals > 200 || o.browsers > 100 {
            return Err("--terminals is at most 200 and --browsers at most 100".into());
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
    /// The terminals and pages beside the chats.
    #[serde(default)]
    extras: Vec<Extra>,
    /// The highest seat index `run --churn` gave out, plus one: a retired seat's name is not
    /// given again.
    #[serde(default)]
    next_index: usize,
}

fn load_state(target: &Target) -> State {
    std::fs::read(target.state_file())
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default()
}

/// The acpmux sessions of the seeded chats, in seat order.
fn seated_sessions(state: &State) -> Vec<String> {
    state.seats.iter().filter_map(|s| s.session.clone()).collect()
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

/// The harness-magic features that start nothing beside the harness: each only edits the prompt,
/// counts, or runs local checks, with no model tokens (their module docs). Any other feature on
/// now could start a model for a mock chat's turn (`approvalReview` asks `claude -p` about each
/// approval), so the rig does not run beside it: a new feature is refused until it is named here.
/// acpmux's gates read the shared settings file, as the app's daemon does; a feature turned on
/// only in the app's own environment (`ACPMUX_HM_<NAME>=1`) is not seen from here.
const MODEL_FREE: &[&str] = &["turnRules", "cacheAlarm", "pathRules", "verify", "prefetch"];

/// Stops unless every harness-magic feature on (`on`, acpmux's own gates) is [`MODEL_FREE`].
fn no_model_beside_turns(on: &[String]) -> Result<(), String> {
    let other: Vec<&str> =
        on.iter().map(String::as_str).filter(|f| !MODEL_FREE.contains(f)).collect();
    if other.is_empty() {
        return Ok(());
    }
    Err(format!(
        "harness magic {} is on, and could start a model for a mock chat's turn; turn it off for \
         the stress run (`agents.harnessMagic.<name>.enabled: false` in cmux-next.json, or \
         ACPMUX_HM_<NAME>=0 in the app's environment)",
        other.join(", ")
    ))
}

/// acpmux reads its harness files again (every harness's profile and models).
async fn reload_config(client: &acpmux::client::Client) -> Result<(), String> {
    client
        .request(acpmux::rpc::method::MUX_RELOAD_CONFIG, json!({}))
        .await
        .map(|_| ())
        .map_err(|e| format!("acpmux did not reload its harnesses: {e:#}"))
}

/// Stops the seed unless acpmux now lists the mock as its own harness ([`PROFILE`]) and runs it
/// under no other id: a Codex id still running the mock (an older seed's) would give a person's
/// real Codex chat the mock.
async fn the_mock_is_its_own_harness(
    client: &acpmux::client::Client,
    mock: &Path,
    profile: &Path,
) -> Result<(), String> {
    let list = client
        .request(acpmux::rpc::method::MUX_HARNESSES, json!({}))
        .await
        .map_err(|e| format!("acpmux did not list its harnesses: {e:#}"))?;
    let problems = mock_harness_problems(&list, mock);
    if problems.is_empty() {
        return Ok(());
    }
    Err(format!("after loading {}: {}", profile.display(), problems.join("; ")))
}

/// What is wrong with the mock's harness in a `_acpmux/harnesses` reply: [`PROFILE`] missing or
/// running another program than `mock`, or another harness running `mock`. Empty when the mock is
/// its own harness and only that.
fn mock_harness_problems(list: &Value, mock: &Path) -> Vec<String> {
    let Some(map) = list.get("harnesses").and_then(Value::as_object) else {
        return vec!["acpmux listed no harnesses".to_owned()];
    };
    let program =
        |h: &Value| h.pointer("/argv/0").and_then(Value::as_str).unwrap_or("?").to_owned();
    let mut problems = Vec::new();
    match map.get(PROFILE) {
        None => problems.push(format!("acpmux has no {PROFILE} harness")),
        Some(h) if Path::new(&program(h)) != mock => {
            problems.push(format!("{PROFILE} runs {}, not the mock", program(h)));
        }
        Some(_) => {}
    }
    for (name, h) in map {
        if name != PROFILE && Path::new(&program(h)) == mock {
            problems.push(format!("{name} runs the mock, so a {name} chat would get it"));
        }
    }
    problems
}

async fn seed(o: &Options, target: &Target) -> Result<Value, String> {
    no_model_beside_turns(&acpmux::hub::harness_magic_on_now())?;
    let mock = target::mock_binary(o.mock.as_deref())?;
    let client = connect(target).await?;
    // An older seed's mock in Codex's own ids: its chats would run the real Codex once Codex is
    // the build's own again, so they are cleared first; with none left, it is taken off.
    let mut stale = false;
    if target.codex_taken_by_mock() {
        let left = rig_sessions(&client, target).await?.len();
        if left > 0 {
            return Err(format!(
                "an older seed put the mock in place of this build's Codex and {left} of its chats \
                 still run on it; clear them first: cmux dev stress-mock clear --tag {}",
                target.tag
            ));
        }
        target.restore_profile()?;
        stale = true;
    }
    let (profile, changed) = target.write_profile(&mock, o.speed, o.approval_timeout)?;
    // One reload, only when a harness file changed (or acpmux has not read it yet): a re-seed
    // that adds chats leaves acpmux's config alone.
    if stale || changed || the_mock_is_its_own_harness(&client, &mock, &profile).await.is_err() {
        reload_config(&client).await?;
        the_mock_is_its_own_harness(&client, &mock, &profile).await?;
    }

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
    let mut failures = failures.into_inner().unwrap_or_else(std::sync::PoisonError::into_inner);
    // The terminals and pages, after the chats so their groups exist.
    for extra in plan::extras(o.terminals, o.browsers, o.groups) {
        if !state.extras.iter().any(|e| e.name == extra.name) {
            state.extras.push(extra);
        }
    }
    let mut extras_made = 0;
    for i in 0..state.extras.len() {
        if state.extras[i].key.is_some() {
            continue;
        }
        let (t, extra) = (target.clone(), state.extras[i].clone());
        match tokio::task::spawn_blocking(move || open_extra(&t, &extra)).await {
            Ok(Ok(key)) => {
                state.extras[i].key = Some(key);
                extras_made += 1;
            }
            Ok(Err(e)) => failures.push(e),
            Err(e) => failures.push(e.to_string()),
        }
    }
    save_state(target, &state)?;
    let live = state.seats.iter().filter(|s| s.session.is_some()).count();
    let (terminals, pages) = extra_counts(&state.extras);
    let say = format!(
        "stress-mock: {live} mock Codex chats, {terminals} terminals and {pages} pages in cmux DEV {} ({} new in {:.0} s, {} failed); profile {}; next: cmux dev stress-mock run --tag {} --rate 2 --churn 8",
        target.tag,
        made.load(Ordering::SeqCst) + extras_made,
        started.elapsed().as_secs_f64(),
        failures.len(),
        profile.display(),
        target.tag,
    );
    if live == 0 && !failures.is_empty() {
        return Err(format!("no chat was made: {}", failures[0]));
    }
    Ok(json!({"ok": true, "say": say, "chats": live, "terminals": terminals, "pages": pages,
              "made": made.load(Ordering::SeqCst) + extras_made,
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

/// The made terminals and pages.
fn extra_counts(extras: &[Extra]) -> (usize, usize) {
    let made = extras.iter().filter(|e| e.key.is_some());
    let terminals = made.clone().filter(|e| matches!(e.shows, Shows::Terminal { .. })).count();
    (terminals, made.count() - terminals)
}

/// One of the app's own `cmux` commands, run by this program on the app's daemon socket (derived
/// from the tag), with none of the caller's cmux or acpmux variables: a command typed in another
/// cmux's terminal never reaches that cmux or names its workspace. The JSON answer.
fn app_cli(target: &Target, args: &[&str]) -> Result<Value, String> {
    let socket = cmux_tui_core::server::try_default_socket_path(&target.app_session)
        .map_err(|e| format!("the {} app's daemon socket: {e:#}", target.tag))?;
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let mut command = cmux_process::Command::new(exe);
    for (k, _) in std::env::vars_os() {
        let k = k.to_string_lossy();
        if k.starts_with("CMUX_") || k.starts_with("ACPMUX_") {
            command.env_remove(k.as_ref());
        }
    }
    let output = command
        .arg("--socket")
        .arg(&socket)
        .arg("--json")
        .args(args)
        .output()
        .map_err(|e| format!("cmux {}: {e}", args.join(" ")))?;
    let stdout = String::from_utf8_lossy(&output.stdout);
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let why = if stderr.trim().is_empty() { stdout.trim() } else { stderr.trim() };
        return Err(format!("cmux {}: {}", args.join(" "), cut(why, 300)));
    }
    // The last JSON line: a retried mutation prints the first try's note before its answer.
    stdout
        .lines()
        .rev()
        .find_map(|l| serde_json::from_str::<Value>(l.trim()).ok())
        .ok_or_else(|| format!("cmux {}: no JSON answer: {}", args.join(" "), cut(&stdout, 300)))
}

fn cut(text: &str, max: usize) -> &str {
    acpmux::complete::cut(text, max)
}

/// One terminal or page workspace, in the background (no `--focus`), in its group; its key.
fn open_extra(target: &Target, extra: &Extra) -> Result<String, String> {
    let cwd = target.workspace_dir(&extra.name);
    std::fs::create_dir_all(&cwd).map_err(|e| format!("{}: {e}", cwd.display()))?;
    let cwd = cwd.to_string_lossy().into_owned();
    let created = match &extra.shows {
        Shows::Terminal { argv } => {
            let mut args = vec!["workspace", "create", "--name", &extra.name, "--cwd", &cwd, "--"];
            args.extend(argv.iter().map(String::as_str));
            app_cli(target, &args)?
        }
        Shows::Browser { .. } => {
            app_cli(target, &["workspace", "create", "--name", &extra.name, "--empty"])?
        }
    };
    let id = created
        .pointer("/value/workspace_id")
        .and_then(Value::as_str)
        .ok_or_else(|| format!("{}: no workspace in {created}", extra.name))?
        .to_owned();
    if let Shows::Browser { url } = &extra.shows {
        app_cli(target, &["workspace", &id, "open-url", "--url", url])?;
    }
    if let Some(group) = &extra.group {
        app_cli(target, &["workspace", "group", group, "add", "--workspace", &id])?;
    }
    let shown = app_cli(target, &["workspace", &id, "show"])?;
    shown
        .pointer("/extra/key")
        .and_then(Value::as_str)
        .map(str::to_owned)
        .ok_or_else(|| format!("{}: no key in {shown}", extra.name))
}

// ------------------------------------------------------------------ run

async fn drive(o: &Options, target: &Target) -> Result<Value, String> {
    let mut sessions = seated_sessions(&load_state(target));
    if sessions.is_empty() {
        return Err(format!("no mock chats yet: cmux dev stress-mock seed --tag {}", target.tag));
    }
    no_model_beside_turns(&acpmux::hub::harness_magic_on_now())?;
    let link = Arc::new(Link::new(target.clone()));
    link.first().await?;
    let busy: Arc<std::sync::Mutex<Vec<bool>>> =
        Arc::new(std::sync::Mutex::new(vec![false; sessions.len()]));
    let (started, ended, failed, lost) = (
        Arc::new(AtomicUsize::new(0)),
        Arc::new(AtomicUsize::new(0)),
        Arc::new(AtomicUsize::new(0)),
        Arc::new(AtomicUsize::new(0)),
    );
    let stop = Arc::new(AtomicBool::new(false));
    let began = Instant::now();
    // The chats `--churn` opened, for the turn loop to drive too.
    let (fresh_tx, mut fresh_rx) = tokio::sync::mpsc::unbounded_channel::<String>();
    let churned = Arc::new(AtomicUsize::new(0));
    // Owns the stop watcher, the churn and every turn; closed when the run ends.
    let scope = cmux_scope::Scope::new("stress-mock");
    {
        let stop = stop.clone();
        let signalled = stop_signal();
        scope.spawn_named("stress-mock-stop-signal", async move {
            signalled.await;
            stop.store(true, Ordering::SeqCst);
        });
    }
    if o.churn > 0 {
        let (link, target, stop, churned) =
            (link.clone(), target.clone(), stop.clone(), churned.clone());
        let (every, groups, seconds) = (Duration::from_secs(o.churn), o.groups, o.seconds);
        let mut rng = Rng::new(o.seed ^ 0xc4a1);
        scope.spawn_named("stress-mock-churn", async move {
            let done = || {
                stop.load(Ordering::SeqCst)
                    || seconds.is_some_and(|s| began.elapsed().as_secs() >= s)
            };
            while !done() {
                let napped = Instant::now();
                while !done() && napped.elapsed() < every {
                    let left = every.saturating_sub(napped.elapsed());
                    tokio::time::sleep(left.min(Duration::from_millis(250))).await;
                }
                if done() {
                    break;
                }
                let Some(client) = link.live(&done).await else { break };
                match churn_once(&client, &target, groups, &mut rng).await {
                    Ok(Some(session)) => {
                        churned.fetch_add(1, Ordering::SeqCst);
                        let _ = fresh_tx.send(session);
                    }
                    Ok(None) => {}
                    Err(why) => eprintln!("stress-mock: churn: {why}"),
                }
            }
        });
    }
    let mut rng = Rng::new(o.seed ^ 0x5eed);
    let mut last_say = Instant::now();
    let mut refused_by_magic: Option<String> = None;
    eprintln!(
        "stress-mock: driving {} mock chats in cmux DEV {} at {} turns/s, at most {} at once{}; Ctrl-C or SIGTERM stops",
        sessions.len(),
        target.tag,
        o.rate,
        o.active,
        if o.churn > 0 {
            format!(", one retired and one opened every {} s", o.churn)
        } else {
            String::new()
        }
    );
    let done =
        || stop.load(Ordering::SeqCst) || o.seconds.is_some_and(|s| began.elapsed().as_secs() >= s);
    while !done() {
        // The gap before the next turn, in short naps so a stop lands within a quarter second.
        let gap = Duration::from_millis(plan::gap_ms(&mut rng, o.rate));
        let napped = Instant::now();
        while !done() && napped.elapsed() < gap {
            let left = gap.saturating_sub(napped.elapsed());
            tokio::time::sleep(left.min(Duration::from_millis(250))).await;
        }
        if done() {
            break;
        }
        // The app's acpmux, connected again when a new DEV build replaced the app.
        let Some(client) = link.live(&done).await else { break };
        while let Ok(session) = fresh_rx.try_recv() {
            sessions.push(session);
            busy.lock().unwrap_or_else(std::sync::PoisonError::into_inner).push(false);
        }
        // The state file as it is now: `clear` ends the chats and removes it, so a chat it no
        // longer lists gets no new turn, and a run with none left stops.
        let listed = plan::still_listed(&sessions, &seated_sessions(&load_state(target)));
        if !listed.contains(&true) {
            eprintln!("stress-mock: stopping: no mock chats left (cleared)");
            break;
        }
        let pick = {
            let mut b = busy.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let running = b.iter().filter(|x| **x).count();
            let open = plan::closed_or_busy(&b, &listed);
            let pick = if running < o.active { plan::pick_idle(&mut rng, &open) } else { None };
            if let Some(i) = pick {
                b[i] = true;
            }
            pick
        };
        if let Some(i) = pick {
            let session = sessions[i].clone();
            let text = plan::prompt(&mut rng);
            let (busy, started, ended, failed, lost) =
                (busy.clone(), started.clone(), ended.clone(), failed.clone(), lost.clone());
            scope.spawn_named("stress-mock-turn", async move {
                let turn = one_turn(&client, &session, &text).await;
                started.fetch_add(1, Ordering::SeqCst);
                match turn {
                    Turn::Ended => ended.fetch_add(1, Ordering::SeqCst),
                    Turn::Refused => failed.fetch_add(1, Ordering::SeqCst),
                    Turn::Cut => lost.fetch_add(1, Ordering::SeqCst),
                };
                busy.lock().unwrap_or_else(std::sync::PoisonError::into_inner)[i] = false;
            });
        }
        if last_say.elapsed() >= Duration::from_secs(10) {
            last_say = Instant::now();
            // The settings are read at each use, so a feature turned on mid-run stops it here.
            if let Err(why) = no_model_beside_turns(&acpmux::hub::harness_magic_on_now()) {
                eprintln!("stress-mock: stopping: {why}");
                refused_by_magic = Some(why);
                break;
            }
            let running = busy
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .iter()
                .filter(|x| **x)
                .count();
            eprintln!(
                "stress-mock: {:.0} s: {running} running, {} turns done, {} failed to start, {} cut off by a relaunch, {} churned",
                began.elapsed().as_secs_f64(),
                ended.load(Ordering::SeqCst),
                failed.load(Ordering::SeqCst),
                lost.load(Ordering::SeqCst),
                churned.load(Ordering::SeqCst)
            );
        }
    }
    let _ = scope.close(Duration::from_secs(5)).await;
    if let Some(why) = refused_by_magic {
        return Err(why);
    }
    let reconnects = link.reconnects.load(Ordering::SeqCst);
    let say = format!(
        "stress-mock: stopped after {:.0} s: {} turns done, {} failed to start, {} cut off by a relaunch, {} churned, {reconnects} reconnects",
        began.elapsed().as_secs_f64(),
        ended.load(Ordering::SeqCst),
        failed.load(Ordering::SeqCst),
        lost.load(Ordering::SeqCst),
        churned.load(Ordering::SeqCst)
    );
    Ok(json!({
        "ok": true,
        "say": say,
        "turns": ended.load(Ordering::SeqCst),
        "failed": failed.load(Ordering::SeqCst),
        "cut": lost.load(Ordering::SeqCst),
        "churned": churned.load(Ordering::SeqCst),
        "reconnects": reconnects,
    }))
}

/// One step of `run --churn`: retires a random live seat (its workspace closed through the app's
/// daemon, its chat ended) and opens a new one in its place: no profile write and no config
/// reload, so acpmux keeps every other harness as it was. The new chat's session; None when no
/// seat is left (`clear` ran). A seat whose workspace would not close stays in the state, for
/// `clear`.
async fn churn_once(
    client: &acpmux::client::Client,
    target: &Target,
    groups: usize,
    rng: &mut Rng,
) -> Result<Option<String>, String> {
    let state = load_state(target);
    let live: Vec<&Seat> = state.seats.iter().filter(|s| s.session.is_some()).collect();
    let Some(last) = live.len().checked_sub(1) else { return Ok(None) };
    let old = live[rng.range(0, last as u64) as usize].clone();
    close_workspace(target, &old.key).await?;
    if let Some(session) = &old.session {
        // One it could not end is still on the mock's harness: `clear` finds it there.
        let _ = end_chat(client, session).await;
    }
    let index = plan::next_index(&state.seats, state.next_index);
    let mut seat = plan::seat_at(index, groups, uuid::Uuid::new_v4().to_string());
    let opened = open_seat(client, target, &seat).await;
    // `clear` removed the state meanwhile: the new chat is not kept.
    if !target.state_file().exists() {
        if let Ok(session) = &opened {
            let _ = close_workspace(target, &seat.key).await;
            let _ = end_chat(client, session).await;
        }
        return Ok(None);
    }
    let mut state = load_state(target);
    state.seats.retain(|s| s.key != old.key);
    state.next_index = state.next_index.max(index + 1);
    let made = match opened {
        Ok(session) => {
            seat.session = Some(session.clone());
            state.seats.push(seat);
            Ok(Some(session))
        }
        Err(why) => Err(format!("retired {}, and no chat opened in its place: {why}", old.name)),
    };
    save_state(target, &state)?;
    made
}

/// Closes the workspace `key` in the DEV app, its terminals too, through the app's own daemon
/// socket (derived from the tag). True when this closed it, false when it was already gone; a
/// refusal is tried twice more, then returned.
async fn close_workspace(target: &Target, key: &str) -> Result<bool, String> {
    let socket = cmux_tui_core::server::try_default_socket_path(&target.app_session)
        .map_err(|e| format!("the {} app's daemon socket: {e:#}", target.tag))?;
    let global = GlobalArgs { socket: Some(socket), ..GlobalArgs::default() };
    let mut last = String::new();
    for attempt in 0..3u32 {
        let request = json!({"cmd": "close-workspace", "key": key, "end_terminals": true});
        let g = global.clone();
        match tokio::task::spawn_blocking(move || super::ext::daemon_call(&g, request)).await {
            Ok(Ok(Ok(_))) => return Ok(true),
            Ok(Ok(Err(refused))) if refused.contains("unknown workspace key") => return Ok(false),
            Ok(Ok(Err(refused))) => last = refused,
            Ok(Err(e)) => last = e,
            Err(e) => last = e.to_string(),
        }
        if attempt < 2 {
            // Retry backoff for a busy or restarting daemon, not a wait for a known event.
            tokio::time::sleep(Duration::from_millis(500 << attempt)).await;
        }
    }
    Err(format!("workspace {key} would not close: {last}"))
}

/// Ends the chat `session` for good (`_acpmux/kill` with purge).
async fn end_chat(client: &acpmux::client::Client, session: &str) -> Result<(), String> {
    client
        .request(acpmux::rpc::method::MUX_KILL, json!({"sessionId": session, "purge": true}))
        .await
        .map(|_| ())
        .map_err(|e| format!("{session}: {e:#}"))
}

/// The DEV app's acpmux for `run`. A new DEV build replaces and relaunches the app (its daemon
/// with it), which closes this connection: the next turn waits until the relaunched app answers
/// on the same tag-derived socket, instead of sending every prompt to a closed connection.
struct Link {
    target: Target,
    client: tokio::sync::Mutex<Option<Arc<acpmux::client::Client>>>,
    reconnects: AtomicUsize,
}

/// The longest wait between two tries to reach a relaunching app.
const RECONNECT_MAX: Duration = Duration::from_secs(5);

impl Link {
    fn new(target: Target) -> Self {
        Self { target, client: tokio::sync::Mutex::new(None), reconnects: AtomicUsize::new(0) }
    }

    /// The first connection: a target that is not running is an error, as before.
    async fn first(&self) -> Result<(), String> {
        *self.client.lock().await = Some(connect(&self.target).await?);
        Ok(())
    }

    /// [`Self::live`], given up after `wait`.
    async fn within(&self, wait: Duration) -> Result<Arc<acpmux::client::Client>, String> {
        let until = Instant::now() + wait;
        let done = || Instant::now() >= until;
        self.live(&done).await.ok_or_else(|| {
            format!("the {} app's acpmux did not answer for {} s", self.target.tag, wait.as_secs())
        })
    }

    /// A connection that is still open, made again after the app went away; None once `done`.
    async fn live(&self, done: &dyn Fn() -> bool) -> Option<Arc<acpmux::client::Client>> {
        let mut held = self.client.lock().await;
        if let Some(client) = held.as_ref().filter(|c| !c.is_closed()) {
            return Some(client.clone());
        }
        *held = None;
        eprintln!(
            "stress-mock: the {} app's acpmux went away (a new DEV build?); waiting for it to come back",
            self.target.tag
        );
        let (gone, mut wait) = (Instant::now(), Duration::from_millis(250));
        while !done() {
            match connect(&self.target).await {
                Ok(client) => {
                    self.reconnects.fetch_add(1, Ordering::SeqCst);
                    eprintln!(
                        "stress-mock: connected again after {:.0} s",
                        gone.elapsed().as_secs_f64()
                    );
                    *held = Some(client.clone());
                    return Some(client);
                }
                Err(_) => {
                    // Retry backoff while the app restarts, not a wait for a known event.
                    tokio::time::sleep(wait).await;
                    wait = (wait * 2).min(RECONNECT_MAX);
                }
            }
        }
        None
    }
}

/// Ctrl-C (SIGINT) or SIGTERM, the two ways a shell or a supervisor stops `run`. Both are
/// listened for from the call on (not from the first poll), so a signal that comes before the
/// watcher task runs still stops the run.
fn stop_signal() -> impl std::future::Future<Output = ()> {
    #[cfg(unix)]
    let listeners = {
        use tokio::signal::unix::{SignalKind, signal};
        (signal(SignalKind::interrupt()).ok(), signal(SignalKind::terminate()).ok())
    };
    async move {
        #[cfg(unix)]
        if let (Some(mut int), Some(mut term)) = listeners {
            tokio::select! {
                _ = int.recv() => {}
                _ = term.recv() => {}
            }
            return;
        }
        let _ = tokio::signal::ctrl_c().await;
    }
}

/// How one turn went.
#[derive(Debug, PartialEq, Eq)]
enum Turn {
    /// Sent, started and ended.
    Ended,
    /// acpmux refused the prompt.
    Refused,
    /// The connection closed under it (the app was relaunched): its end was not seen.
    Cut,
}

/// Sends `text` to `session` and waits until its turn ends (or 10 minutes pass).
async fn one_turn(client: &Arc<acpmux::client::Client>, session: &str, text: &str) -> Turn {
    let id = uuid::Uuid::new_v4().to_string();
    if acpmux::deliver::deliver(client.clone(), session, text, &id, false, None).await.is_err() {
        return if client.is_closed() { Turn::Cut } else { Turn::Refused };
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
    if client.is_closed() { Turn::Cut } else { Turn::Ended }
}

// ------------------------------------------------------------------ status, clear

fn status(target: &Target) -> Result<Value, String> {
    let state = load_state(target);
    let live = state.seats.iter().filter(|s| s.session.is_some()).count();
    let groups: std::collections::BTreeSet<&str> =
        state.seats.iter().filter_map(|s| s.group.as_deref()).collect();
    let (terminals, pages) = extra_counts(&state.extras);
    let profile = target.profile_file();
    let codex_taken = target.codex_taken_by_mock();
    let say = format!(
        "stress-mock: cmux DEV {}: {live} mock chats, {terminals} terminals and {pages} pages in {} groups; mock {}; harness {PROFILE} {}{}; acpmux {}",
        target.tag,
        groups.len(),
        if state.mock.is_empty() { "-" } else { &state.mock },
        if profile.exists() { "in place" } else { "off" },
        if codex_taken {
            "; an older seed's mock still stands in Codex's ids (clear takes it off)"
        } else {
            ""
        },
        target.acpmux_socket.display()
    );
    Ok(json!({"ok": true, "say": say, "chats": live, "terminals": terminals, "pages": pages,
              "groups": groups, "mock": state.mock, "harness": PROFILE,
              "profile": profile.exists().then_some(&profile), "codexTakenByMock": codex_taken,
              "acpmux": target.acpmux_socket, "app": target.app_socket, "state": target.state_file()}))
}

/// How long `clear` waits for the app's acpmux to answer again before it gives up.
const CLEAR_WAIT: Duration = Duration::from_secs(30);

async fn clear(target: &Target) -> Result<Value, String> {
    let mut state = load_state(target);
    let link = Link::new(target.clone());
    link.first().await?;
    let (mut closed, mut ended) = (0, 0);
    // The workspaces, by key: every seat's, terminal's and page's. One that will not close stays
    // listed.
    let keys: Vec<String> = state
        .seats
        .iter()
        .map(|s| s.key.clone())
        .chain(state.extras.iter().filter_map(|e| e.key.clone()))
        .collect();
    let (mut stuck, mut refusal) = (Vec::<String>::new(), None);
    for key in &keys {
        match close_workspace(target, key).await {
            Ok(true) => closed += 1,
            Ok(false) => {}
            Err(why) => {
                refusal.get_or_insert(why);
                stuck.push(key.clone());
            }
        }
    }
    // The chats: the seats', and every other one acpmux has that is the rig's (a seat dropped
    // from the state, a seed stopped part way, an older seed's chats under Codex's ids). On
    // 2026-12-05 a clear that ignored failed kills ended 88 of 500 and said ok: the other 412
    // stayed live on the build's `codex` harness.
    let mut chats: std::collections::BTreeSet<String> =
        seated_sessions(&state).into_iter().collect();
    chats.extend(rig_sessions(&link.within(CLEAR_WAIT).await?, target).await?);
    for session in &chats {
        if end_chat_on(&link, session).await {
            ended += 1;
        }
    }
    let left = rig_sessions(&link.within(CLEAR_WAIT).await?, target).await?;
    if stuck.is_empty() && left.is_empty() {
        let _ = std::fs::remove_file(target.state_file());
        let _ = std::fs::remove_dir_all(target.projects());
        // The mock's harness is gone, and the build's Codex is its own again.
        target.restore_profile()?;
        if let Ok(client) = link.within(CLEAR_WAIT).await {
            let _ = reload_config(&client).await;
        }
        let say = format!(
            "stress-mock: cmux DEV {}: closed {closed} workspaces, ended {ended} chats, none left",
            target.tag
        );
        return Ok(json!({"ok": true, "say": say, "closed": closed, "ended": ended, "left": 0}));
    }
    // What is left stays listed, and the mock's profile stays: a chat left on an older seed's
    // Codex ids would run the real Codex once they are the build's own again.
    state
        .seats
        .retain(|s| stuck.contains(&s.key) || s.session.as_ref().is_some_and(|x| left.contains(x)));
    state.extras.retain(|e| e.key.as_ref().is_some_and(|k| stuck.contains(k)));
    save_state(target, &state)?;
    Err(format!(
        "closed {closed} workspaces and ended {ended} chats, but {} workspaces would not close{} \
         and {} chats are still there; the mock's profile stays until they are gone: run clear \
         again",
        stuck.len(),
        refusal.map(|why| format!(" ({why})")).unwrap_or_default(),
        left.len()
    ))
}

/// Every chat acpmux lists that is the rig's: on the mock's harness, or in the rig's project
/// folders (where an older seed's chats under Codex's ids ran).
async fn rig_sessions(
    client: &acpmux::client::Client,
    target: &Target,
) -> Result<Vec<String>, String> {
    let reply = client
        .whole_list(acpmux::rpc::method::MUX_SESSIONS, json!({}))
        .await
        .map_err(|e| format!("acpmux did not list its chats: {e:#}"))?;
    Ok(rig_rows(&reply, &target.projects()))
}

/// The session ids in a `_acpmux/sessions` reply that are the rig's ([`rig_sessions`]).
fn rig_rows(reply: &Value, projects: &Path) -> Vec<String> {
    let rows = reply.get("sessions").and_then(Value::as_array).into_iter().flatten();
    rows.filter(|row| {
        row.get("harness").and_then(Value::as_str) == Some(PROFILE)
            || row
                .get("cwd")
                .and_then(Value::as_str)
                .is_some_and(|c| Path::new(c).starts_with(projects))
    })
    .filter_map(|row| row.get("sessionId").and_then(Value::as_str).map(str::to_owned))
    .collect()
}

/// [`end_chat`], tried three times, each on a connection made again when the app went away.
async fn end_chat_on(link: &Link, session: &str) -> bool {
    for attempt in 0..3u32 {
        let Ok(client) = link.within(CLEAR_WAIT).await else { return false };
        if end_chat(&client, session).await.is_ok() {
            return true;
        }
        if attempt < 2 {
            // Retry backoff for a busy or restarting daemon, not a wait for a known event.
            tokio::time::sleep(Duration::from_millis(500 << attempt)).await;
        }
    }
    false
}

/// Exposed for tests: the options a command line parses to.
#[cfg(test)]
fn parse_for_test(args: &[&str]) -> Result<Options, String> {
    Options::parse(&args.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>())
}

#[cfg(test)]
#[path = "stress_mock_tests.rs"]
mod tests;
