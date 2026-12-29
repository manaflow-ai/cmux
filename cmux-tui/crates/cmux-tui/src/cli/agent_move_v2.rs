//! `cmux move SESSION --to cloud` and `cmux move SESSION --to here` on Cloud v2.
//!
//! #76577 removed Cloud v1 from cmux NEXT, and with it the app verbs `agent_move_cloud.rs` routes
//! through: `cloud list-machines` (`cloudListMachines`), `cloud move` and `cloud bring-back`. A
//! NIGHTLY answers `cloudListMachines unavailable`, which `agent_move_cloud` read as
//! `cloud.list_unread` forever (Chat move readback, run 48075780198). Cloud v2 moves a chat of the
//! app's acpmux with its own command line beside this `cmux`, the bundled `cmux-cloud-v2-bridge`:
//! `move --session SESSION --on cloud|local --json` (cloud-ts/apps/cmux-bridge/src/moves.ts
//! `place`), answering `{"status": "moved"|"already", "place", ...}` or `{"error": {...}}`.
//!
//! This file runs that move for each named chat when the bridge is beside this binary (a bundled
//! app), signed in as the app is: Cloud v2 at the app's `<api_origin>/v1/cloud/v2`, its token from
//! `cmux --json auth token`, the app's acpmux socket. `--to NAME`/`vm:ID`, `--from`, `--all-idle`
//! and `auto` keep their routes in `agent_move_cloud.rs` and `agent_move.rs`.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use cmux_json::JsonSet as _;
use cmux_process::Command;
use serde_json::{Value, json};

use super::agent_move_cloud::Ask;
use super::{GlobalArgs, OutputMode, wire};

/// The bridge's own name beside `cmux` in an app bundle (acpmux `config::discover::CLOUD_V2_BRIDGE_BIN`).
pub(super) const BRIDGE_BIN: &str = "cmux-cloud-v2-bridge";
/// A move copies the chat's folder and resumes it: the bound of `agent_move`'s acpmux move.
const MOVE_DEADLINE: Duration = Duration::from_secs(20 * 60);
/// The bridge's refusal of `--on local` for a chat it never moved: the chat is already here.
const NEVER_MOVED: &str = "has not been in Cloud";
/// This runner's model logins never go with a move (the bridge would send them from its env).
const DROPPED_ENV: &[&str] = &[
    "CLAUDE_CODE_OAUTH_TOKEN",
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    "OPENAI_API_KEY",
    "CMUX_CLOUD_V2_CREDENTIALS_COMMAND",
    "CMUX_CLOUD_V2_TOKEN",
    // Only the seed this cmux minted for its own bridge, never one it inherited.
    "CMUX_CLOUD_V2_TOKEN_SEED",
];

/// Where Cloud v2 puts a chat for `--to TARGET`: `cloud` for `--to cloud`, `local` for `--to here`
/// with no `--from`; None for every other move (a named machine, a peer, `auto`, `--all-idle`).
pub(super) fn place_for(ask: &Ask<'_>) -> Option<&'static str> {
    if ask.all_idle || ask.sessions.is_empty() {
        return None;
    }
    match (ask.target, ask.from) {
        ("cloud", None) => Some("cloud"),
        ("local", None) => Some("local"),
        _ => None,
    }
}

/// The bridge beside `exe` (the running `cmux`), when this `cmux` is a bundled app's.
pub(super) fn bridge_beside(exe: &Path) -> Option<PathBuf> {
    let bridge = exe.parent()?.join(BRIDGE_BIN);
    bridge.is_file().then_some(bridge)
}

/// Cloud v2's address on the app's API (`CloudAccountAPI.mount`, the one the app gives its bridge).
pub(super) fn cloud_v2_url(api_origin: &str) -> String {
    format!("{}/v1/cloud/v2", api_origin.trim_end_matches('/'))
}

/// The bridge's words for one chat; `--force` and `--interrupt` go along when asked.
pub(super) fn bridge_words(session: &str, on: &str, options: &[String]) -> Vec<String> {
    let mut words: Vec<String> =
        ["move", "--session", session, "--on", on, "--json"].map(str::to_owned).into();
    for flag in ["--force", "--interrupt"] {
        if options.iter().any(|option| option == flag) {
            words.push(flag.to_owned());
        }
    }
    words
}

/// One chat's move as the bridge answered it.
#[derive(Debug, PartialEq)]
pub(super) enum Answer {
    /// `moved` or `already`, at `place`.
    Placed { status: String, place: String, body: Value },
    /// The bridge refused or failed: its error, as the CLI's `--json` error.
    Failed(Value),
}

/// Reads the bridge's stdout for `--on on` (exit `code`).
pub(super) fn read_answer(code: Option<i32>, on: &str, stdout: &str, stderr: &str) -> Answer {
    let value: Value = stdout
        .lines()
        .rev()
        .find_map(|line| serde_json::from_str(line.trim()).ok())
        .unwrap_or(Value::Null);
    let status = value.get("status").and_then(Value::as_str);
    if code == Some(0) && matches!(status, Some("moved" | "already")) {
        let place = value.get("place").and_then(Value::as_str).unwrap_or(on).to_owned();
        return Answer::Placed {
            status: status.unwrap_or_default().to_owned(),
            place,
            body: value,
        };
    }
    let error = value.get("error").cloned().unwrap_or(Value::Null);
    let message = error
        .get("message")
        .and_then(Value::as_str)
        .or_else(|| error.as_str())
        .map(str::to_owned)
        .unwrap_or_else(|| {
            let tail = stderr.trim();
            if tail.is_empty() {
                format!("Cloud v2's move exited {code:?} with no answer")
            } else {
                tail.lines().last().unwrap_or(tail).to_owned()
            }
        });
    if on == "local" && message.contains(NEVER_MOVED) {
        return Answer::Placed {
            status: "already".into(),
            place: "local".into(),
            body: json!({"status": "already", "place": "local"}),
        };
    }
    let code = error.get("code").and_then(Value::as_str).unwrap_or("move.cloud_v2_failed");
    // The server's own details (a Cloud refusal's route facts) go along; timings are the bridge's.
    let mut details = match error.get("details") {
        Some(Value::Object(server)) => Value::Object(server.clone()),
        _ => json!({}),
    };
    if let Some(steps) = value.get("steps") {
        details.set("timings", json!({"steps": steps, "bridge_ms": value.get("totalMs")}));
    }
    Answer::Failed(
        json!({"code": code, "message": message, "details": details, "retryable": false}),
    )
}

/// One line for a person.
pub(super) fn human_line(session: &str, status: &str, place: &str) -> String {
    let at = if place == "cloud" { "in Cloud" } else { "on this computer" };
    if status == "already" {
        format!("{session} is already {at}")
    } else {
        format!("moved {session} {at}")
    }
}

/// The app's refusals of `auth.token` that only the person can clear in the app.
const SIGNED_OUT: &[&str] = &["not_signed_in", "no_team"];
/// Waits between tries of a mint that failed for a reason that passes (`unavailable`: cmux Cloud
/// did not answer the app; `app.transport`; a timeout).
const MINT_RETRY_WAITS: &[Duration] = &[Duration::from_secs(2), Duration::from_secs(5)];

/// The app's Cloud API origin, from its `auth.token` answer. A move right after another one met
/// `unavailable` from the app's mint (cmux Cloud did not answer it in time) and was refused as
/// `move.cloud_signed_out`, not retryable, though the app was signed in (run 48251194150, move #2):
/// a refusal that passes is tried again and, if it stays, named `move.cloud_unreachable`,
/// retryable; only `not_signed_in` and `no_team` say signed out.
fn app_origin(
    mint: impl Fn(Option<&str>) -> Result<super::auth_token::AppToken, String>,
    wait: impl Fn(Duration),
) -> Result<String, Value> {
    let mut waits = MINT_RETRY_WAITS.iter();
    loop {
        let why = match mint(None) {
            Ok(token) => return Ok(token.api_origin),
            Err(why) => why,
        };
        if SIGNED_OUT.contains(&why.as_str()) {
            return Err(json!({"code": "move.cloud_signed_out",
                "message": format!("Cloud v2 needs the cmux app signed in ({why}): sign in, then run this command again"),
                "details": {"app_code": why}, "retryable": false}));
        }
        match waits.next() {
            Some(pause) => wait(*pause),
            None => {
                return Err(json!({"code": "move.cloud_unreachable",
                    "message": format!("the cmux app could not reach cmux Cloud ({why}, {} tries): run this command again in a moment", MINT_RETRY_WAITS.len() + 1),
                    "details": {"app_code": why}, "retryable": true}));
            }
        }
    }
}

/// The API a move talks to: the one the app's token is for, else (no token yet) the one the app
/// bundle selects. The bundle cannot know a backend the app was started with (`--cloud-backend`):
/// asked first, it sent that app's token to another API, whose 401 read as "sign in again".
fn known_origin(minted: Option<&str>, bundled: Option<String>) -> Option<String> {
    minted.map(str::to_owned).or(bundled)
}

/// The env the bridge runs with: Cloud v2 on the app's API, the app's token, the app's acpmux.
///
/// The bridge's first call to Cloud waited on its own mint (the token command: a process, the app,
/// cmux Cloud). The mint now runs here while the app names its daemon, and goes to the bridge as
/// `CMUX_CLOUD_V2_TOKEN_SEED` (cloud-ts `auth.ts`), which takes it as its first token.
fn bridge_env(
    global: &GlobalArgs,
    exe: &Path,
    app: Option<&acpmux::config::chief_builtins::cloud::App>,
) -> Result<Vec<(String, String)>, Value> {
    let mut env = Vec::new();
    let control = global.app_socket.as_deref();
    if let Some(app) = app
        && let Some(space) = app.space().map_err(|message| {
            json!({"code":"move.cloud_scope","message":message,"details":{},"retryable":true})
        })?
    {
        env.push((cmux_build_space::ENV.into(), space.as_str().to_owned()));
    }
    let (answer, socket) = std::thread::scope(|scope| {
        let mint = scope.spawn(|| super::auth_token::app_token_answer(global, None).ok());
        let socket = if control.is_some() {
            super::agents::chat::required_app_acpmux(global)
        } else {
            Ok(super::agents::chat::app_acpmux(global).unwrap_or_else(acpmux::config::socket_path))
        };
        (mint.join().ok().flatten(), socket)
    });
    let socket = socket?;
    let minted_origin = answer
        .as_ref()
        .and_then(|a| a.get("api_origin"))
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty());
    let mut seed = answer.as_ref().and_then(token_seed);
    let mut expected = None;
    if control.is_some() || std::env::var_os("CMUX_CLOUD_V2_URL").is_none() {
        // A CLI can live in another bundle than the app that owns
        // this move. Its token must go only to that app's API.
        let bundled = control
            .is_none()
            .then(super::cloud_environment::bundle_api_origin)
            .and_then(Result::ok);
        let origin =
            if let Some(origin) = known_origin(minted_origin.filter(|_| seed.is_some()), bundled) {
                origin
            } else {
                seed = None;
                app_origin(
                    |team| super::auth_token::app_token_in_for(global, team),
                    std::thread::sleep,
                )?
            };
        env.push(("CMUX_CLOUD_V2_URL".into(), cloud_v2_url(&origin)));
        expected = Some(origin);
    }
    let token = match control {
        Some(path) => {
            let Some(issuer)=expected.as_deref().map(|s|s.trim_end_matches('/')).filter(|s|!s.is_empty()) else {
                return Err(json!({"code":"move.cloud_unreachable","message":"The app did not name its Cloud API.","details":{},"retryable":true}));
            };
            json!([exe.to_string_lossy(), "--app-socket", path, "--json", "auth", "token",format!("--expect-api-origin={issuer}")])
        }
        None => json!([exe.to_string_lossy(), "--json", "auth", "token"]),
    }
    .to_string();
    env.push(("CMUX_CLOUD_V2_TOKEN_COMMAND".into(), token));
    if let Some(seed) = seed {
        env.push(("CMUX_CLOUD_V2_TOKEN_SEED".into(), seed));
    }
    env.push(("ACPMUX_SOCKET".into(), socket.to_string_lossy().into_owned()));
    Ok(env)
}

/// The seed for the bridge from an `auth.token` answer: the token, its life, team and API, as the
/// token command prints them; nothing else of the answer. None without a token.
fn token_seed(answer: &Value) -> Option<String> {
    answer.get("access_token")?.as_str().filter(|token| !token.trim().is_empty())?;
    let mut seed = serde_json::Map::new();
    for key in ["access_token", "expires_in", "team", "api_origin"] {
        if let Some(value) = answer.get(key) {
            seed.insert(key.to_owned(), value.clone());
        }
    }
    Some(Value::Object(seed).to_string())
}

/// Pin an explicit source before the first mint. --socket may name
/// either a daemon or its app, which connect_command distinguishes.
/// Keep its actual app peer for daemon lookup, the seed and refresh.
pub(super) fn pin_source(global: &GlobalArgs) -> Result<GlobalArgs, Value> {
    Ok(move_source(global)?.args)
}

struct Source {
    args: GlobalArgs,
    control_link: Option<PathBuf>,
}

impl Source {
    fn owns(&self, path: &Path) -> bool {
        // Preserve the selected owner's scope even when the app
        // publishes a replacement link before the first mint.
        self.control_link.as_deref() == Some(path) || self.args.app_socket.as_deref() == Some(path)
    }
}

/// Darwin can prepend /private to an already long, valid sun_path.
/// Only use the system alias when it still names this exact endpoint.
pub(super) fn connection_path(path: PathBuf) -> PathBuf {
    #[cfg(target_os = "macos")]
    if path.as_os_str().len() >= 104
        && (path.starts_with("/private/var") || path.starts_with("/private/tmp"))
        && let Ok(relative) = path.strip_prefix("/private")
    {
        let short = Path::new("/").join(relative);
        if short.canonicalize().is_ok_and(|p| p == path) {
            return short;
        }
    }
    path
}

fn move_source(global: &GlobalArgs) -> Result<Source, Value> {
    move_source_using(global, super::app::connect_command)
}

fn move_source_using(
    global: &GlobalArgs,
    connect: impl FnOnce(&GlobalArgs) -> Result<std::os::unix::net::UnixStream, Value>,
) -> Result<Source, Value> {
    let mut pinned = global.clone();
    // Capture the ambient link and its endpoint together, before even
    // probing a --socket. The probe can outlive an app switching profiles.
    let ambient = std::env::var_os(super::chief_target::APP_CONTROL_KEY)
        .filter(|v| !v.is_empty())
        .map(PathBuf::from);
    let owner = ambient.as_ref().and_then(|p| p.canonicalize().ok()).map(connection_path);
    let resolve = |path: &PathBuf| {
        if Some(path) == ambient.as_ref() {
            return owner.clone().ok_or_else(|| {
                json!({"code":"socket.no_app","message":"The owner app is unavailable.","details":{},"retryable":false})
            });
        }
        path.canonicalize().map(connection_path).map_err(|error| {
            json!({"code":"socket.no_app","message":format!("The selected app is unavailable: {error}"),"details":{},"retryable":false})
        })
    };
    // A daemon can refuse system.ping as the app replaces its control
    // link. Capture the named endpoint first, then verify what the
    // answering app actually owns before requesting any credentials.
    let named = if global.socket.is_some() || global.session.is_some() {
        let (path, _) = wire::resolve_socket_with_origin(global).map_err(|error| {
            json!({"code":"socket.no_app","message":wire::resolve_failure_message(&error),"details":{},"retryable":false})
        })?;
        Some(resolve(&path)?)
    } else {
        None
    };
    if pinned.app_socket.is_none() && named.is_some() {
        if global.socket.is_some() {
            pinned.socket.clone_from(&named);
        }
        let app = connect(&pinned)?;
        let peer = app.peer_addr().ok();
        let path =
            peer.as_ref().and_then(|at| at.as_pathname()).filter(|p| p.is_absolute()).ok_or_else(
                || {
                    json!({
                        "code":"socket.no_app",
                        "message":"Could not identify the selected app.",
                        "details":{},
                        "retryable":false
                    })
                },
            )?;
        pinned.app_socket = Some(path.to_path_buf());
        pinned.socket = None;
        pinned.session = None;
    }
    // The control link in the Chief home follows the active app.
    // Resolve it before the concurrent token and daemon requests.
    // Refresh must use that same endpoint even on a shared API origin.
    let chief = std::env::var_os(super::chief_target::OWNER_KEY).is_some_and(|v| !v.is_empty());
    if chief && pinned.app_socket.is_none() {
        pinned.app_socket = ambient.clone();
        if pinned.app_socket.is_none() {
            return Err(
                json!({"code":"socket.no_app","message":"The Chief owner app is unavailable.","details":{},"retryable":false}),
            );
        }
    }
    let original = pinned.app_socket.clone();
    pinned.app_socket = original.as_ref().map(resolve).transpose()?;
    if let Some(selected) = named.as_ref()
        && (global.socket.is_none() || Some(selected) != pinned.app_socket.as_ref())
    {
        let answer = super::mcp::agent_app(
            &pinned,
            "agent.acpmux",
            json!({"include_daemon": true}),
            super::app::READ_TIMEOUT,
            None,
        )?;
        let daemon = answer.get("daemon_socket_path").and_then(Value::as_str).map(Path::new);
        if !daemon.is_some_and(|path| {
            path.is_absolute() && super::agents::chat::same_socket(path, selected)
        }) {
            return Err(json!({
                "code":"socket.mismatched_daemon",
                "message":"The selected app and daemon belong to different sessions.",
                "details":{},"retryable":false
            }));
        }
    }
    let control_link =
        if owner.is_some() && pinned.app_socket == owner { ambient } else { original };
    Ok(Source { args: pinned, control_link })
}

/// The bridge, signed in as the app this command names is.
pub(super) struct Bridge {
    path: PathBuf,
    env: Vec<(String, String)>,
    /// The command names one app, whose team is the token's.
    selected: bool,
    own_terminal: bool,
}

impl Bridge {
    /// `path` is [`bridge_beside`] `exe`. Asks the app for its daemon, its Cloud API and a token.
    pub(super) fn of(global: &GlobalArgs, exe: &Path, path: PathBuf) -> Result<Self, Value> {
        let pinned = move_source(global)?;
        let app = acpmux::config::chief_builtins::cloud::App::from_env(|k| std::env::var(k).ok())
            .filter(|app| pinned.owns(&app.control));
        let own_terminal = app.is_none()
            && std::env::var_os("CMUX_CHIEF_OWNER_SOCKET").is_none()
            && std::env::var_os("CMUX_SOCKET_PATH")
                .is_some_and(|ambient| pinned.owns(Path::new(&ambient)));
        let env = bridge_env(&pinned.args, exe, app.as_ref())?;
        Ok(Self { path, env, selected: pinned.args.app_socket.is_some(), own_terminal })
    }

    /// One run of the bridge with `words`.
    pub(super) fn command(&self, words: &[String]) -> Command {
        let mut command = Command::new(&self.path);
        command.args(words);
        for key in DROPPED_ENV {
            command.env_remove(key);
        }
        if self.selected {
            // The minted token selects the team. No overrides from the
            // launching terminal may outlive an explicit app selection.
            command.env_remove("CMUX_CLOUD_V2_TEAM");
            // A normal terminal selecting its own app retains that
            // app's space. A Chief derives space from the owner record.
            if !self.own_terminal {
                command.env_remove(cmux_build_space::ENV);
                command.env_remove(cmux_build_space::MOBILE_ENV);
            }
        }
        for (key, value) in &self.env {
            command.env(key, value);
        }
        command
    }
}

/// Runs `cmux move` on Cloud v2 when it is this move's route; None leaves it to the other routes.
pub(super) fn run_if_routed(global: &GlobalArgs, ask: &Ask<'_>) -> Option<i32> {
    let on = place_for(ask)?;
    let exe = std::env::current_exe().ok()?;
    let bridge = bridge_beside(&exe)?;
    let began = Instant::now();
    if ask.dry_run {
        let moves: Vec<Value> = ask
            .sessions
            .iter()
            .map(|session| json!({"path": "cloud_v2_move", "session": session, "to": on,
                                  "command": format!("{BRIDGE_BIN} {}", bridge_words(session, on, ask.options).join(" "))}))
            .collect();
        return Some(print(global, &json!({"dry_run": true, "moves": moves}), ask.timings, began));
    }
    let bridge = match Bridge::of(global, &exe, bridge) {
        Ok(bridge) => bridge,
        Err(error) => return Some(wire::print_local_error(&error, global.output, 1)),
    };
    // What cmux spent before the first bridge started: the app's daemon, the API, the seed mint.
    let env_ms = began.elapsed().as_millis() as u64;
    let mut moves = Vec::new();
    for session in ask.sessions {
        let started = Instant::now();
        let mut command = bridge.command(&bridge_words(session, on, ask.options));
        let output = match command.output_within(MOVE_DEADLINE) {
            Ok(output) => output,
            Err(error) => {
                let error = json!({"code": "move.cloud_v2_unreachable",
                                   "message": format!("could not run Cloud v2's move ({}): {error}", bridge.path.display()),
                                   "details": {}, "retryable": true});
                return Some(wire::print_local_error(&error, global.output, 1));
            }
        };
        let answer = read_answer(
            output.status.code(),
            on,
            &String::from_utf8_lossy(&output.stdout),
            &String::from_utf8_lossy(&output.stderr),
        );
        match answer {
            Answer::Placed { status, place, body } => {
                let mut row = json!({"path": "cloud_v2_move", "session": session, "status": status,
                                     "to": place, "answer": body});
                if ask.timings {
                    // The bridge times each stage of a move it ran (folder, transcript, machine, resume);
                    // `already` ran none. `bridge_ms` is its own total, `move_ms` adds the process start.
                    let answer = &row["answer"];
                    let steps = answer.get("steps").cloned().unwrap_or(json!([]));
                    let bridge_ms = answer.get("totalMs").cloned().unwrap_or(Value::Null);
                    row.set(
                        "timings",
                        json!({"env_ms": env_ms, "move_ms": started.elapsed().as_millis() as u64,
                               "bridge_ms": bridge_ms, "steps": steps}),
                    );
                }
                moves.push(row);
            }
            Answer::Failed(error) => {
                return Some(wire::print_local_error(&error, global.output, 1));
            }
        }
    }
    Some(print(global, &json!({"moves": moves}), ask.timings, began))
}

fn print(global: &GlobalArgs, answer: &Value, timings: bool, began: Instant) -> i32 {
    let mut answer = answer.clone();
    if timings {
        answer.set("timings", json!({"total_ms": began.elapsed().as_millis() as u64}));
    }
    match global.output {
        OutputMode::Human => {
            for row in answer.get("moves").and_then(Value::as_array).into_iter().flatten() {
                let session = row["session"].as_str().unwrap_or_default();
                let place = row["to"].as_str().unwrap_or_default();
                match row["status"].as_str() {
                    Some(status) => println!("{}", human_line(session, status, place)),
                    None => println!(
                        "would move {session} {}",
                        if place == "cloud" { "to Cloud" } else { "here" }
                    ),
                }
            }
            0
        }
        _ => wire::print_local_success(&answer, global.output),
    }
}

#[cfg(test)]
#[path = "agent_move_v2_tests.rs"]
mod tests;
