//! The phone path's rows of `cmux device doctor` (this machine), and all of `cmux phone doctor`:
//! whether an iPhone can reach this Mac's cmux, each red row with the one next step.
//!
//! Leo, 2026-12-01, with his iPhone stuck on "Connecting to <his Mac> (NIGHTLY)… · Retry":
//! "it can't connect right now maybe we can debug why" and "anyways we might want to improve
//! tooling on this". `cmux device doctor` said "healthy" then: it checked the acpmux machine
//! credential, not the app's account session or its phone host, and the app was signed out, so
//! `cmux-mobile-host` never started.
//!
//! The rows, read from this Mac only (no network, no token printed):
//! - `account`: the app's account session (`auth.status`: signed in, restoring, signed out).
//! - `iphone`: `mobile.allowIPhoneConnections` (`settings.get`).
//! - `phone host`: the app's `cmux-mobile-host` (its link socket answers with its pid; uptime since
//!   its log's `starting` line) and, from its log, whether it is online with the cmux service and
//!   its last problem.
//! - `phone`: each paired iPhone (`paired-devices.json`), linked now or when its link was last seen.
//!
//! A `fail` row makes the verdict line "needs attention" and the exit code 1, as every doctor row.

use std::collections::HashMap;
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

use acpmux::cli::host_join_doctor::{self as doctor, JoinStep, Print};
use acpmux::cli::host_steps::StepState;
use serde_json::{Value, json};

use crate::cli::{GlobalArgs, OutputMode};

const USAGE: &str = "usage: cmux phone doctor
  checks whether your iPhone can reach this Mac's cmux: the app's sign-in, iPhone connections,
  the phone host (cmux-mobile-host) and each paired iPhone; cmux device doctor shows the same rows";

/// `auth.status` and `settings.get` are local reads of the app's state.
// timeout: bound local app-socket reads so an unavailable app returns NoApp instead of hanging doctor
const READ_TIMEOUT: Duration = Duration::from_secs(5);
/// How much of each hostd log's end is read.
const LOG_TAIL_BYTES: u64 = 2 * 1024 * 1024;
/// A host up this long without coming online is still starting, not failing.
const STARTING_SECS: u64 = 30;
const SETTING: &str = "mobile.allowIPhoneConnections";
const HOST_DIR: &str = "cmux-mobile-host";
const LOG_FILE: &str = "cmux-mobile-host.log";
const SIGN_IN: &str = "Sign in in the cmux app (Settings > Accounts > Sign In), or run cmux login";

/// The app's account session as `auth.status` says it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Account {
    /// No cmux app answered on its socket.
    NoApp,
    Restoring,
    SignedOut,
    SignedIn {
        who: Option<String>,
        user_id: Option<String>,
    },
}

/// The running `cmux-mobile-host` of this app.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct HostProcess {
    pub pid: u32,
    /// Since its log's last `starting` line; `None` when the log's end has none.
    pub up_secs: Option<u64>,
}

/// One paired iPhone's link, from the host's log.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct PhoneLink {
    /// The last time the log names it (a link up or down, a channel it opened).
    pub last_seen_ms: Option<u64>,
    /// A link of it is up at the log's end.
    pub linked: bool,
}

/// What the host's log says, oldest line first folded in.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct HostLog {
    /// The last time it connected to the cmux service (`signaling connected`, `registered device`).
    pub online_ms: Option<u64>,
    /// The last time it lost or failed that connection, and why.
    pub offline: Option<(u64, String)>,
    /// The last time a host started (`starting`).
    pub started_ms: Option<u64>,
    /// The last time a host exited (`control input ended`: the app stopped it or quit).
    pub exited_ms: Option<u64>,
    /// The last WARN or ERROR line's message.
    pub problem: Option<(u64, String)>,
    /// Each phone's link, by phone device id.
    pub phones: HashMap<String, PhoneLink>,
    /// Open link sessions: session id to phone device id.
    sessions: HashMap<String, String>,
}

/// A paired iPhone (`paired-devices.json`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct PairedPhone {
    pub id: String,
    pub name: String,
    /// The account (Stack user) it paired under.
    pub user_id: Option<String>,
}

/// Everything the rows read.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Facts {
    pub account: Account,
    /// `mobile.allowIPhoneConnections`; `None` when the app did not say.
    pub allowed: Option<bool>,
    pub host: Option<HostProcess>,
    pub log: HostLog,
    pub phones: Vec<PairedPhone>,
}

/// `cmux phone doctor …`; `None` for another command.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, command_args) = crate::cli::parse_globals(args).ok()?;
    let [scope, verb, rest @ ..] = command_args.as_slice() else { return None };
    if scope != "phone" || verb != "doctor" {
        return None;
    }
    if rest.iter().any(|word| matches!(word.as_str(), "-h" | "--help")) {
        println!("{USAGE}");
        return Some(0);
    }
    if let Some(word) = rest.first() {
        return Some(crate::cli::app::failure(
            "usage.invalid",
            &format!("cmux: phone doctor takes no argument, got {word}\n{USAGE}"),
            global.output,
            2,
        ));
    }
    let print = print_of(global.output);
    let checked = steps_here().unwrap_or_else(|| {
        vec![JoinStep::new("phone", StepState::Skip, "iPhones reach cmux on a Mac only")]
    });
    let (text, ok) = doctor::render(&doctor::here_name(), "phones", &checked, print);
    let stdout = &mut std::io::stdout();
    let _ = stdout.write_all(text.as_bytes());
    let _ = stdout.flush();
    Some(i32::from(!ok))
}

pub(super) fn print_of(output: OutputMode) -> Print {
    match output {
        OutputMode::Human => Print::Human,
        OutputMode::Json | OutputMode::JsonLines => Print::Lines,
        OutputMode::Quiet => Print::Quiet,
    }
}

/// This Mac's phone rows; `None` off macOS, where no iPhone connects.
pub(super) fn steps_here() -> Option<Vec<JoinStep>> {
    if !cfg!(target_os = "macos") {
        return None;
    }
    let home = std::env::var_os("HOME").filter(|home| !home.is_empty()).map(PathBuf::from)?;
    let exe = std::env::current_exe().ok().and_then(|path| path.canonicalize().ok());
    let bundle_id =
        crate::app_identity::AppIdentity::detect(|key| std::env::var(key).ok(), exe.as_deref())
            .and_then(|identity| identity.bundle_id);
    let Some(bundle_id) = bundle_id else {
        return Some(vec![JoinStep::new(
            "phone",
            StepState::Skip,
            "this cmux is not inside a cmux app, so it cannot read the app's phone host",
        )]);
    };
    let dir = home.join("Library/Application Support").join(&bundle_id).join(HOST_DIR);
    let now = now_ms();
    let log = read_log(&dir);
    let facts = Facts {
        account: Account::NoApp,
        allowed: None,
        host: host_process(&log, now),
        log,
        phones: read_paired(&dir.join("paired-devices.json")),
    };
    let facts = with_app_answers(facts);
    Some(steps(&facts, now))
}

/// The app's sign-in and setting, over its socket; an app that does not answer leaves `NoApp`.
fn with_app_answers(mut facts: Facts) -> Facts {
    let Ok(mut stream) = crate::cli::app::connect_command(&GlobalArgs::default()) else {
        return facts;
    };
    facts.account =
        match crate::cli::app::request(&mut stream, "auth.status", json!({}), READ_TIMEOUT) {
            Ok(Ok(status)) => account_of(&status),
            _ => Account::NoApp,
        };
    facts.allowed = match crate::cli::app::request(
        &mut stream,
        "settings.get",
        json!({ "path": SETTING }),
        READ_TIMEOUT,
    ) {
        Ok(Ok(answer)) => answer.get("value").and_then(Value::as_bool),
        _ => None,
    };
    facts
}

/// `auth.status`'s answer as an [`Account`]; never reads a token.
pub(super) fn account_of(status: &Value) -> Account {
    let text = |key: &str| status.get(key).and_then(Value::as_str).map(str::to_owned);
    if status.get("signed_in").and_then(Value::as_bool) == Some(true) {
        return Account::SignedIn { who: text("email"), user_id: text("user_id") };
    }
    if status.get("restoring").and_then(Value::as_bool) == Some(true) {
        return Account::Restoring;
    }
    Account::SignedOut
}

/// The rows for `facts` at `now` (ms since the epoch).
pub(super) fn steps(facts: &Facts, now: u64) -> Vec<JoinStep> {
    let mut rows = vec![account_step(&facts.account, !facts.phones.is_empty())];
    if facts.allowed == Some(false) {
        rows.push(
            JoinStep::new(
                "iphone",
                StepState::Skip,
                "iPhone connections are off (Settings > Mobile)",
            )
            .with_fix(format!("cmux settings set {SETTING} true")),
        );
        return rows;
    }
    if facts.allowed == Some(true) {
        rows.push(JoinStep::new("iphone", StepState::Ok, "iPhone connections are on"));
    }
    rows.push(host_step(facts, now));
    rows.extend(phone_steps(facts, now));
    rows
}

/// `paired`: an iPhone paired with this Mac, so an app that is not running is a red row; with
/// none it is only a note.
fn account_step(account: &Account, paired: bool) -> JoinStep {
    match account {
        Account::NoApp if paired => JoinStep::fail(
            "account",
            "no cmux app answered, so nothing on this Mac serves your iPhone",
            "Open cmux",
        ),
        Account::NoApp => {
            JoinStep::new("account", StepState::Skip, "no cmux app answered; iPhones reach this Mac through it")
        }
        Account::Restoring => {
            JoinStep::new("account", StepState::Warn, "the cmux app is still restoring its sign-in")
        }
        Account::SignedOut => JoinStep::fail(
            "account",
            "the cmux app is signed out, so it runs no phone host and iPhones cannot reach this Mac",
            SIGN_IN,
        )
        .with_data(json!({ "signed_in": false })),
        Account::SignedIn { who, .. } => {
            let detail = match who {
                Some(who) => format!("the cmux app is signed in as {who}"),
                None => "the cmux app is signed in".to_owned(),
            };
            JoinStep::new("account", StepState::Ok, detail).with_data(json!({ "signed_in": true }))
        }
    }
}

fn host_step(facts: &Facts, now: u64) -> JoinStep {
    let log = &facts.log;
    let Some(host) = &facts.host else {
        let exited = log.exited_ms.map(|at| format!("; the last one exited {} ago", ago(now, at)));
        let exited = exited.unwrap_or_default();
        let data = json!({ "running": false });
        return match facts.account {
            Account::NoApp => JoinStep::new(
                "phone host",
                StepState::Skip,
                format!("cmux-mobile-host is not running: the app runs it{exited}"),
            ),
            Account::SignedOut => JoinStep::fail(
                "phone host",
                format!("cmux-mobile-host is not running: it starts once the app is signed in{exited}"),
                SIGN_IN,
            ),
            Account::Restoring => JoinStep::new(
                "phone host",
                StepState::Warn,
                format!("cmux-mobile-host is not running yet: it starts after the sign-in restores{exited}"),
            ),
            Account::SignedIn { .. } => JoinStep::fail(
                "phone host",
                format!("cmux-mobile-host is not running{exited}"),
                "Turn iPhone connections off and on in Settings > Mobile, or quit and reopen cmux",
            ),
        }
        .with_data(data);
    };
    // With no start line in the log's end, every line read counts as this run's.
    let up_secs = host.up_secs.unwrap_or(u64::MAX / 1000);
    let since_start = now.saturating_sub(up_secs.saturating_mul(1000));
    // Only what this run logged: a line older than its start is an earlier host's.
    let online = log.online_ms.filter(|at| *at >= since_start.saturating_sub(5_000));
    let offline = log.offline.as_ref().filter(|(at, _)| *at >= since_start.saturating_sub(5_000));
    let problem = log.problem.as_ref().filter(|(at, _)| *at >= since_start.saturating_sub(5_000));
    let is_online = match (online, offline) {
        (Some(on), Some((off, _))) => on >= *off,
        (Some(_), None) => true,
        _ => false,
    };
    let mut detail = match host.up_secs {
        Some(secs) => format!("cmux-mobile-host pid {} up {}", host.pid, span(secs)),
        None => format!("cmux-mobile-host pid {}", host.pid),
    };
    if let Some((at, message)) = problem {
        detail.push_str(&format!("; last problem {} ago: {message}", ago(now, *at)));
    }
    let data =
        json!({ "running": true, "pid": host.pid, "up_secs": host.up_secs, "online": is_online });
    if is_online {
        return JoinStep::new("phone host", StepState::Ok, format!("{detail}, online"))
            .with_data(data);
    }
    let Some((_, reason)) = offline else {
        // Nothing in the log's end either way: a fresh host is still connecting; an old one's
        // connect line is older than the part of the log read.
        let note = if up_secs < STARTING_SECS {
            "still connecting"
        } else {
            "its log does not say whether it is online"
        };
        return JoinStep::new("phone host", StepState::Warn, format!("{detail}, {note}"))
            .with_data(data);
    };
    JoinStep::fail(
        "phone host",
        format!("{detail}, not online with the cmux service: {reason}"),
        "It retries on its own; check this Mac's network, or turn iPhone connections off and on in Settings > Mobile",
    )
    .with_data(data)
}

fn phone_steps(facts: &Facts, now: u64) -> Vec<JoinStep> {
    let user = match &facts.account {
        Account::SignedIn { user_id, .. } => user_id.as_deref(),
        _ => None,
    };
    let phones: Vec<&PairedPhone> = facts
        .phones
        .iter()
        .filter(|phone| {
            user.is_none() || phone.user_id.is_none() || phone.user_id.as_deref() == user
        })
        .collect();
    if phones.is_empty() {
        return vec![JoinStep::new("phone", StepState::Skip, "no iPhone has paired with this Mac")];
    }
    phones
        .into_iter()
        .map(|phone| {
            let link = facts.log.phones.get(&phone.id).cloned().unwrap_or_default();
            let linked = link.linked && facts.host.is_some();
            let detail = match (linked, link.last_seen_ms) {
                (true, _) => format!("{}: linked now", phone.name),
                (false, Some(at)) => {
                    format!("{}: not linked, last seen {} ago", phone.name, ago(now, at))
                }
                (false, None) => {
                    format!("{}: not linked, not seen in the phone host's log", phone.name)
                }
            };
            JoinStep::new("phone", StepState::Ok, detail).with_data(json!({
                "id": phone.id,
                "name": phone.name,
                "linked": linked,
                "last_seen_ms": link.last_seen_ms,
            }))
        })
        .collect()
}

/// `secs` as "3d 4h", "2h 5m", "4m 10s" or "12s".
pub(super) fn span(secs: u64) -> String {
    let (days, hours, minutes) = (secs / 86_400, secs / 3600 % 24, secs / 60 % 60);
    match (days, secs / 3600, secs / 60) {
        (d, _, _) if d > 0 => format!("{d}d {hours}h"),
        (_, h, _) if h > 0 => format!("{h}h {minutes}m"),
        (_, _, m) if m > 0 => format!("{m}m {}s", secs % 60),
        _ => format!("{secs}s"),
    }
}

fn ago(now: u64, at: u64) -> String {
    span(now.saturating_sub(at) / 1000)
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or_default()
}

/// The app's running `cmux-mobile-host`: its link socket (beside the app's daemon socket,
/// `machine_link::link_socket`) answers `{"op":"traffic"}` with its pid. No answer: none runs.
/// Its uptime is the time since the log's last `starting` line.
fn host_process(log: &HostLog, now: u64) -> Option<HostProcess> {
    let (daemon, _) = crate::cli::wire::resolve_socket_with_origin(&GlobalArgs::default()).ok()?;
    let socket = crate::cli::machine_link::link_socket(&daemon);
    let mut stream = cmux_unix_socket::selected_machine::connect(&socket).ok()?;
    stream.set_read_timeout(Some(READ_TIMEOUT)).ok()?;
    stream.set_write_timeout(Some(READ_TIMEOUT)).ok()?;
    stream.write_all(b"{\"op\":\"traffic\"}\n").ok()?;
    let mut line = String::new();
    std::io::BufRead::read_line(&mut std::io::BufReader::new(stream), &mut line).ok()?;
    let answer: Value = serde_json::from_str(line.trim()).ok()?;
    let pid = answer.get("pid").and_then(Value::as_u64).and_then(|pid| u32::try_from(pid).ok())?;
    let up_secs = log.started_ms.map(|at| now.saturating_sub(at) / 1000);
    Some(HostProcess { pid, up_secs })
}

/// The ends of the host's rotated log and its current one, folded oldest first.
fn read_log(dir: &Path) -> HostLog {
    let mut log = HostLog::default();
    for name in [format!("{LOG_FILE}.1"), LOG_FILE.to_owned()] {
        if let Some(text) = tail(&dir.join(name)) {
            for line in text.lines() {
                fold_line(&mut log, line);
            }
        }
    }
    log
}

fn tail(path: &Path) -> Option<String> {
    let mut file = std::fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    if len > LOG_TAIL_BYTES {
        file.seek(SeekFrom::Start(len - LOG_TAIL_BYTES)).ok()?;
    }
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).ok()?;
    Some(String::from_utf8_lossy(&bytes).into_owned())
}

/// Folds one hostd log line (`<rfc3339> <LEVEL> <target>: <message> key=value…`) into `log`.
pub(super) fn fold_line(log: &mut HostLog, line: &str) {
    let mut words = line.split_whitespace();
    let (Some(stamp), Some(level)) = (words.next(), words.next()) else { return };
    let Some(at) =
        cmux_chat_index::time::parse_rfc3339_ms(stamp).and_then(|ms| u64::try_from(ms).ok())
    else {
        return;
    };
    let Some((_, message)) = line.split_once(": ") else { return };
    let message = message.trim();
    let field = |key: &str| quoted(message, key);
    if message.starts_with("signaling connected") || message.starts_with("registered device") {
        log.online_ms = Some(at);
    } else if message.starts_with("signaling ended")
        || message.starts_with("connection attempt failed")
    {
        let reason = field("reason").unwrap_or_else(|| message.to_owned());
        log.offline = Some((at, reason));
    } else if message.starts_with("starting") {
        log.started_ms = Some(at);
        log.sessions.clear();
        for link in log.phones.values_mut() {
            link.linked = false;
        }
    } else if message.starts_with("control input ended") {
        log.exited_ms = Some(at);
        log.offline = Some((at, "the app stopped it".to_owned()));
        log.sessions.clear();
        for link in log.phones.values_mut() {
            link.linked = false;
        }
    } else if message.starts_with("link up") {
        if let (Some(session), Some(phone)) = (field("session_id"), field("phone")) {
            let link = log.phones.entry(phone.clone()).or_default();
            link.linked = true;
            link.last_seen_ms = Some(at);
            log.sessions.insert(session, phone);
        }
    } else if message.starts_with("link down") {
        if let Some(phone) = field("session_id").and_then(|session| log.sessions.remove(&session)) {
            let still_up = log.sessions.values().any(|other| *other == phone);
            let link = log.phones.entry(phone).or_default();
            link.linked = still_up;
            link.last_seen_ms = Some(at);
        }
    } else if let Some(peer) = field("peer").filter(|_| message.starts_with("channel opened")) {
        log.phones.entry(peer).or_default().last_seen_ms = Some(at);
    }
    if matches!(level, "WARN" | "ERROR") {
        log.problem = Some((at, message.to_owned()));
    }
}

/// `key="value"` (or `key=value`) in a tracing line.
fn quoted(message: &str, key: &str) -> Option<String> {
    let start = message.find(&format!(" {key}="))? + key.len() + 2;
    let rest = message.get(start..)?;
    if let Some(rest) = rest.strip_prefix('"') {
        let end = rest.find('"')?;
        return Some(rest.get(..end)?.to_owned());
    }
    Some(rest.split_whitespace().next()?.to_owned())
}

/// The paired iPhones in `paired-devices.json` (`{"accounts":[{"userID","devices":[…]}]}`);
/// keys are never read out, only ids and names.
fn read_paired(path: &Path) -> Vec<PairedPhone> {
    let Some(value) =
        std::fs::read(path).ok().and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
    else {
        return Vec::new();
    };
    paired_of(&value)
}

pub(super) fn paired_of(value: &Value) -> Vec<PairedPhone> {
    let mut phones = Vec::new();
    for account in value.get("accounts").and_then(Value::as_array).into_iter().flatten() {
        let user_id = account.get("userID").and_then(Value::as_str).map(str::to_owned);
        for device in account.get("devices").and_then(Value::as_array).into_iter().flatten() {
            let Some(id) = device.get("id").and_then(Value::as_str) else { continue };
            let name = device.get("name").and_then(Value::as_str).unwrap_or(id);
            phones.push(PairedPhone {
                id: id.to_owned(),
                name: name.to_owned(),
                user_id: user_id.clone(),
            });
        }
    }
    phones
}

#[cfg(test)]
#[path = "phone_doctor_tests.rs"]
mod tests;
