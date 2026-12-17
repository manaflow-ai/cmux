//! Scopes the cmux app owns: its windows, its action registry, its settings
//! and its event stream. They go to the app control socket (one JSON object
//! per line, `{"id","method","params"}`), never through the mux, because the
//! mux has no windows and no actions. Everything the mux owns stays in the
//! resource grammar (plans/cmux-next/cli.md, "Owners and routing").
//!
//! An action the app marks for the CLI (`cli: true` in `action.list`) is also
//! a verb here: `cmux app new-window` or `cmux workspace move-to-window
//! --target ws_…` runs the action whose CLI name is those words, so the app's
//! registry, not this file, lists them. `cmux action run <id>` runs any action.
//!
//! `action.run` carries an idempotency key and waits for its work by default
//! (plans/cmux-next/state-ownership.md, section 4).

use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use cmux_json::JsonSet as _;
use serde_json::{Map, Value, json};

use super::{GlobalArgs, OutputMode, UsageError};
use crate::app_identity::AppIdentity;
use events::stream_events;
use open::{OpenRequest, parse_open};
#[cfg(test)]
use open::{is_web_url, open_is_interactive, parse_open_with};
use options::Options;
use page::{SCREENSHOT_TIMEOUT, parse_page, save_screenshot, takes_caller};
pub(super) use run::{
    action_run_params, insert_run_key, request_with_retry, request_with_retry_within,
    safe_to_resend,
};

mod agent_claim;
mod agent_open;
mod batch;
pub(super) mod call;
mod chat_memory;
mod chat_perf;
mod classic;
mod close_outcome;
mod events;
mod fallback_socket;
mod group_create;
mod health;
mod inner;
mod join;
mod keybinding;
mod launch_times;
mod live;
mod mac_screen_replay;
mod machine_ports;
mod move_wait;
mod navigate_load;
mod nightly;
mod open;
mod open_link;
mod options;
mod page;
mod passkey;
mod perf;
mod perf_doctor;
mod phone;
mod published;
mod record;
mod renderers;
mod right;
mod run;
mod settings;
mod skew;
mod space;
mod try_cmd;
mod ui_goto;
mod version;
pub(super) mod wait;
mod web_cas;
mod web_pieces;
pub(super) use try_cmd::cu_upgrade;
pub(crate) use try_cmd::spawn_daemon_updates;
pub(super) use web_cas::USAGE as WEB_CAS_USAGE;
pub(super) use web_pieces::USAGE as WEB_PIECES_USAGE;

/// Scopes that belong to the app, whatever follows.
pub(super) const APP_SCOPES: &[&str] = &[
    "app",
    "action",
    "settings",
    "config",
    "window",
    "events",
    "history",
    "bookmark",
    "accounts",
    "open",
    "cloud",
    "keybinding",
    "ghostty",
    "errors",
    "home",
    "team",
    // `cmux space …` alias for `space create|delete` actions.
    "space",
];

/// App answers in 2 s; waiting runs (terminal 6 s, `resultDeadline` 40 s) get longer.
pub(super) const READ_TIMEOUT: Duration = Duration::from_secs(5);
/// `cmux app remote-views`; tested by RemoteViewTabsControl.releaseMethods.
pub(super) const REMOTE_VIEWS_METHOD: &str = "remote_view.state";
/// `cmux app mac-screens`; tested by MacScreenPages.releaseMethods.
pub(super) const MAC_SCREENS_METHOD: &str = "mac_screen.state";
/// `cmux app hangs`: read-only main-thread stalls (>100/250 ms, longest, busy share, newest
/// by top frames); tested by AppHangsControl.method.
pub(super) const APP_HANGS_METHOD: &str = "app.hangs";
/// `cmux app clicks`; tested by ClickTrace.controlMethod.
pub(super) const CLICKS_METHOD: &str = "input.clicks";
pub(super) const WAITING_RUN_TIMEOUT: Duration = Duration::from_secs(45);
/// `cmux app machines`/`join-line` (AppControl+Remote.swift); the app bounds them at 45 s
/// (`AddDeviceCard.automationDeadline`).
pub(super) const MACHINES_METHOD: &str = "machine.list";
pub(super) const JOIN_LINE_METHOD: &str = "device.join_line";
const MACHINE_CALL_TIMEOUT: Duration = Duration::from_secs(50);
/// `errors.list` reads the app's logs first (the app bounds it at 12 s).
const ERRORS_TIMEOUT: Duration = Duration::from_secs(15);
/// Runs awaiting a person (cookie consent, Invite to Team, Share Chat, #30263); the app
/// bounds them at 200 s (`ActionDescriptor.personDeadline`).
pub(super) const PERSON_RUN_TIMEOUT: Duration = Duration::from_secs(210);
/// Names/ids of `waitsForPerson` actions (`personDeadline`). A missing one quits at
/// 45 s: `cloud start-session` gave `mutation.outcome_unknown`, no chat opened.
const PERSON_ACTIONS: &[&str] = &[
    "browser import-cookies",
    "browser.importCookies",
    "home invite-to-team",
    "home.inviteToTeam",
    "cloud start-session",
    "cloudStartSession",
    "apps install",
    "app.install",
    "apps remove",
    "app.remove",
    "workspace import-classic",
    "workspace.importClassic",
    "share chat",
    "agent.share",
    "share invite",
    "agent.share.invite",
];

/// How long the CLI or `cmux mcp` waits for a waiting `action.run` of `action`.
pub(in crate::cli) fn waiting_run_timeout(action: &str) -> Duration {
    if PERSON_ACTIONS.contains(&action) { PERSON_RUN_TIMEOUT } else { WAITING_RUN_TIMEOUT }
}
const MAX_RESPONSE_BYTES: u64 = 16 << 20;
/// Not-reached requests (`busy`, early `timeout`, reconnecting daemon) retry after
/// `retry_after_ms` or this, doubling, until `run::not_run_deadline`.
const BUSY_RETRY_DELAY: Duration = Duration::from_millis(100);
const MAX_BUSY_RETRY_DELAY: Duration = Duration::from_secs(1);

/// How `action.run` names its action.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum ActionName {
    /// `cmux action run`: any action id, alias or CLI name.
    Any,
    /// `cmux <noun> <verb>`: CLI-marked names only, else `not_found`.
    Cli,
}

#[derive(Debug, PartialEq)]
pub(super) enum AppCommand {
    /// `timeout: None` waits until the app answers (a person at a sheet).
    Call {
        method: &'static str,
        params: Value,
        timeout: Option<Duration>,
        pick: Option<&'static str>,
    },
    Open {
        requests: Vec<OpenRequest>,
        /// `open -`: stop at the first failed URL.
        stop_on_failure: bool,
    },
    /// `app call`: one method of a debug build (app/call.rs).
    DebugCall {
        method: String,
        params: Map<String, Value>,
    },
    Events {
        params: Value,
        wait: events::EventsWait,
    },
    /// `browser.page.screenshot` → `out` (`-` stdout, else tmp).
    Screenshot {
        params: Value,
        out: Option<String>,
    },
    /// `tab_…@phone`: the iPhone's tab, via link host (app/phone.rs).
    Phone {
        device: Option<String>,
        then: Box<AppCommand>,
    },
    /// `renderers.list`, by pid (app/renderers.rs).
    Renderers {
        params: Value,
    },
    /// `app renderers profile`: `renderers.profile` on one page (app/renderers.rs).
    RendererProfile {
        params: Value,
    },
    /// `agent.chat.perf` frames/paint times (app/chat_perf.rs).
    ChatPerf {
        params: Value,
        seconds: u64,
    },
    /// `app perf doctor` (app/perf_doctor.rs): the perf probes, stalls, layout work and per-process
    /// CPU and memory over one window; `app perf compare|ab|sim`, the loop around it (app/perf.rs).
    Perf(perf::Command),
    /// `mac_screen.replay` + `.state` polls (app/mac_screen_replay.rs).
    MacScreenReplay(mac_screen_replay::Replay),
    /// `app chat memory`: `agent.chat.memory` pids, read here (app/chat_memory.rs).
    ChatMemory {
        empty: Value,
    },
    /// `page_source`: how each chat page got its page; no capture (app/chat_perf.rs).
    ChatPageSource {
        params: Value,
    },
    /// Local settings completion/schema/validation (`app/settings.rs`).
    Settings(settings::Command),
    /// `browser.page.passkey`, then its status until the person answers or `limit` passes (app/passkey.rs).
    PasskeyWait {
        params: Value,
        limit: Duration,
    },
    /// `browser.page.right`'s tab, then `then` (app/right.rs).
    Right {
        params: Value,
        then: Box<AppCommand>,
    },
    /// CLI, app, updater, helpers versions (app/version.rs).
    Version,
    /// `cmux nightly list|install`: another recent nightly build (app/nightly.rs).
    Nightly(nightly::Command),
    /// Edit the web UI live (app/live.rs).
    Live(live::Command),
    /// `cmux app inner` / `cmux app cmuxception` (app/inner.rs): the agent's own offscreen DEV app.
    Inner(inner::Command),
    Try(try_cmd::Command), // `cmux app try <PR|branch|sha>|undo|status` (app/try_cmd.rs)
    /// Build as a try line (try_cmd/share.rs).
    Share(try_cmd::ShareCommand),
    /// Versioned apps (app/published.rs).
    Published(cmux_apps::cli::Parsed),
    /// Recorded launches (app/launch_times.rs).
    LaunchTimes(launch_times::Command),
    /// Clip from app screenshots (app/record.rs).
    Record(record::Request),
    /// Chat/picker/terminal (app/health.rs).
    Health(health::Command),
    /// Remote ports (app/machine_ports.rs).
    MachinePorts(machine_ports::Command),
    /// Pieces served, per signed switch file (app/web_pieces.rs).
    WebPieces(web_pieces::Command),
    /// `cmux app web-cas fetch`: a web update by cas/1 Range GETs (app/web_cas.rs).
    WebCas(web_cas::Command),
    /// `cmux ui goto <route>`, `cmux ui routes`, `cmux ui where` (app/ui_goto.rs).
    Ui(ui_goto::Command),
}

/// Classic `cmux identify`, answered by the pane (pane_identify.rs).
pub(super) fn is_classic_identify(args: &[String]) -> bool {
    classic::classic_system_method(args) == Some("system.identify")
}

/// Parses an app scope. `Ok(None)` when `args` does not start with one.
pub(super) fn parse(args: &[String]) -> Result<Option<AppCommand>, UsageError> {
    let Some(scope) = args.first() else { return Ok(None) };
    if let Some(method) = classic::classic_system_method(args) {
        return Ok(Some(AppCommand::Call {
            method,
            params: json!({}),
            timeout: Some(READ_TIMEOUT),
            pick: None,
        }));
    }
    if scope == "browser"
        && let [_, target, phone_args @ ..] = args
        && let Some(command) = phone::parse(target, phone_args)
    {
        return command.map(Some);
    }
    if scope == "browser"
        && let Some(target) = args.get(1)
        && (target == "page" || target.starts_with("tab_"))
    {
        return parse_page(target, &args[2..]).map(Some);
    }
    if scope == "browser" && args.get(1).is_some_and(|target| target == "right") {
        return right::parse(&args[2..]).map(Some);
    }
    if let Some(command) = agent_open::parse(args)? {
        return Ok(Some(command));
    }
    if let Some(command) = group_create::parse(args)? {
        return Ok(Some(command));
    }
    if scope == "version" {
        if let Some(extra) = args.get(1) {
            let messages = &crate::localization::catalog().app_control;
            return Err(UsageError::new(messages.unexpected_argument.replace("{value}", extra)));
        }
        return Ok(Some(AppCommand::Version));
    }
    let tail = args.get(1..).unwrap_or_default();
    match scope.as_str() {
        "nightly" => return nightly::parse(tail).map(|command| Some(AppCommand::Nightly(command))),
        "live" => return live::parse(tail).map(|command| Some(AppCommand::Live(command))),
        // `cmux ui goto|routes|where`: put the app on one screen and state, and shoot it (app/ui_goto.rs).
        "ui" => return ui_goto::parse(tail).map(|command| Some(AppCommand::Ui(command))),
        _ => {}
    }
    if let Some(command) = machine_ports::parse(args) {
        return command.map(Some);
    }
    if !APP_SCOPES.contains(&scope.as_str()) {
        return Ok(None);
    }
    let rest = &args[1..];
    // Spaces have a small noun-first CLI of their own (app/space.rs).
    if scope == "space" {
        if let Some(command) = space::parse(rest)? {
            return Ok(Some(command));
        }
        if rest.first().map(String::as_str) == Some("list") {
            return Ok(None);
        }
    }
    // Session host owns `history.*`, so it works with the app quit.
    if scope == "history"
        && rest
            .first()
            .is_some_and(|verb| super::command::HISTORY_DAEMON_VERBS.contains(&verb.as_str()))
    {
        return Ok(None);
    }
    let messages = &crate::localization::catalog().app_control;
    let call = |method, params| AppCommand::Call {
        method,
        params,
        timeout: Some(READ_TIMEOUT),
        pick: None,
    };
    let command = match (scope.as_str(), rest.first().map(String::as_str)) {
        ("cloud", Some("exec")) => {
            let has_command = rest.iter().enumerate().any(|(index, argument)| {
                argument.starts_with("--command=")
                    || argument.strip_prefix("--arg=").is_some_and(|value| {
                        value.starts_with("command=") && value.len() > "command=".len()
                    })
                    || (argument == "--command"
                        && rest.get(index + 1).is_some_and(|value| !value.starts_with('-')))
                    || (argument == "--arg"
                        && rest.get(index + 1).is_some_and(|value| {
                            value.starts_with("command=") && value.len() > "command=".len()
                        }))
            });
            if rest.iter().any(|argument| argument == "--") || !has_command {
                let usage = super::cloud_help::usage("exec").unwrap_or_default();
                return Err(UsageError::new(format!("usage: {usage}")));
            }
            run_action("cloud exec", rest.get(1..).unwrap_or_default(), ActionName::Cli)?
        }
        ("open", _) => parse_open(rest)?,
        ("keybinding", _) => keybinding::parse(rest)?,
        ("app", Some("call")) => call::parse(rest)?,
        ("app", Some("inner" | "cmuxception")) => AppCommand::Inner(inner::parse(
            rest.get(1..).unwrap_or_default(),
            std::env::var("CMUX_TAG").ok().as_deref(),
        )?),
        ("app", Some("try")) => AppCommand::Try(try_cmd::parse(rest.get(1..).unwrap_or_default())?),
        // `app versions NAME` is a published app's versions (`cmux_apps`); with no NAME
        // (`app versions [--limit N]`) it is the nightly builds. Both spellings are in `app --help`.
        ("app", Some("versions")) if rest.get(1).is_some_and(|word| !word.starts_with('-')) => {
            AppCommand::Published(published::parse(rest).map_err(UsageError::new)?)
        }
        ("app", Some(verb @ ("versions" | "use"))) => {
            AppCommand::Nightly(nightly::parse_app(verb, rest.get(1..).unwrap_or_default())?)
        }
        ("app", Some("share")) => {
            AppCommand::Share(try_cmd::parse_share(rest.get(1..).unwrap_or_default())?)
        }
        ("app", _) if published::owns(rest) => {
            AppCommand::Published(published::parse(rest).map_err(UsageError::new)?)
        }
        ("app", Some("ping")) => call("system.ping", json!({})),
        ("app", Some("identify")) => call("system.identify", json!({})),
        ("app", Some("capabilities")) => call("system.capabilities", json!({})),
        ("app", Some("renderers")) => renderers::parse(rest)?,
        ("app", Some("launch-times")) => launch_times::parse(rest)?,
        ("app", Some("health")) => health::parse(rest)?,
        ("app", Some("web-pieces")) => web_pieces::parse(rest)?,
        ("app", Some("web-cas")) => web_cas::parse(rest)?,
        ("app", Some("chat")) if rest.get(1).is_some_and(|verb| verb == "perf") => {
            chat_perf::parse(rest)?
        }
        ("app", Some("perf")) => perf::parse_app(rest)?,
        // `mac_screen.replay`: a recording in a hostless tab, then Decode/Present.
        ("app", Some("mac-screen-replay")) => mac_screen_replay::parse(rest)?,
        ("app", Some("chat")) if rest.get(1).is_some_and(|verb| verb == "memory") => {
            chat_memory::parse(rest)?
        }
        // `remote_view.state`: per tab viewer, link, control; no credential or pixel.
        ("app", Some("remote-views")) => {
            let options = Options::parse(rest.get(1..).unwrap_or_default(), &["tab"], &[])?;
            let mut params = Map::new();
            if let Some(tab) = options.value("tab") {
                params.insert("tab".into(), json!(tab));
            }
            call(REMOTE_VIEWS_METHOD, Value::Object(params))
        }
        // `mac_screen.state`: per tab state (connecting, viewing, failed...), error, frame size,
        // first frame, fps, RTT, drops. `--tab`: id or page key. No creds or pixels.
        ("app", Some("mac-screens")) => {
            let options = Options::parse(rest.get(1..).unwrap_or_default(), &["tab"], &[])?;
            let mut params = Map::new();
            if let Some(tab) = options.value("tab") {
                params.insert("tab".into(), json!(tab));
            }
            call(MAC_SCREENS_METHOD, Value::Object(params))
        }
        // `app.hangs`: stalls over 100/250 ms, longest, busy share, top frames. Read-only.
        ("app", Some("hangs")) => {
            let options = Options::parse(rest.get(1..).unwrap_or_default(), &["limit"], &[])?;
            let mut params = Map::new();
            if let Some(limit) = options.value("limit") {
                params.insert("limit".into(), json!(parse_limit(limit, "app")?));
            }
            call(APP_HANGS_METHOD, Value::Object(params))
        }
        // `input.clicks`: per press the window, overlay/divider handling, focus grants, key window.
        ("app", Some("clicks")) => {
            let options = Options::parse(rest.get(1..).unwrap_or_default(), &["limit"], &[])?;
            let mut params = Map::new();
            if let Some(limit) = options.value("limit") {
                params.insert("limit".into(), json!(parse_limit(limit, "app clicks")?));
            }
            call(CLICKS_METHOD, Value::Object(params))
        }
        // `machine.list` with link state; refreshes via `cmux machine list` unless `--no-refresh`.
        ("app", Some("machines")) => {
            let options = Options::parse(rest.get(1..).unwrap_or_default(), &[], &["no-refresh"])?;
            let params =
                if options.flag("no-refresh") { json!({ "refresh": false }) } else { json!({}) };
            AppCommand::Call {
                method: MACHINES_METHOD,
                params,
                timeout: Some(MACHINE_CALL_TIMEOUT),
                pick: None,
            }
        }
        // `device.join_line`: opens the card unless `--no-open`; `--mint` (+`--name`) makes
        // and waits for a line.
        ("app", Some("join-line")) => {
            let options =
                Options::parse(rest.get(1..).unwrap_or_default(), &["name"], &["mint", "no-open"])?;
            let mut params = Map::new();
            if options.flag("mint") {
                params.insert("mint".into(), json!(true));
            }
            if options.flag("no-open") {
                params.insert("open".into(), json!(false));
            }
            if let Some(name) = options.value("name") {
                params.insert("name".into(), json!(name));
            }
            AppCommand::Call {
                method: JOIN_LINE_METHOD,
                params: Value::Object(params),
                timeout: Some(MACHINE_CALL_TIMEOUT),
                pick: None,
            }
        }
        ("window", Some("record")) => record::parse(record::Noun::Window, rest)?,
        ("window", Some("list")) => AppCommand::Call {
            method: "snapshot.get",
            params: json!({}),
            timeout: Some(READ_TIMEOUT),
            pick: Some("windows"),
        },
        ("action", Some("list")) => {
            let options = Options::parse(&rest[1..], &["category", "noun"], &["available"])?;
            let mut params = Map::new();
            for key in ["category", "noun"] {
                if let Some(value) = options.value(key) {
                    params.insert(key.into(), json!(value));
                }
            }
            if options.flag("available") {
                params.insert("available_only".into(), json!(true));
            }
            call("action.list", Value::Object(params))
        }
        ("action", Some("describe")) => {
            // Names have spaces (`cloud exec`); unquoted words join.
            let words = rest.get(1..).unwrap_or_default();
            if words.is_empty() || words.iter().any(|word| word.starts_with('-')) {
                return Err(UsageError::new(messages.action_describe_usage));
            }
            call("action.describe", json!({ "action": words.join(" ") }))
        }
        ("action", Some("run")) => {
            let Some((id, tail)) = rest[1..].split_first() else {
                return Err(UsageError::new(messages.action_run_usage));
            };
            // `-`: the actions on stdin, as one `action.batch` transaction.
            if id == "-" {
                batch::parse_batch(tail, &mut std::io::stdin().lock(), action_origin())?
            } else {
                run_action(id, tail, ActionName::Any)?
            }
        }
        ("settings" | "config", Some("list")) => {
            return settings::parse_list(rest.get(1..).unwrap_or_default());
        }
        ("settings" | "config", Some(verb)) if settings::VERBS.contains(&verb) => {
            settings::parse(rest)?
        }
        // `accounts.list`: AI provider accounts, no secrets.
        ("accounts", Some("list")) => {
            if rest.len() > 1 {
                return Err(UsageError::new(messages.scope_usage.replace("{scope}", scope)));
            }
            call("accounts.list", json!({}))
        }
        // Unapplied Ghostty keys/binds (R92), as Settings > Terminal.
        ("ghostty", Some("diagnostics")) => {
            if rest.len() > 1 {
                return Err(UsageError::new(messages.scope_usage.replace("{scope}", scope)));
            }
            call("ghostty.diagnostics", json!({}))
        }
        // Deduped errors/crashes: log, consoles, acpmux, Chief, crash reports.
        ("errors", None | Some("list")) => {
            let tail = if rest.len() > 1 { &rest[1..] } else { &[] };
            let options = Options::parse(
                tail,
                &["since", "source", "level", "text", "limit"],
                &["top", "no-harvest"],
            )?;
            let mut params = Map::new();
            for key in ["since", "level", "text"] {
                if let Some(value) = options.value(key) {
                    params.insert(key.into(), json!(value));
                }
            }
            let sources = options.values("source");
            if !sources.is_empty() {
                params.insert("source".into(), json!(sources));
            }
            if let Some(limit) = options.value("limit") {
                params.insert("limit".into(), json!(parse_limit(limit, scope)?));
            }
            if options.flag("top") {
                params.insert("order".into(), json!("count"));
            }
            if options.flag("no-harvest") {
                params.insert("harvest".into(), json!(false));
            }
            AppCommand::Call {
                method: "errors.list",
                params: Value::Object(params),
                timeout: Some(ERRORS_TIMEOUT),
                pick: None,
            }
        }
        ("errors", Some("clear")) => {
            let options = Options::parse(&rest[1..], &["fingerprint"], &[])?;
            let fingerprints = options.values("fingerprint");
            let params = if fingerprints.is_empty() {
                json!({})
            } else {
                json!({ "fingerprints": fingerprints })
            };
            call("errors.clear", params)
        }
        // Bookmarks of a browser profile (plans/cmux-next/bookmarks.md).
        ("bookmark", Some(verb @ ("list" | "search"))) => {
            let (text, tail) = read_text(verb, &rest[1..], scope)?;
            let options = Options::parse(tail, &["folder", "profile", "limit"], &[])?;
            let mut params = read_query(&options, text, &["folder", "profile"]);
            if let Some(limit) = options.value("limit") {
                params.insert("limit".into(), json!(parse_limit(limit, scope)?));
            }
            call("bookmark.list", Value::Object(params))
        }
        ("events", _) => {
            let options = Options::parse(
                rest,
                &["after", "name", "category", "timeout", "until", "match"],
                &["no-heartbeats"],
            )?;
            let mut params = Map::new();
            if let Some(after) = options.value("after") {
                let after: i64 = after.parse().map_err(|_| {
                    UsageError::new(messages.events_after_invalid.replace("{value}", after))
                })?;
                params.insert("after_seq".into(), json!(after));
            }
            let names = options.values("name");
            if !names.is_empty() {
                params.insert("names".into(), json!(names));
            }
            let categories = options.values("category");
            if !categories.is_empty() {
                params.insert("categories".into(), json!(categories));
            }
            if options.flag("no-heartbeats") {
                params.insert("include_heartbeats".into(), json!(false));
            }
            let timeout = options
                .value("timeout")
                .map(|text| super::command::parse_duration_ms("events: --timeout", text))
                .transpose()?
                .map(Duration::from_millis);
            let until = super::event_match::EventMatch::new(
                "events",
                options.value("until"),
                &options.values("match"),
            )?;
            let wait = events::EventsWait { until, timeout };
            AppCommand::Events { params: Value::Object(params), wait }
        }
        // Alias of `home invite-to-team`.
        ("team", Some("invite")) => {
            run_action("home invite-to-team", rest.get(1..).unwrap_or_default(), ActionName::Cli)?
        }
        // Any other words name an action by its CLI name (`app new-window`).
        _ => {
            let words: Vec<&String> = args.iter().take_while(|arg| !arg.starts_with('-')).collect();
            if words.len() < 2 {
                return Err(UsageError::new(messages.scope_usage.replace("{scope}", scope)));
            }
            let name = words.iter().map(|word| word.as_str()).collect::<Vec<_>>().join(" ");
            run_action(&name, &args[words.len()..], ActionName::Cli)?
        }
    };
    Ok(Some(command))
}

/// Relative `path`/`out`/`cwd`/`fromFolder` made absolute ([`caller_absolute`]); the app
/// runs elsewhere. Absolute, `~/…`, `-`, non-strings pass as is.
fn caller_path(value: Value) -> Value {
    match value.as_str().and_then(caller_absolute) {
        Some(path) => json!(path),
        None => value,
    }
}

/// Relative path joined to the cwd (`.` dropped); `None` for absolute, `~/…`, `-`, empty, no
/// cwd. Sole place: [`caller_path`], `cloud_start_chat::local_folder`.
pub(in crate::cli) fn caller_absolute(text: &str) -> Option<String> {
    let path = Path::new(text);
    if text == "-" || text.is_empty() || path.is_absolute() || text.starts_with('~') {
        return None;
    }
    let cwd = std::env::current_dir().ok()?;
    let joined: PathBuf = cwd
        .join(path)
        .components()
        .filter(|part| !matches!(part, std::path::Component::CurDir))
        .collect();
    Some(joined.to_string_lossy().into_owned())
}

/// `cli` when a person runs the command at a terminal, else `script`.
pub(super) fn action_origin() -> &'static str {
    use std::io::IsTerminal;
    if std::io::stdin().is_terminal() && std::io::stdout().is_terminal() { "cli" } else { "script" }
}

/// Flag to camelCase (`--keep-sessions` → `keepSessions`).
pub(in crate::cli) fn argument_name(flag: &str) -> String {
    let mut name = String::with_capacity(flag.len());
    let mut upper = false;
    for character in flag.chars() {
        if character == '-' || character == '_' {
            upper = true;
        } else if upper {
            name.extend(character.to_uppercase());
            upper = false;
        } else {
            name.push(character);
        }
    }
    name
}

/// `search <text>`'s text, then options.
fn read_text<'a>(
    verb: &str,
    args: &'a [String],
    scope: &str,
) -> Result<(Option<&'a String>, &'a [String]), UsageError> {
    if verb == "list" {
        return Ok((None, args));
    }
    let messages = &crate::localization::catalog().app_control;
    match args.split_first() {
        Some((text, tail)) if !text.starts_with("--") => Ok((Some(text), tail)),
        _ => Err(UsageError::new(messages.search_text_usage.replace("{scope}", scope))),
    }
}

/// The params of a `list` or `search` read: the named options and the text.
fn read_query(options: &Options, text: Option<&String>, keys: &[&str]) -> Map<String, Value> {
    let mut params = Map::new();
    for key in keys {
        if let Some(value) = options.value(key) {
            params.insert((*key).into(), json!(value));
        }
    }
    if let Some(text) = text {
        params.insert("text".into(), json!(text));
    }
    params
}

fn parse_limit(value: &str, scope: &str) -> Result<u64, UsageError> {
    let messages = &crate::localization::catalog().app_control;
    value
        .parse::<u64>()
        .ok()
        .filter(|limit| *limit > 0)
        .ok_or_else(|| UsageError::new(messages.scope_usage.replace("{scope}", scope)))
}

/// `action.run`: `--target ID`, `--no-wait`, `--interactive`, `--<arg> VALUE` or
/// `--arg name=value`.
pub(super) fn run_action(
    action: &str,
    args: &[String],
    name: ActionName,
) -> Result<AppCommand, UsageError> {
    let messages = &crate::localization::catalog().app_control;
    let mut params = action_run_params(action, name, action_origin());
    let mut arguments = Map::new();
    let mut index = 0;
    while index < args.len() {
        let flag = args[index].as_str();
        // `--` only separates the action's arguments from the CLI's options.
        if flag == "--" {
            index += 1;
            continue;
        }
        let Some(name) = flag.strip_prefix("--") else {
            return Err(UsageError::new(messages.unexpected_argument.replace("{value}", flag)));
        };
        match name {
            "wait" | "no-wait" | "interactive" | "join-only" => {
                if name == "join-only" {
                    params.insert("join_only".into(), json!(true));
                    index += 1;
                    continue;
                }
                let key = if name == "interactive" { "interactive" } else { "wait" };
                params.insert(key.into(), json!(name != "no-wait"));
                index += 1;
                continue;
            }
            "focus" => {
                // `open-remote`-style `focus` arg: flag sets it, optional `true`/`false` next.
                let mut value = true;
                if super::action_hint::action_takes_argument(action, "focus") {
                    if let Some(word @ ("true" | "false")) = args.get(index + 1).map(String::as_str)
                    {
                        value = word == "true";
                        index += 1;
                    }
                    arguments.insert("focus".into(), json!(value));
                }
                params.insert("focus".into(), json!(value));
                index += 1;
                continue;
            }
            // `--no-focus`: request `focus: false`, never an argument the action lacks. Agents'
            // `cloud start-session` pass it (cloud_start_chat.rs).
            "no-focus" => {
                if super::action_hint::action_takes_argument(action, "focus") {
                    arguments.insert("focus".into(), json!(false));
                }
                params.insert("focus".into(), json!(false));
                index += 1;
                continue;
            }
            _ => {}
        }
        // `--n v`, `--n=v`, or bare `--n` (true).
        let (name, value) = match name.split_once('=') {
            Some((name, value)) => (name.to_owned(), json!(value)),
            None => match args.get(index + 1) {
                Some(value) if !value.starts_with("--") => {
                    index += 1;
                    (name.to_owned(), json!(value))
                }
                _ if name == "target" || name == "arg" => {
                    return Err(UsageError::new(messages.missing_value.replace("{flag}", flag)));
                }
                _ => (name.to_owned(), json!(true)),
            },
        };
        index += 1;
        match name.as_str() {
            // `--target vm:ID` is the app's `machine:ID` (vm_words.rs).
            "target" => {
                params.insert("target".into(), super::vm_words::app_target(value));
            }
            "arg" => {
                let text = value.as_str().unwrap_or_default();
                let (key, value) = text
                    .split_once('=')
                    .ok_or_else(|| UsageError::new(messages.arg_shape.replace("{value}", text)))?;
                arguments.insert(key.into(), json!(value));
            }
            // `--focus=…` sets arg and run focus; non-boolean is a usage error.
            "focus" if super::action_hint::action_takes_argument(action, "focus") => {
                let on = match value.as_str() {
                    None | Some("true") => true,
                    Some("false") => false,
                    Some(text) => {
                        return Err(UsageError::new(
                            messages
                                .flag_bool
                                .replace("{flag}", "--focus")
                                .replace("{value}", text),
                        ));
                    }
                };
                params.insert("focus".into(), json!(on));
                arguments.insert("focus".into(), json!(on));
            }
            // `--yes` ("I confirm") becomes `confirm` (`settings set`, `cloud kill-machine`).
            "yes" if super::action_hint::action_takes_argument(action, "confirm") => {
                arguments.insert("confirm".into(), value);
            }
            // File read here so contents stay out of argv/`ps` (`cmux migrate`).
            "contents-file" if super::action_hint::action_takes_argument(action, "contents") => {
                let path = caller_path(value);
                let path = path.as_str().unwrap_or_default();
                let text = std::fs::read_to_string(path)
                    .map_err(|error| UsageError::new(format!("--contents-file {path}: {error}")))?;
                arguments.insert("contents".into(), json!(text));
            }
            _ => {
                let key = argument_name(&name);
                // Caller-relative paths; `fromFolder` is always a local folder.
                let file = matches!(
                    key.as_str(),
                    "path" | "out" | "bootstrapScript" | "machineConfig" | "fromFolder"
                ) || (key == "cwd" && cwd_is_callers(action));
                let value = if file { caller_path(value) } else { value };
                let value =
                    if key == "machine" { super::vm_words::app_target(value) } else { value };
                arguments.insert(key, value);
            }
        }
    }
    // A flag the action does not take is a usage error here, with the action's usage, before any
    // app is reached (cmux-power-mode FEEDBACK.md 2: `action run app.install --arg app=...` once
    // ran with an argument it did not take). The app refuses it too, but only as `invalid_params`
    // once connected. An action the catalog does not know (an extension's, a newer app's) goes as
    // typed.
    if let Some(key) =
        arguments.keys().find(|key| super::action_hint::refuses_argument(action, key))
    {
        return Err(UsageError::new(
            messages
                .unknown_action_argument
                .replace("{flag}", &format!("--{}", super::action_hint::flag_name(key)))
                .replace("{action}", action)
                .replace("{usage}", &super::app_action_help::usage_hint(action)),
        ));
    }
    if !arguments.is_empty() {
        params.insert("args".into(), Value::Object(arguments));
    }
    let wait = params.get("wait").and_then(Value::as_bool) == Some(true);
    Ok(AppCommand::Call {
        method: "action.run",
        params: Value::Object(params),
        timeout: Some(if wait { waiting_run_timeout(action) } else { READ_TIMEOUT }),
        pick: None,
    })
}

/// Whether `cwd` is local; remote/cloud/agent `cwd` (`open-remote HOST --cwd .`) is
/// sent as typed. `action`: CLI name or action id.
fn cwd_is_callers(action: &str) -> bool {
    let first = action.split([' ', '.']).next().unwrap_or_default();
    !(matches!(first, "remote" | "open-remote" | "cloud" | "agent")
        || first.starts_with("cloud")
        || action == "palette.newAgentChat")
}

pub(super) fn run(global: &GlobalArgs, command: AppCommand) -> i32 {
    match run_command(global, command) {
        Ran::Done(code) => code,
        Ran::NoSuchCliAction { name, .. }
            if super::action_hint::non_verb_action(&name).is_some() =>
        {
            super::action_hint::report(&name, global.output)
                .unwrap_or(super::action_hint::EXIT_CODE)
        }
        Ran::NoSuchCliAction { scope, .. } => {
            let messages = &crate::localization::catalog().app_control;
            failure(
                "usage.invalid",
                &messages.scope_usage.replace("{scope}", &scope),
                global.output,
                2,
            )
        }
    }
}

/// `<noun> move-to-window --new` → `move-to-new-window`'s name and flags; else `None`.
pub(super) fn new_window_spelling(name: &str, args: &[String]) -> Option<(String, Vec<String>)> {
    let noun = name.strip_suffix(" move-to-window")?;
    let is_new = |arg: &String| matches!(arg.as_str(), "--new" | "--new=true");
    if !args.iter().any(is_new) {
        return None;
    }
    let rest = args.iter().filter(|arg| !is_new(arg)).cloned().collect();
    Some((format!("{noun} move-to-new-window"), rest))
}

/// `cmux pane record …` (`pane` isn't an app scope); else `None`.
pub(super) fn run_pane_record(global: &GlobalArgs, args: &[String]) -> Option<i32> {
    if args.first().map(String::as_str) != Some("pane")
        || args.get(1).map(String::as_str) != Some("record")
    {
        return None;
    }
    Some(match record::parse(record::Noun::Pane, args.get(1..).unwrap_or_default()) {
        Ok(command) => run(global, command),
        Err(error) => failure("usage.invalid", &error.0, global.output, 2),
    })
}

/// One `action.run` of a CLI action; `None` if no app/action (caller reports usage).
pub(super) fn run_cli_action(global: &GlobalArgs, name: &str, args: &[String]) -> Option<i32> {
    let command = match run_action(name, args, ActionName::Cli) {
        Ok(command) => command,
        // A cataloged verb's own usage error, never "unknown resource scope" (the caller's
        // fallback once printed that for `apps install REF` with a stray word or flag).
        Err(error) if super::action_hint::offered_app_action(name) => {
            return Some(failure("usage.invalid", &format!("cmux: {}", error.0), global.output, 2));
        }
        Err(_) => return None,
    };
    if let Some(refusal) = command_refusal(&command) {
        return Some(super::wire::print_operation_error(&refusal, global.output));
    }
    // Missing/non-app socket: no CLI action. A catalog action says it needs the app; "unknown
    // action" cost GPT 6.1 Sol 25 steps, 550k tokens (tests/tool-evals r13d).
    let mut stream = match connect_command(global) {
        Ok(stream) => stream,
        Err(error) if super::action_hint::offered_app_action(name) => {
            let message = error.get("message").and_then(Value::as_str).unwrap_or_default();
            return Some(failure("app.unreachable", message, global.output, 3));
        }
        Err(_) => return None,
    };
    let terminal = {
        use std::io::IsTerminal as _;
        std::io::stderr().is_terminal()
    };
    if let Some(notice) = person_wait_notice(name, &command, terminal) {
        eprintln!("{notice}");
    }
    match call(global, &mut stream, command) {
        Ran::Done(code) => Some(code),
        Ran::NoSuchCliAction { .. } => None,
    }
}

/// Terminal note while a run awaits the person (`apps install` consent card); 200 s of
/// silence read as a hang (ask-b6bc62ad66). `None` off a terminal or if not waiting.
pub(super) fn person_wait_notice(
    name: &str,
    command: &AppCommand,
    terminal: bool,
) -> Option<String> {
    let AppCommand::Call { timeout: Some(timeout), .. } = command else { return None };
    (terminal && PERSON_ACTIONS.contains(&name) && *timeout == PERSON_RUN_TIMEOUT).then(|| {
        format!(
            "Waiting for you in cmux: confirm or decline `{name}` on its card there (up to {} s).",
            PERSON_RUN_TIMEOUT.as_secs() - 10
        )
    })
}

enum Ran {
    Done(i32),
    /// No CLI action by this name (`scope`: first word).
    NoSuchCliAction {
        scope: String,
        name: String,
    },
}

fn run_command(global: &GlobalArgs, command: AppCommand) -> Ran {
    if let Some(refusal) = command_refusal(&command) {
        return Ran::Done(super::wire::print_operation_error(&refusal, global.output));
    }
    if let AppCommand::Settings(command) = command {
        return Ran::Done(command.run(global));
    }
    match &command {
        AppCommand::Version => return Ran::Done(version::run(global)),
        AppCommand::Nightly(command) => return Ran::Done(nightly::run(global, command)),
        AppCommand::Perf(cmd) if cmd.local() => return Ran::Done(perf::run(global, cmd)),
        AppCommand::Live(command) => {
            let command =
                live::routed(command, global.socket.as_deref(), global.session.as_deref());
            return Ran::Done(live::run(global, &command));
        }
        AppCommand::Inner(command) => return Ran::Done(inner::run(global, command)),
        AppCommand::Try(command) => return Ran::Done(try_cmd::run(global, command)),
        AppCommand::Share(command) => return Ran::Done(try_cmd::run_share(global, command)),
        AppCommand::Published(parsed) => return Ran::Done(published::run(global, parsed)),
        AppCommand::LaunchTimes(command) => return Ran::Done(launch_times::run(global, command)),
        // Its own connections, one per capture in flight.
        AppCommand::Record(request) => return Ran::Done(record::run(global, request.clone())),
        AppCommand::Health(command) => return Ran::Done(health::run(global, command)),
        AppCommand::MachinePorts(command) => return Ran::Done(machine_ports::run(global, command)),
        AppCommand::WebPieces(command) => return Ran::Done(web_pieces::run(global, command)),
        AppCommand::Phone { device, then } => {
            return Ran::Done(phone::run(global, device.as_deref(), then));
        }
        AppCommand::WebCas(command) => return Ran::Done(web_cas::run(global, command)),
        AppCommand::Ui(command) => return Ran::Done(ui_goto::run(global, command)),
        _ => {}
    }
    let mut stream = match connect_command(global) {
        Ok(stream) => stream,
        Err(error) => return Ran::Done(super::wire::print_local_error(&error, global.output, 3)),
    };
    call(global, &mut stream, command)
}

/// App connection ([`command_socket`]); bad named socket: `socket.unreachable` or
/// `socket.wrong_kind`, no fallback.
pub(super) fn connect_command(global: &GlobalArgs) -> Result<UnixStream, Value> {
    connect_command_or_wait(global).map_err(|failure| failure.error)
}

/// [`connect_command`] error; `may_pass` if waiting can fix it (server restart), per this connect.
pub(super) struct ConnectFailure {
    pub error: Value,
    pub may_pass: bool,
}

/// [`connect_command`] that says whether its failure may pass by waiting.
pub(super) fn connect_command_or_wait(global: &GlobalArgs) -> Result<UnixStream, ConnectFailure> {
    let stream = connect_command_or_wait_unchecked(global)?;
    // Warns, once, when the app on the other end is older than this installed CLI: the app the
    // stream reached (a `--socket` daemon's app, not the daemon).
    if let Some(path) =
        stream.peer_addr().ok().and_then(|at| at.as_pathname().map(Path::to_path_buf))
    {
        super::stale_app::warn_if_stale(global, &path);
    }
    Ok(stream)
}

fn connect_command_or_wait_unchecked(global: &GlobalArgs) -> Result<UnixStream, ConnectFailure> {
    let fixed = |error| ConnectFailure { error, may_pass: false };
    let socket = command_socket(global).map_err(fixed)?;
    let uid = cmux_tui_core::platform::effective_uid();
    let Some(flag) = socket.named_by else {
        return connect_for_uid(&socket.path, uid).map_err(|error| ConnectFailure {
            may_pass: socket_gone(&error),
            error: typed("app.unreachable", connect_message(&socket.path, &error), None),
        });
    };
    let messages = &crate::localization::catalog().app_control;
    let path = socket.path.display().to_string();
    let unreachable = |error: &dyn std::fmt::Display| {
        let message = messages
            .explicit_unreachable
            .replace("{path}", &path)
            .replace("{flag}", flag)
            .replace("{error}", &error.to_string());
        typed("socket.unreachable", message, Some(&socket))
    };
    let mut stream = connect_for_uid(&socket.path, uid).map_err(|error| ConnectFailure {
        may_pass: socket_gone(&error),
        error: unreachable(&error),
    })?;
    // Only an app answers `system.ping` with `pong`; `--app-socket` names it directly.
    if flag == "--socket" {
        // App refusal: coded object (password mode, pre-`auth.login`); daemon's: a string.
        let pong = exchange(&mut stream, "system.ping", json!({}), READ_TIMEOUT);
        let is_app = match &pong {
            Ok(Ok(result)) => result.get("pong") == Some(&Value::Bool(true)),
            Ok(Err(error)) => error.get("code").is_some_and(Value::is_string),
            // Dropped or silent: an app restarting its control server, not another socket kind.
            Err(message)
                if is_dropped(message) || *message == wait::timeout_message(READ_TIMEOUT) =>
            {
                return Err(ConnectFailure { may_pass: true, error: unreachable(message) });
            }
            // A daemon's refusal of the unknown line is a plain-text line.
            Err(_) => false,
        };
        if !is_app {
            // `--socket` names a session daemon: its app ([`socket_path`]) answers the app half,
            // so one `--socket` serves a command that reads the daemon and then the app (`ext shot
            // --no-reload`'s picture). Only a daemon no app owns is the wrong kind.
            if let Ok(owner) = socket_path(global) {
                return connect_for_uid(&owner, uid).map_err(|error| ConnectFailure {
                    may_pass: socket_gone(&error),
                    error: typed("app.unreachable", connect_message(&owner, &error), None),
                });
            }
            let message = messages.wrong_kind.replace("{path}", &path);
            return Err(fixed(typed("socket.wrong_kind", message, Some(&socket))));
        }
    }
    Ok(stream)
}

fn typed(code: &str, message: String, socket: Option<&AppSocket>) -> Value {
    let details = match socket {
        Some(socket) => json!({
            "socket": socket.path.display().to_string(),
            "flag": socket.named_by,
        }),
        None => json!({}),
    };
    json!({ "code": code, "message": message, "details": details, "retryable": false })
}

/// Chief writes (cx-ebm.60.9 layer 1): refused for agents pre-connect.
fn chief_action_refusal(method: &str, params: &Value) -> Option<Value> {
    if method != "action.run" {
        return None;
    }
    let action = params.get("action").and_then(Value::as_str)?;
    super::chief::registry::agent_app_action_refusal(action)
}

/// [`chief_action_refusal`] of a command that calls one action.
fn command_refusal(command: &AppCommand) -> Option<Value> {
    match command {
        AppCommand::Call { method, params, .. } => chief_action_refusal(method, params),
        _ => None,
    }
}

fn call(global: &GlobalArgs, stream: &mut UnixStream, command: AppCommand) -> Ran {
    let (method, mut params, timeout, pick, screenshot_out) = match command {
        AppCommand::Call { method, params, timeout, pick } => (method, params, timeout, pick, None),
        AppCommand::Screenshot { params, out } => {
            ("browser.page.screenshot", params, Some(SCREENSHOT_TIMEOUT), None, Some(out))
        }
        AppCommand::Events { params, wait } => {
            return Ran::Done(stream_events(stream, params, &wait, global.output));
        }
        AppCommand::DebugCall { method, params } => {
            return Ran::Done(call::run(global, stream, &method, params));
        }
        AppCommand::Renderers { params } => {
            return Ran::Done(renderers::run(global, stream, params));
        }
        AppCommand::RendererProfile { params } => {
            return Ran::Done(renderers::run_profile(global, stream, params));
        }
        AppCommand::ChatPerf { params, seconds } => {
            return Ran::Done(chat_perf::run(global, stream, params, seconds));
        }
        AppCommand::Perf(command) => return Ran::Done(perf::run_on(global, stream, &command)),
        AppCommand::MacScreenReplay(replay) => {
            return Ran::Done(mac_screen_replay::run(global, stream, replay));
        }
        AppCommand::ChatMemory { empty } => {
            return Ran::Done(chat_memory::run(global, stream, &empty));
        }
        AppCommand::ChatPageSource { params } => {
            return Ran::Done(chat_perf::run_page_source(global, stream, params));
        }
        AppCommand::Record(request) => return Ran::Done(record::run(global, request)),
        AppCommand::Settings(command) => return Ran::Done(command.run(global)),
        AppCommand::Right { params, then } => return right::run(global, stream, params, *then),
        AppCommand::PasskeyWait { params, limit } => {
            return Ran::Done(passkey::run(global, stream, &params, limit));
        }
        AppCommand::Version => return Ran::Done(version::run(global)),
        AppCommand::Nightly(command) => return Ran::Done(nightly::run(global, &command)),
        AppCommand::Live(command) => {
            let command =
                live::routed(&command, global.socket.as_deref(), global.session.as_deref());
            return Ran::Done(live::run(global, &command));
        }
        AppCommand::Inner(command) => return Ran::Done(inner::run(global, &command)),
        AppCommand::Try(command) => return Ran::Done(try_cmd::run(global, &command)),
        AppCommand::Share(command) => return Ran::Done(try_cmd::run_share(global, &command)),
        AppCommand::Published(parsed) => return Ran::Done(published::run(global, &parsed)),
        AppCommand::LaunchTimes(command) => return Ran::Done(launch_times::run(global, &command)),
        AppCommand::Health(command) => return Ran::Done(health::run(global, &command)),
        AppCommand::MachinePorts(command) => {
            return Ran::Done(machine_ports::run(global, &command));
        }
        AppCommand::WebPieces(command) => return Ran::Done(web_pieces::run(global, &command)),
        AppCommand::Phone { device, then } => {
            return Ran::Done(phone::run(global, device.as_deref(), &then));
        }
        AppCommand::WebCas(command) => return Ran::Done(web_cas::run(global, &command)),
        AppCommand::Ui(command) => return Ran::Done(ui_goto::run(global, &command)),
        AppCommand::Open { requests, stop_on_failure } => {
            let mut status = 0;
            for request in requests {
                if request.method == "browser.open_link" {
                    status = status.max(open_link::run(global, stream, request));
                    if stop_on_failure && status != 0 {
                        break;
                    }
                    continue;
                }
                let timeout = Some(request.timeout());
                if let Ran::Done(code) = call(
                    global,
                    stream,
                    AppCommand::Call {
                        method: request.method,
                        params: request.params,
                        timeout,
                        pick: None,
                    },
                ) {
                    status = status.max(code);
                }
                if stop_on_failure && status != 0 {
                    break;
                }
            }
            return Ran::Done(status);
        }
    };
    if let Some(refusal) = chief_action_refusal(method, &params) {
        return Ran::Done(super::wire::print_operation_error(&refusal, global.output));
    }
    let cli_name = params.get("cli") == Some(&Value::Bool(true));
    // Keyed so a retry isn't a second run.
    let keyed = [
        "action.run",
        "action.batch",
        "browser.page.new_tab",
        "browser.page.select_tab",
        "browser.page.close",
    ];
    let key = if keyed.contains(&method) {
        match insert_run_key(&mut params, global.idempotency_key.as_deref()) {
            Ok(key) => Some(key),
            Err(error) => return Ran::Done(failure("app.transport", &error, global.output, 3)),
        }
    } else if global.idempotency_key.is_some() {
        let message = "--idempotency-key is accepted only for mutations";
        return Ran::Done(failure("usage.invalid", message, global.output, 2));
    } else {
        None
    };
    let report = super::wire::KeyReport::new(key.as_deref());
    // Restore default SIGINT/TERM/HUP so Ctrl-C ends an open wait; flags miss a blocking read.
    #[cfg(unix)]
    if timeout.is_none() && crate::restore_default_termination_signals().is_err() {
        return Ran::Done(130);
    }
    if output_shows_notes(global.output)
        && let Some(note) = settings::waiting_note(method, &params)
    {
        eprintln!("{note}");
    }
    // A move says it started at once, not at its end (app/move_wait.rs).
    if global.output == OutputMode::Human && move_wait::waits(method, &params) {
        eprintln!("{}", move_wait::start_note(&params));
    }
    // Tabs before the run, so the new one is the absent one (mac_screen_view).
    let mac_screens_before = super::mac_screen_view::opens_tab(method, &params)
        .then(|| super::mac_screen_view::request_state(stream, None).ok())
        .flatten()
        .map(|state| super::mac_screen_view::keys(&state));
    let began = Instant::now();
    let response = match wait::request(global, stream, method, &params, timeout)
        .and_then(|response| join_change(global, stream, method, &params, timeout, response))
        .and_then(|response| settle_move(global, stream, method, &params, timeout, began, response))
    {
        Ok(response) => response,
        Err(error) => {
            let code = super::wire::print_local_error(&error, global.output, 3);
            report.finish(global.output);
            return Ran::Done(code);
        }
    };
    match response {
        Ok(result) if screenshot_out.is_some() => {
            Ran::Done(save_screenshot(result, screenshot_out.flatten().as_deref(), global.output))
        }
        Ok(result) => {
            let value = match pick {
                Some(key) => result.get("topology").and_then(|topology| topology.get(key)).cloned(),
                None => None,
            }
            .unwrap_or(result);
            let mut value = value;
            if let Some(before) = &mac_screens_before
                && let Ok(after) = super::mac_screen_view::request_state(stream, None)
            {
                let device = params.pointer("/args/device").and_then(Value::as_str);
                let row = super::mac_screen_view::opened_row(before, &after, device);
                super::mac_screen_view::with_opened(&mut value, row);
            }
            warn_unstable_handles(method, &value, global.output);
            if navigate_load::navigates(method) {
                let tab = params.get("tab").or_else(|| value.get("tab")).and_then(Value::as_str);
                let tab = tab.map(str::to_owned);
                navigate_load::settle(global, stream, tab.as_deref(), &mut value);
            }
            open_created(global, stream, &params, &value);
            if global.output == OutputMode::Human
                && let Some(line) = super::share_cli::human_line(&params, &value)
                    .or_else(|| super::vm::created_line(&params, &value, global))
            {
                print!("{line}");
                return Ran::Done(0);
            }
            let code = super::wire::print_local_success(&value, global.output);
            // Explain grey areas of a masked capture.
            if global.output == OutputMode::Human
                && let Some(note) = page::masked_note(&params, &value)
            {
                println!("{note}");
            }
            Ran::Done(code)
        }
        // `not_found` sans `reason`: no CLI action; with one, a missing target (error).
        Err(error)
            if cli_name && error_code(&error) == Some("not_found") && !names_a_target(&error) =>
        {
            let name = params["action"].as_str().unwrap_or_default().to_owned();
            let scope = name.split(' ').next().unwrap_or_default().to_owned();
            Ran::NoSuchCliAction { scope, name }
        }
        Err(mut error) => {
            if error_code(&error) == Some("method_not_found") {
                skew::annotate(stream, method, &mut error);
            }
            settings::explain_refusal(method, &params, &mut error);
            // A close with no outcome: whether the tab is gone is the outcome (close_outcome.rs).
            let after = if !refused_before_running(&error)
                && error_code(&error) != Some("not_found")
                && close_outcome::closes_a_tab(method, &params)
            {
                close_outcome::read(global, &params)
            } else {
                close_outcome::AfterClose::Unknown
            };
            if after == close_outcome::AfterClose::Closed {
                report.succeeded();
                let answer = close_outcome::closed_answer(&params);
                return Ran::Done(super::wire::print_local_success(&answer, global.output));
            }
            if refused_before_running(&error) {
                report.succeeded();
            } else {
                report.annotate(&mut error, global.output);
            }
            let code = super::wire::print_local_error(&error, global.output, 1);
            if after == close_outcome::AfterClose::Open && output_shows_notes(global.output) {
                eprintln!("{}", close_outcome::still_open_note(&params));
            }
            report.finish(global.output);
            Ran::Done(code)
        }
    }
}

/// Cloud change awaiting Allow (join.rs): say `pending` now, re-ask with a new key
/// (the old replays it) until done.
fn join_change(
    global: &GlobalArgs,
    stream: &mut UnixStream,
    method: &str,
    params: &Value,
    timeout: Option<Duration>,
    response: Result<Value, Value>,
) -> Result<Result<Value, Value>, Value> {
    let first = match response {
        Ok(first) if method == "action.run" && join::joins(&first) => first,
        other => return Ok(other),
    };
    join::join(
        first,
        join::JOIN_LIMIT,
        Instant::now,
        |answer| match global.output {
            OutputMode::Human => eprintln!("{}", join::note(answer)),
            OutputMode::Json | OutputMode::JsonLines => eprintln!("{answer}"),
            OutputMode::Quiet => {}
        },
        || {
            let mut again = params.clone();
            insert_run_key(&mut again, None).map_err(|error| json!({ "message": error }))?;
            wait::request(global, stream, method, &again, timeout)
        },
    )
}

/// A Move to Cloud or Bring Back Local still going when the app's 40 s wait ended: joined under
/// its own key until it ends (app/move_wait.rs), never run again.
fn settle_move(
    global: &GlobalArgs,
    stream: &mut UnixStream,
    method: &str,
    params: &Value,
    timeout: Option<Duration>,
    began: Instant,
    response: Result<Value, Value>,
) -> Result<Result<Value, Value>, Value> {
    if !move_wait::waits(method, params) {
        return Ok(response);
    }
    let again = move_wait::join_params(params);
    move_wait::settle(
        response,
        move_wait::MOVE_LIMIT,
        began,
        Instant::now,
        std::thread::sleep,
        || match global.output {
            OutputMode::Human => eprintln!("{}", move_wait::note(params)),
            OutputMode::Json | OutputMode::JsonLines | OutputMode::Quiet => {}
        },
        || wait::request(global, stream, method, &again, timeout),
    )
}

/// After a person's `cloud new-machine`, show a workspace there (Leo, 2026-11-06: "the
/// terminal I open on the top right button works thru that machine"). Not for JSON/quiet
/// runs or a starting machine; a failed open is a note.
fn open_created(global: &GlobalArgs, stream: &mut UnixStream, params: &Value, value: &Value) {
    let Some(target) = created_target(global.output, params, value) else { return };
    let Ok(AppCommand::Call { method, mut params, timeout, .. }) = open_created_command(target)
    else {
        return;
    };
    let opened = insert_run_key(&mut params, None)
        .map_err(|error| json!({ "message": error }))
        .and_then(|_| wait::request(global, stream, method, &params, timeout));
    if let Ok(Err(error)) | Err(error) = opened {
        let reason = error.get("message").and_then(Value::as_str).unwrap_or("no answer");
        eprintln!("cmux: the machine is made, but its workspace did not open: {reason}");
    }
}

/// Opens the new machine's first workspace. Not `cloud open-machine` (GUI-only, "No CLI
/// command"). `--focus`: needed for `allowsViewChange`.
fn open_created_command(target: String) -> Result<AppCommand, UsageError> {
    let args = ["--target".to_owned(), target, "--focus".to_owned()];
    run_action("cloud new-terminal-on-machine", &args, ActionName::Cli)
}

/// [`open_created`]'s target, else `None`.
fn created_target(output: OutputMode, params: &Value, value: &Value) -> Option<String> {
    if output != OutputMode::Human || params.get("action")?.as_str()? != "cloud new-machine" {
        return None;
    }
    // `--no-focus` leaves the view alone.
    if params.get("focus").and_then(Value::as_bool) == Some(false) {
        return None;
    }
    let result = value.get("result")?;
    if result.get("pending").and_then(Value::as_bool) == Some(true) {
        return None;
    }
    result.get("target").and_then(Value::as_str).map(str::to_owned).or_else(|| {
        result.get("machine_id").and_then(Value::as_str).map(|id| format!("machine:{id}"))
    })
}

/// Progress notes go to stderr for a person, never in JSON or quiet output.
fn output_shows_notes(output: OutputMode) -> bool {
    output == OutputMode::Human
}

fn error_code(error: &Value) -> Option<&str> {
    error.get("code").and_then(Value::as_str)
}

/// `not_found` with `reason`: missing target.
fn names_a_target(error: &Value) -> bool {
    error.get("data").and_then(|data| data.get("reason")).is_some()
}

/// Retried silently: the app never reached it. `busy`/`timeout` with `not_run`, and
/// `unavailable` only with `data.state: "not_run"` (reconnect barrier, #32724). Other
/// `unavailable`s are decided refusals that repeat: report at once (`splitDown` on agent
/// chat took 45 s). So is `in_progress`.
fn retry_before_running(error: &Value) -> bool {
    match error_code(error) {
        Some("busy" | "timeout") => refused_before_running(error),
        Some("unavailable") => {
            error.pointer("/data/state").and_then(Value::as_str) == Some("not_run")
        }
        _ => false,
    }
}

/// `data.not_run`: refused before any work, so nothing applied and no retry key. Refusals
/// from the work (`unavailable` mid-run) keep the retry note.
fn refused_before_running(error: &Value) -> bool {
    let data = error.get("data").unwrap_or(&Value::Null);
    data.get("not_run") == Some(&Value::Bool(true))
        || data.get("state").and_then(Value::as_str) == Some("not_run")
}

fn busy_retry_delay(error: &Value) -> Duration {
    error
        .get("data")
        .and_then(|data| data.get("retry_after_ms"))
        .and_then(Value::as_u64)
        .map_or(BUSY_RETRY_DELAY, Duration::from_millis)
        .min(MAX_BUSY_RETRY_DELAY)
}

/// App socket for app-served commands (`cmux identify`, `cmux app …`, action verbs).
///
/// Sole owner of the explicit-socket rule (cx-siev): a named socket is the only one tried.
/// Order: `--app-socket`; `--socket` (a daemon is `socket.wrong_kind`, [`connect_command`]);
/// `--session`'s owning app; else `CMUX_SOCKET_PATH` (never replaced) or the bundle.
pub(super) fn command_socket(global: &GlobalArgs) -> Result<AppSocket, Value> {
    if let Some(path) = &global.app_socket {
        return Ok(AppSocket { path: path.clone(), named_by: Some("--app-socket") });
    }
    if let Some(path) = &global.socket {
        return Ok(AppSocket { path: path.clone(), named_by: Some("--socket") });
    }
    let path = socket_path(global).map_err(|message| {
        let code =
            if explicit_daemon_route(global).is_some() { "socket.no_app" } else { "app.not_found" };
        json!({ "code": code, "message": message, "details": {}, "retryable": false })
    })?;
    Ok(AppSocket { path, named_by: None })
}

/// An app control socket and the flag that named it (`None`: discovered).
#[derive(Debug)]
pub(super) struct AppSocket {
    pub path: PathBuf,
    pub named_by: Option<&'static str>,
}

/// App half of daemon commands (focus, tabs, snapshot, MCP). `--socket`/`--session`: only
/// the owning app or `--app-socket` (cx-siev); else env's or bundle's app.
pub(super) fn socket_path(global: &GlobalArgs) -> Result<PathBuf, String> {
    let messages = &crate::localization::catalog().app_control;
    if let Some(path) = &global.app_socket {
        return Ok(path.clone());
    }
    let exe = std::env::current_exe().ok();
    let identity = AppIdentity::detect(|key| std::env::var(key).ok(), exe.as_deref());
    let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
    let Some(flag) = explicit_daemon_route(global) else {
        // No app here (ssh, copied `cmux`): the sole answering NIGHTLY. So too a `cmux` in no
        // bundle whose environment names a NIGHTLY build whose socket is not there.
        let bundled = AppIdentity::from_bundle(exe.as_deref()).is_some();
        return identity
            .map(|identity| {
                let own = identity.control_socket(&home);
                if fallback_socket::stands_in(&identity, bundled, &own) {
                    return fallback_socket::nightly(&home).unwrap_or(own);
                }
                own
            })
            .or_else(|| fallback_socket::nightly(&home))
            .ok_or_else(|| messages.no_app.to_owned());
    };
    let no_app = || messages.explicit_no_app.replace("{flag}", flag);
    let (daemon, _) = super::wire::resolve_socket_with_origin(global)
        .map_err(|error| super::wire::resolve_failure_message(&error))?;
    match identity {
        Some(identity) if app_owns_daemon(&identity, &daemon) => Ok(identity.control_socket(&home)),
        // A `cmux` in no app (a copied binary, ssh in): the channel app whose daemon this is.
        // A `cmux` of one app never takes another app's (per-build isolation S4, cx-is1kf.5).
        None => channel_owner(&daemon).map(|owner| owner.control_socket(&home)).ok_or_else(no_app),
        Some(_) => Err(no_app()),
    }
}

/// The untagged channel apps (release, NIGHTLY, RC, staging): one of them owns a daemon a `cmux`
/// in no app names. A tagged DEV build's daemon is reached with `--app-socket`.
const CHANNEL_BUNDLE_IDS: [&str; 4] = [
    "com.cmuxterm.app",
    "com.cmuxterm.app.nightly",
    "com.cmuxterm.app.rc",
    "com.cmuxterm.app.staging",
];

/// The channel app whose session daemon listens at `daemon`.
fn channel_owner(daemon: &Path) -> Option<AppIdentity> {
    CHANNEL_BUNDLE_IDS
        .into_iter()
        .map(|bundle_id| AppIdentity {
            bundle_id: Some(bundle_id.to_owned()),
            tag: None,
            socket_override: None,
            shipped_tag: None,
        })
        .find(|identity| app_owns_daemon(identity, daemon))
}

/// Daemon named, app not: `--socket`, `--session`, or `CMUX_TUI_SOCKET`/`CMUX_MUX_SOCKET`
/// without `CMUX_SOCKET_PATH`.
fn explicit_daemon_route(global: &GlobalArgs) -> Option<&'static str> {
    if global.socket.is_some() {
        return Some("--socket");
    }
    if global.session.is_some() {
        return Some("--session");
    }
    let set = |key: &str| std::env::var(key).is_ok_and(|value| !value.trim().is_empty());
    if set("CMUX_SOCKET_PATH") {
        return None;
    }
    ["CMUX_TUI_SOCKET", "CMUX_MUX_SOCKET"].into_iter().find(|key| set(key))
}

/// `daemon` is `identity`'s session (macOS).
#[cfg_attr(not(target_os = "macos"), allow(unused_variables))]
pub(super) fn app_owns_daemon(identity: &AppIdentity, daemon: &Path) -> bool {
    #[cfg(target_os = "macos")]
    if let Some(own) = crate::app_identity::app_daemon_socket(identity) {
        let canonical =
            |path: &Path| std::fs::canonicalize(path).unwrap_or_else(|_| path.to_owned());
        // Two spellings of one socket (`/var` is `/private/var` on macOS).
        return own == daemon || canonical(&own) == canonical(daemon);
    }
    false
}

/// No app at `socket`: say so plainly for a Chief (E17).
pub(super) fn connect(socket: &Path) -> Result<UnixStream, String> {
    connect_for_uid(socket, cmux_tui_core::platform::effective_uid())
        .map_err(|error| connect_message(socket, &error))
}

pub(super) fn connect_message(socket: &Path, error: &std::io::Error) -> String {
    let messages = &crate::localization::catalog().app_control;
    let template = if socket_gone(error) { messages.needs_app } else { messages.unreachable };
    template.replace("{path}", &socket.display().to_string()).replace("{error}", &error.to_string())
}

/// Restarting or quit app; permission/uid failures are persistent, not this.
pub(super) fn socket_gone(error: &std::io::Error) -> bool {
    matches!(error.kind(), std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused)
}

/// Uid-checks the peer before writing: a shared-dir socket can't pose
/// as the app.
pub(super) fn connect_for_uid(socket: &Path, expected_uid: u32) -> std::io::Result<UnixStream> {
    let stream = UnixStream::connect(socket)?;
    cmux_tui_core::platform::require_unix_peer_uid(&stream, expected_uid)?;
    Ok(stream)
}

/// Adds the read barrier (`after: "sync"`, one daemon round trip) so the
/// app sees earlier `cmux` daemon writes (plans/cmux-next/state-ownership.md 4).
/// Skipped for [`NO_DAEMON_STATE`] and a `system.identify` with no caller (it reads
/// the daemon's state only to place a caller); a caller's own `after` wins (app_focus.rs).
fn with_read_barrier(method: &str, mut params: Value) -> Value {
    if NO_DAEMON_STATE.contains(&method) {
        return params;
    }
    // Without `caller` the app answers identify from its own identity alone: the
    // barrier there only waited on the daemon's start (signed canary, 2026-12-10:
    // `app identify` killed at 20 s while `app ping` answered).
    if method == "system.identify" && params.get("caller").is_none_or(Value::is_null) {
        return params;
    }
    if let Some(object) = params.as_object_mut() {
        object.entry("after").or_insert_with(|| json!("sync"));
    }
    params
}

/// Methods reading nothing `cmux` writes to the daemon skip the read
/// barrier: liveness probes (a busy daemon must not make a live app look
/// dead), `action.list`/`action.describe` (app registry), `feed.list`
/// (acpmux), `agent.acpmux` (asked before each `cmux agents chat new`;
/// the barrier held new chats for seconds, cmux#59876). On a loaded app
/// (2026-11-02) it hit the 2 s deadline ("timed out: identify (no reply
/// within 2.0 seconds)"); the CLI's retry doubled the wait.
const NO_DAEMON_STATE: [&str; 6] = [
    "system.ping",
    "system.capabilities",
    "action.list",
    "action.describe",
    "feed.list",
    "agent.acpmux",
];

/// Methods that place a tab or report the caller: beside its chat
/// (`beside_caller`), else its session's workspace. `browser.open_link`,
/// `file.open`: agent shims run them terminal-less; without a caller they
/// opened in Home (user, 2026-11-18).
const CALLER_METHODS: [&str; 6] = [
    "action.run",
    "browser.open_link",
    "browser.open_split",
    "file.open",
    "snapshot.get",
    "system.identify",
];

/// Caller from env: agent session (`CMUX_AGENT_SESSION`) and workspace
/// (`CMUX_WORKSPACE_ID`), else the terminal (`CMUX_TUI_TERMINAL_ID`).
pub(super) fn caller_from(env: impl Fn(&str) -> Option<String>) -> Option<Value> {
    let set = |key: &str| env(key).filter(|value| !value.is_empty());
    // A Chief turn (`CMUX_CALLER_HOME_CHAT=1`) has no session the app
    // knows: name Home chat for its tabs.
    let home_chat = set("CMUX_CALLER_HOME_CHAT").as_deref() == Some("1");
    if let Some(session) = set("CMUX_AGENT_SESSION") {
        let mut caller = json!({ "agent_session": session });
        if home_chat {
            caller.set("home_chat", json!(true));
        } else if let Some(workspace) = set("CMUX_WORKSPACE_ID") {
            caller.set("workspace", json!(workspace));
        }
        return Some(caller);
    }
    if home_chat {
        return Some(json!({ "home_chat": true }));
    }
    set("CMUX_TUI_TERMINAL_ID").map(|terminal| json!({ "terminal_id": terminal }))
}

/// Adds a caller to [`CALLER_METHODS`] params lacking one (bool: added), with
/// the agent this process runs under (`caller.agent`, `agent_claim`);
/// `browser.open_split` gets only an agent one. `caller: null` means none
/// (frontend_browser.rs).
fn with_caller(method: &str, mut params: Value) -> (Value, bool) {
    if let Some(object) = params.as_object_mut()
        && object.get("caller").is_some_and(Value::is_null)
    {
        object.remove("caller");
        return (params, false);
    }
    if !takes_caller(method) {
        return (params, false);
    }
    let Some(mut caller) = caller_from(|key| std::env::var(key).ok()) else {
        return (params, false);
    };
    // The agent this process runs under (`CLAUDECODE`, ...): an agent's link, tab or page call
    // stays out of the person's signed-in profiles under `browser.agents.openSignedOut`.
    if let Some(agent) = agent_claim::agent_claim(|key| std::env::var(key).ok()) {
        caller.set("agent", json!(agent));
    }
    if method == "browser.open_split"
        && caller.get("agent_session").is_none()
        && caller.get("agent").is_none()
    {
        return (params, false);
    }
    let mut added = false;
    if let Some(object) = params.as_object_mut()
        && !object.contains_key("caller")
    {
        object.insert("caller".into(), caller);
        added = true;
    }
    (params, added)
}

/// Apps from before `caller` refuse it as an unknown param: resend without
/// it. Newer daemons ignore unknown params; this is for older builds.
fn refused_caller(response: &Result<Value, Value>) -> bool {
    let Err(error) = response else { return false };
    error_code(error) == Some("invalid_params")
        && error.get("message").and_then(Value::as_str).is_some_and(|text| text.contains("caller"))
}

/// `timeout: None` reads until the app answers or closes the connection.
pub(super) fn request(
    stream: &mut UnixStream,
    method: &str,
    params: Value,
    timeout: impl Into<Option<Duration>>,
) -> Result<Result<Value, Value>, String> {
    request_by(stream, method, params, timeout, None)
}

/// [`request`] stopped at `deadline` ([`deadline_passed`]) despite pings,
/// no resend; `None`: no limit.
pub(super) fn request_by(
    stream: &mut UnixStream,
    method: &str,
    params: Value,
    timeout: impl Into<Option<Duration>>,
    deadline: Option<Instant>,
) -> Result<Result<Value, Value>, String> {
    let timeout = timeout.into();
    let (with, added) = with_caller(method, params.clone());
    let mut response =
        exchange_by(stream, method, with_read_barrier(method, with.clone()), timeout, deadline)?;
    // Under load the app's 2 s deadline can pass while healthy: retry a read
    // once, never a mutation.
    if is_retryable_read(method) && timed_out(&response) && !passed(deadline) {
        response = exchange_by(stream, method, with_read_barrier(method, with), timeout, deadline)?;
    }
    if added && refused_caller(&response) && !passed(deadline) {
        return exchange_by(stream, method, with_read_barrier(method, params), timeout, deadline);
    }
    Ok(response)
}

fn passed(deadline: Option<Instant>) -> bool {
    deadline.is_some_and(|deadline| Instant::now() >= deadline)
}

/// Caller's deadline passed: the same `timeout` the app's own deadline gives.
fn deadline_passed(method: &str) -> Value {
    json!({ "code": "timeout", "message": format!("no reply to {method} before the deadline") })
}

/// An app method that only reads state: safe to send again after a timeout.
fn is_retryable_read(method: &str) -> bool {
    method.starts_with("system.")
        || method == "snapshot.get"
        || method == "action.list"
        || method == "action.describe"
        || [".list", ".get", ".describe", ".status"].iter().any(|suffix| method.ends_with(suffix))
}

fn timed_out(response: &Result<Value, Value>) -> bool {
    matches!(response, Err(error) if error_code(error) == Some("timeout"))
}

/// One request with exactly `params` (no read barrier) and its response.
pub(super) fn exchange(
    stream: &mut UnixStream,
    method: &str,
    params: Value,
    timeout: impl Into<Option<Duration>>,
) -> Result<Result<Value, Value>, String> {
    exchange_by(stream, method, params, timeout, None)
}

fn exchange_by(
    stream: &mut UnixStream,
    method: &str,
    params: Value,
    timeout: impl Into<Option<Duration>>,
    deadline: Option<Instant>,
) -> Result<Result<Value, Value>, String> {
    let timeout = timeout.into();
    let line = json!({ "id": 1, "method": method, "params": params });
    send_line(stream, &line)?;
    read_reply(stream, method, timeout, deadline, app_answers_ping)
}

/// Reads one reply line. `timeout` is when to check the app is alive, not a
/// limit: a loaded app (load 300 on 15 cores, #32724) answers late. While it
/// answers pings the read goes on (stderr note); else it fails. Nothing is
/// resent. Past `deadline` the reply is [`deadline_passed`].
fn read_reply(
    stream: &UnixStream,
    method: &str,
    timeout: Option<Duration>,
    deadline: Option<Instant>,
    alive: impl Fn(&UnixStream, Duration) -> bool,
) -> Result<Result<Value, Value>, String> {
    let mut reader = BufReader::new(
        stream.try_clone().map_err(|error| io_message(&error))?.take(MAX_RESPONSE_BYTES),
    );
    // Bytes: a cut read keeps half characters.
    let mut response = Vec::new();
    let started = Instant::now();
    // Not `read_until`: it renews the window per chunk, past the deadline.
    loop {
        // Each socket read waits one window, or less when the deadline is nearer.
        let Some(window) = window_before(timeout, deadline) else {
            return Ok(Err(deadline_passed(method)));
        };
        // macOS EINVAL after peer close: dropped too.
        stream.set_read_timeout(window).map_err(|error| match error.kind() {
            // (A zero window is the other EINVAL, and not a dropped connection.)
            std::io::ErrorKind::InvalidInput if window != Some(Duration::ZERO) => {
                crate::localization::catalog().app_control.closed.to_owned()
            }
            _ => io_message(&error),
        })?;
        let read = match reader.fill_buf() {
            Ok(available) => {
                let newline = available.iter().position(|byte| *byte == b'\n');
                let taken = newline.map_or(available.len(), |at| at.saturating_add(1));
                response.extend(available.iter().take(taken));
                Ok((taken, newline.is_some() || available.is_empty()))
            }
            Err(error) => Err(error),
        };
        match read {
            Ok((taken, done)) => {
                reader.consume(taken);
                if done {
                    break;
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) if is_read_timeout(&error) && passed(deadline) => {
                return Ok(Err(deadline_passed(method)));
            }
            Err(error) => match timeout {
                Some(window) if is_read_timeout(&error) => {
                    // The ping is held to the same deadline as the request.
                    let Some(probe) = window_before(Some(window), deadline).flatten() else {
                        return Ok(Err(deadline_passed(method)));
                    };
                    let answers = alive(stream, probe);
                    if passed(deadline) {
                        return Ok(Err(deadline_passed(method)));
                    }
                    if !answers {
                        return Err(read_error(&error, timeout));
                    }
                    note_busy(method, started.elapsed());
                }
                _ => return Err(read_error(&error, timeout)),
            },
        }
    }
    parse_response(&String::from_utf8_lossy(&response))
}

/// `timeout` cut to the deadline; `None` once past, `Some(None)`: no limit.
fn window_before(timeout: Option<Duration>, deadline: Option<Instant>) -> Option<Option<Duration>> {
    let Some(deadline) = deadline else { return Some(timeout) };
    let left = deadline.saturating_duration_since(Instant::now());
    if left.is_zero() {
        return None;
    }
    Some(Some(timeout.map_or(left, |window| window.min(left))))
}

fn is_read_timeout(error: &std::io::Error) -> bool {
    matches!(error.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut)
}

/// A `ping` on a new connection (`PONG` before any request work): within
/// one window, anything else is no.
fn app_answers_ping(stream: &UnixStream, window: Duration) -> bool {
    let Some(path) =
        stream.peer_addr().ok().and_then(|address| address.as_pathname().map(Path::to_path_buf))
    else {
        return false;
    };
    let Ok(mut probe) = UnixStream::connect(path) else { return false };
    if probe.set_read_timeout(Some(window)).is_err() || probe.write_all(b"ping\n").is_err() {
        return false;
    }
    let mut answer = String::new();
    BufReader::new(probe.take(64)).read_line(&mut answer).is_ok() && answer.trim() == "PONG"
}

/// Busy-app note on stderr, only to a terminal so piped output stays clean.
fn note_busy(method: &str, waited: Duration) {
    use std::io::IsTerminal as _;
    if std::io::stderr().is_terminal() {
        let template = crate::localization::catalog().app_control.app_busy_waiting;
        eprintln!(
            "{}",
            template.replace("{what}", method).replace("{elapsed}", &waited.as_secs().to_string())
        );
    }
}

pub(super) fn send_line(stream: &mut UnixStream, value: &Value) -> Result<(), String> {
    let mut bytes = serde_json::to_vec(value).map_err(|error| error.to_string())?;
    bytes.push(b'\n');
    stream.write_all(&bytes).map_err(|error| io_message(&error))
}

/// An I/O error's text; a dropped connection reads as the app's `closed`
/// ([`is_dropped`]).
fn io_message(error: &std::io::Error) -> String {
    use std::io::ErrorKind::{
        BrokenPipe, ConnectionAborted, ConnectionReset, NotConnected, UnexpectedEof,
    };
    if matches!(
        error.kind(),
        BrokenPipe | ConnectionReset | ConnectionAborted | NotConnected | UnexpectedEof
    ) {
        crate::localization::catalog().app_control.closed.to_owned()
    } else {
        error.to_string()
    }
}

/// A dropped connection, which reconnecting may heal; others fail every
/// time.
pub(super) fn is_dropped(message: &str) -> bool {
    message == crate::localization::catalog().app_control.closed
}

fn read_error(error: &std::io::Error, timeout: Option<Duration>) -> String {
    match (error.kind(), timeout) {
        (std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut, Some(timeout)) => {
            wait::timeout_message(timeout)
        }
        _ => io_message(error),
    }
}

pub(super) fn parse_response(line: &str) -> Result<Result<Value, Value>, String> {
    let messages = &crate::localization::catalog().app_control;
    let line = line.trim();
    if line.is_empty() {
        return Err(messages.closed.to_owned());
    }
    // cmux-only mode: one plain-text line.
    if !line.starts_with('{') {
        return Err(line.to_owned());
    }
    let value: Value =
        serde_json::from_str(line).map_err(|_| messages.invalid_response.to_owned())?;
    match value.get("ok").and_then(Value::as_bool) {
        Some(true) => Ok(Ok(value.get("result").cloned().unwrap_or(Value::Null))),
        Some(false) => Ok(Err(value.get("error").cloned().unwrap_or(Value::Null))),
        None => Err(messages.invalid_response.to_owned()),
    }
}

/// `handles_stable: false`: `acct_…` handles last one launch.
fn warn_unstable_handles(method: &str, value: &Value, output: OutputMode) {
    if method == "accounts.list"
        && output == OutputMode::Human
        && value.get("handles_stable") == Some(&Value::Bool(false))
    {
        eprintln!("{}", crate::localization::catalog().app_control.handles_unstable);
    }
}

pub(super) fn failure(code: &str, message: &str, output: OutputMode, exit_code: i32) -> i32 {
    super::wire::print_local_error(
        &json!({ "code": code, "message": message, "details": {}, "retryable": false }),
        output,
        exit_code,
    )
}

#[cfg(test)]
mod tests;
