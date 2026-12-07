//! `cmux dev stress-mock`: hundreds of busy Codex chats in a tagged DEV app, driven by
//! `cmux-mock-codex` (no model, no network, no account), so the Mac and the iPhone can be tested
//! under load without spending anyone's usage.
//!
//! ```text
//! cmux dev stress-mock seed   --tag TAG [--count 500] [--groups 8] [--mock PATH] [--speed 1]
//!                             [--approval-timeout 120] [--seed N] [--terminals 0] [--browsers 0]
//!                             [--pool] [--json]
//! cmux dev stress-mock run    --tag TAG [--rate 2] [--active 80] [--seconds N]
//! cmux dev stress-mock status --tag TAG [--json]
//! cmux dev stress-mock clear  --tag TAG [--json]
//! ```
//!
//! `seed` makes the mock that build's `codex`, under each name acpmux gives Codex (`codex.toml`,
//! `codex-app-server.toml`, `codex-acp.toml` in `<ACPMUX_HOME>/harnesses`: a DEV build's own
//! folder, read by no other build; one it had is set aside until `clear`), so nothing above acpmux
//! can tell it from Codex and no Codex the daemon starts is the person's; it stops unless acpmux then
//! lists the mock for every Codex harness. Then it
//! makes COUNT chats on it, each in its own background workspace spread over GROUPS sidebar groups
//! (`agent.openSessionWorkspace`, never focused); `--terminals` and `--browsers` add that many
//! workspaces beside them, each a terminal that keeps drawing (`top`, `vm_stat`, a build log) or
//! a browser tab on a public page, in the same groups. `run` keeps sending prompts to idle chats at RATE
//! turns a second, at most ACTIVE at once, so turns start and end at random; Ctrl-C stops it. When
//! the DEV app is replaced and relaunched (a new DEV build), `run` connects again and goes on. `clear`
//! closes the workspaces (the terminals and pages too), ends their chats and gives the build its
//! Codex back. The made state is in
//! `<ACPMUX_HOME>/stress-mock/state.json`.
//!
//! `seed --pool` sets `CMUX_MOCK_CODEX_POOL=1` in the mock's profiles, so the mock offers
//! `app-server --listen unix://PATH` and acpmux runs the chats through its Codex pool (one shared
//! mock server for up to 32 chats, a relay per chat) instead of a mock process per chat. acpmux's
//! daemon asks the mock for its help with its own environment, not the profile's, so the tagged
//! app must be started with `CMUX_MOCK_CODEX_POOL=1` too; `status` counts the shared servers
//! listening (`poolServers`), which is 0 when the daemon was not told. Without `--pool` nothing
//! changes: an app-server per chat.
//!
//! `run` ends with a summary: `turns` that ended (by how in `ends`: completed, failed by the
//! harness, cut by an approval nobody answered, `approval_timeouts`), prompts acpmux refused
//! (`failed`, the first of them with their error text in `failures`), and `carried_over`, the
//! chats an earlier `run` left mid-turn, which get no prompt until that turn ends.
//!
//! Only a tagged DEV build is a target (`--tag`): NIGHTLY, release, RC and an untagged DEV build are
//! refused, and so is `/tmp/cmux-debug.sock`. Every socket is derived from the tag, never from the
//! caller's environment, so a command typed in another cmux's terminal cannot reach that cmux.

mod plan;
mod tally;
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
          --pool: the chats share mock servers through acpmux's Codex pool (start the app with
          CMUX_MOCK_CODEX_POOL=1 too)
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
    terminals: usize,
    browsers: usize,
    pool: bool,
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
            terminals: 0,
            browsers: 0,
            pool: false,
            json: false,
        };
        let mut it = flags.iter();
        while let Some(flag) = it.next() {
            if flag == "--json" {
                o.json = true;
                continue;
            }
            if flag == "--pool" {
                o.pool = true;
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
    /// Whether the seed asked for acpmux's Codex pool (`--pool`).
    #[serde(default)]
    pool: bool,
    seats: Vec<Seat>,
    /// The terminals and pages beside the chats.
    #[serde(default)]
    extras: Vec<Extra>,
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

/// Stops the seed unless every Codex harness acpmux now lists (`_acpmux/harnesses`) runs the mock:
/// a Codex profile the build reads under another name (the person's folder) would start their real
/// Codex for a chat or a model list.
async fn only_the_mock_is_codex(
    client: &acpmux::client::Client,
    mock: &Path,
    folder: &Path,
) -> Result<(), String> {
    let list = client
        .request(acpmux::rpc::method::MUX_HARNESSES, json!({}))
        .await
        .map_err(|e| format!("acpmux did not list its harnesses: {e:#}"))?;
    let real = not_the_mock(&list, mock);
    if real.is_empty() {
        return Ok(());
    }
    Err(format!(
        "these Codex harnesses still run another program than the mock {}: {}; give each a \
         profile running the mock in {}, then seed again",
        mock.display(),
        real.join(", "),
        folder.display()
    ))
}

/// The Codex harnesses (family `codex`, or a program named `codex*`) in a `_acpmux/harnesses`
/// reply whose program is not `mock`.
fn not_the_mock(list: &Value, mock: &Path) -> Vec<String> {
    let Some(map) = list.get("harnesses").and_then(Value::as_object) else { return vec![] };
    map.iter()
        .filter(|(_, h)| {
            let program = h.pointer("/argv/0").and_then(Value::as_str).unwrap_or_default();
            let named = Path::new(program)
                .file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with("codex"));
            let family = h.get("family").and_then(Value::as_str) == Some(PROFILE);
            (named || family) && Path::new(program) != mock
        })
        .map(|(name, h)| {
            format!("{name} ({})", h.pointer("/argv/0").and_then(Value::as_str).unwrap_or("?"))
        })
        .collect()
}

async fn seed(o: &Options, target: &Target) -> Result<Value, String> {
    no_model_beside_turns(&acpmux::hub::harness_magic_on_now())?;
    let mock = target::mock_binary(o.mock.as_deref())?;
    let profile = target.write_profile(&mock, o.speed, o.approval_timeout, o.pool)?;
    let client = connect(target).await?;
    client
        .request(acpmux::rpc::method::MUX_RELOAD_CONFIG, json!({}))
        .await
        .map_err(|e| format!("acpmux did not reload its harnesses: {e:#}"))?;
    let folder = profile.parent().unwrap_or(&target.acpmux_home);
    only_the_mock_is_codex(&client, &mock, folder).await?;

    let mut state = load_state(target);
    state.tag.clone_from(&target.tag);
    state.mock = mock.to_string_lossy().into_owned();
    state.pool = o.pool;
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
        let Some(seat) = state.seats.get(i).cloned() else { continue };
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
                if let Some(seat) = state.seats.get_mut(i) {
                    seat.session = Some(session);
                }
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
        let Some(extra) = state.extras.get(i).filter(|e| e.key.is_none()).cloned() else {
            continue;
        };
        let t = target.clone();
        match tokio::task::spawn_blocking(move || open_extra(&t, &extra)).await {
            Ok(Ok(key)) => {
                if let Some(made) = state.extras.get_mut(i) {
                    made.key = Some(key);
                }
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
        "stress-mock: {live} mock Codex chats, {terminals} terminals and {pages} pages in cmux DEV {} ({} new in {:.0} s, {} failed); profile {}; next: cmux dev stress-mock run --tag {} --rate 2",
        target.tag,
        made.load(Ordering::SeqCst) + extras_made,
        started.elapsed().as_secs_f64(),
        failures.len(),
        profile.display(),
        target.tag,
    );
    if live == 0 && !failures.is_empty() {
        return Err(format!("no chat was made: {}", failures.first().map_or("", String::as_str)));
    }
    Ok(json!({"ok": true, "say": say, "chats": live, "terminals": terminals, "pages": pages,
              "made": made.load(Ordering::SeqCst) + extras_made,
              "failed": failures.len(), "firstFailure": failures.first(), "profile": profile,
              "mock": mock, "pool": o.pool, "state": target.state_file()}))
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
    let seated = load_state(target);
    let sessions = seated_sessions(&seated);
    // Each chat's workspace name, beside its session: what a refused start is listed under.
    let names: Arc<Vec<String>> = Arc::new(
        seated.seats.iter().filter(|s| s.session.is_some()).map(|s| s.name.clone()).collect(),
    );
    if sessions.is_empty() {
        return Err(format!("no mock chats yet: cmux dev stress-mock seed --tag {}", target.tag));
    }
    no_model_beside_turns(&acpmux::hub::harness_magic_on_now())?;
    let link = Link::new(target.clone());
    link.first().await?;
    let busy: Arc<std::sync::Mutex<Vec<bool>>> =
        Arc::new(std::sync::Mutex::new(vec![false; sessions.len()]));
    let (started, ended, failed, lost) = (
        Arc::new(AtomicUsize::new(0)),
        Arc::new(AtomicUsize::new(0)),
        Arc::new(AtomicUsize::new(0)),
        Arc::new(AtomicUsize::new(0)),
    );
    let failures = Arc::new(std::sync::Mutex::new(tally::Failures::default()));
    let ends = Arc::new(std::sync::Mutex::new(tally::Ends::default()));
    let stop = Arc::new(AtomicBool::new(false));
    // Owns the stop watcher and every turn; closed when the run ends.
    let scope = cmux_scope::Scope::new("stress-mock");
    {
        let stop = stop.clone();
        let signalled = stop_signal();
        scope.spawn_named("stress-mock-stop-signal", async move {
            signalled.await;
            stop.store(true, Ordering::SeqCst);
        });
    }
    // Asked after the stop signals are listened for, so a stop during the list still lands.
    // The chats an earlier run left mid-turn (most wait on an approval nobody answers): they get
    // no prompt until acpmux lists them idle again, and do not count against `--active`.
    let mut held = match link.live(&|| false).await {
        Some(client) => mid_turn_now(&client, &sessions).await,
        None => vec![false; sessions.len()],
    };
    let carried_over = held.iter().filter(|h| **h).count();
    if carried_over > 0 {
        eprintln!(
            "stress-mock: {carried_over} chats are mid-turn from an earlier run; they get no prompt until that turn ends"
        );
    }
    let mut rng = Rng::new(o.seed ^ 0x5eed);
    let began = Instant::now();
    let mut last_say = Instant::now();
    let mut refused_by_magic: Option<String> = None;
    eprintln!(
        "stress-mock: driving {} mock chats in cmux DEV {} at {} turns/s, at most {} at once; Ctrl-C or SIGTERM stops",
        sessions.len(),
        target.tag,
        o.rate,
        o.active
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
            let open: Vec<bool> = plan::closed_or_busy(&b, &listed)
                .into_iter()
                .zip(held.iter().chain(std::iter::repeat(&false)))
                .map(|(closed, held)| closed || *held)
                .collect();
            let pick = if running < o.active { plan::pick_idle(&mut rng, &open) } else { None };
            if let Some(slot) = pick.and_then(|i| b.get_mut(i)) {
                *slot = true;
            }
            pick
        };
        if let Some((i, session)) = pick.and_then(|i| Some((i, sessions.get(i)?.clone()))) {
            let text = plan::prompt(&mut rng);
            let (busy, started, ended, failed, lost) =
                (busy.clone(), started.clone(), ended.clone(), failed.clone(), lost.clone());
            let (failures, ends, names) = (failures.clone(), ends.clone(), names.clone());
            let turn_client = client.clone();
            scope.spawn_named("stress-mock-turn", async move {
                let turn = one_turn(&turn_client, &session, &text).await;
                started.fetch_add(1, Ordering::SeqCst);
                match turn {
                    Turn::Ended(end) => {
                        ends.lock().unwrap_or_else(std::sync::PoisonError::into_inner).count(end);
                        ended.fetch_add(1, Ordering::SeqCst)
                    }
                    Turn::Refused(error) => {
                        let chat = names.get(i).map_or("", String::as_str);
                        let say = failures
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .record(chat, &session, &error, began.elapsed().as_secs_f64());
                        if say {
                            eprintln!(
                                "stress-mock: {chat} failed to start: {}",
                                tally::bounded(&error)
                            );
                        }
                        failed.fetch_add(1, Ordering::SeqCst)
                    }
                    Turn::Cut => lost.fetch_add(1, Ordering::SeqCst),
                };
                if let Some(slot) =
                    busy.lock().unwrap_or_else(std::sync::PoisonError::into_inner).get_mut(i)
                {
                    *slot = false;
                }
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
            // The chats held back are asked about again: one list, only while any is held.
            if held.contains(&true) {
                held = mid_turn_now(&client, &sessions)
                    .await
                    .into_iter()
                    .zip(&held)
                    .map(|(now, was)| now && *was)
                    .collect();
            }
            eprintln!(
                "stress-mock: {:.0} s: {running} running, {} turns done ({} cut by an unanswered approval), {} failed to start, {} cut off by a relaunch, {} still mid-turn from before",
                began.elapsed().as_secs_f64(),
                ended.load(Ordering::SeqCst),
                ends.lock().unwrap_or_else(std::sync::PoisonError::into_inner).approval_timeouts,
                failed.load(Ordering::SeqCst),
                lost.load(Ordering::SeqCst),
                held.iter().filter(|h| **h).count()
            );
        }
    }
    let _ = scope.close(Duration::from_secs(5)).await;
    if let Some(why) = refused_by_magic {
        return Err(why);
    }
    let reconnects = link.reconnects.load(Ordering::SeqCst);
    let say = format!(
        "stress-mock: stopped after {:.0} s: {} turns done ({} cut by an unanswered approval), {} failed to start, {} cut off by a relaunch, {reconnects} reconnects",
        began.elapsed().as_secs_f64(),
        ended.load(Ordering::SeqCst),
        ends.lock().unwrap_or_else(std::sync::PoisonError::into_inner).approval_timeouts,
        failed.load(Ordering::SeqCst),
        lost.load(Ordering::SeqCst)
    );
    let failures = failures.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let ends = ends.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    Ok(summary(
        say,
        [ended.load(Ordering::SeqCst), failed.load(Ordering::SeqCst), lost.load(Ordering::SeqCst)],
        reconnects,
        &failures,
        &ends,
        carried_over,
    ))
}

/// `run`'s summary. `turns`, `failed`, `cut` and `reconnects` are as they always were (`counts`
/// is the first three); the rest say why: the refused starts with their error text, how the
/// ended turns ended, and how many chats an earlier run had left mid-turn.
fn summary(
    say: String,
    counts: [usize; 3],
    reconnects: usize,
    failures: &tally::Failures,
    ends: &tally::Ends,
    carried_over: usize,
) -> Value {
    let [turns, failed, cut] = counts;
    json!({
        "ok": true,
        "say": say,
        "turns": turns,
        "failed": failed,
        "cut": cut,
        "reconnects": reconnects,
        "failures": failures.listed(),
        "ends": ends.listed(),
        "approval_timeouts": ends.approval_timeouts,
        "carried_over": carried_over,
    })
}

/// Which of `sessions` acpmux lists as mid-turn now (one `_acpmux/sessions` list). When the
/// list cannot be read none is: the run goes on as if every chat were idle, as it always did.
async fn mid_turn_now(client: &acpmux::client::Client, sessions: &[String]) -> Vec<bool> {
    match acpmux::deliver::sessions(client).await {
        Ok(rows) => tally::mid_turn(sessions, &rows),
        Err(_) => vec![false; sessions.len()],
    }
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
    /// Sent, started and ended; how.
    Ended(tally::End),
    /// acpmux refused the prompt; why.
    Refused(String),
    /// The connection closed under it (the app was relaunched): its end was not seen.
    Cut,
}

/// Sends `text` to `session` and waits until its turn ends (or 10 minutes pass).
async fn one_turn(client: &Arc<acpmux::client::Client>, session: &str, text: &str) -> Turn {
    let id = uuid::Uuid::new_v4().to_string();
    if let Err(error) =
        acpmux::deliver::deliver(client.clone(), session, text, &id, false, None).await
    {
        return if client.is_closed() { Turn::Cut } else { Turn::Refused(format!("{error:#}")) };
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
    // An approval the mock asks for is answered by nobody here: the chat waits on it until the
    // mock's own timeout ends the turn. Seeing that wait is what tells such an end from another.
    let first =
        wait(json!(["ready", "closed", "permission"]), 600_000).await.unwrap_or(Value::Null);
    let asked = tally::waits_on_approval(&first);
    // The chat's row once it is ready again names its last turn.
    let last = if asked {
        wait(json!(["ready", "closed"]), 600_000).await.unwrap_or(Value::Null)
    } else {
        first
    };
    if client.is_closed() {
        return Turn::Cut;
    }
    Turn::Ended(tally::end_of(&last, &id, asked))
}

// ------------------------------------------------------------------ status, clear

fn status(target: &Target) -> Result<Value, String> {
    let state = load_state(target);
    let live = state.seats.iter().filter(|s| s.session.is_some()).count();
    let groups: std::collections::BTreeSet<&str> =
        state.seats.iter().filter_map(|s| s.group.as_deref()).collect();
    let (terminals, pages) = extra_counts(&state.extras);
    let pool_servers = target.pool_servers();
    let say = format!(
        "stress-mock: cmux DEV {}: {live} mock chats, {terminals} terminals and {pages} pages in {} groups; mock {}{}; acpmux {}",
        target.tag,
        groups.len(),
        if state.mock.is_empty() { "-" } else { &state.mock },
        if state.pool {
            format!(" through acpmux's Codex pool ({pool_servers} shared servers listening)")
        } else {
            String::new()
        },
        target.acpmux_socket.display()
    );
    Ok(json!({"ok": true, "say": say, "chats": live, "terminals": terminals, "pages": pages,
              "groups": groups, "mock": state.mock, "pool": state.pool, "poolServers": pool_servers,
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
    for extra in &mut state.extras {
        let Some(key) = extra.key.take() else { continue };
        let request = json!({"cmd": "close-workspace", "key": key, "end_terminals": true});
        let g = global.clone();
        if let Ok(Ok(Ok(_))) =
            tokio::task::spawn_blocking(move || super::ext::daemon_call(&g, request)).await
        {
            closed += 1;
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
