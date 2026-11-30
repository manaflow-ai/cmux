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
use page::{SCREENSHOT_TIMEOUT, parse_page, save_screenshot, takes_caller};
pub(super) use run::{
    action_run_params, insert_run_key, request_with_retry, request_with_retry_within,
    safe_to_resend,
};

mod agent_open;
mod batch;
mod call;
mod chat_memory;
mod chat_perf;
mod perf_doctor;
mod classic;
mod events;
mod fallback_socket;
mod group_create;
mod health;
mod join;
mod keybinding;
mod launch_times;
mod live;
mod mac_screen_replay;
mod machine_ports;
mod nightly;
mod open;
mod open_link;
mod page;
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
    // Space aliases keep the intuitive `cmux space …` CLI alongside the
    // app action catalog's historical `space create|delete` names.
    "space",
];

/// Control-plane requests answer within the app's own 2 s deadline. A run
/// that waits for its work may wait for a terminal to start (6 s) or for a
/// network action the app bounds itself (`ActionDescriptor.resultDeadline`,
/// 40 s), so the CLI gives the app longer than that.
pub(super) const READ_TIMEOUT: Duration = Duration::from_secs(5);
/// The app method `cmux app remote-views` reads; the app registers it in every
/// build (RemoteViewTabsControl.releaseMethods, whose test reads this line).
pub(super) const REMOTE_VIEWS_METHOD: &str = "remote_view.state";
/// The app method `cmux app mac-screens` reads; the app registers it in every
/// build (MacScreenPages.releaseMethods, whose test reads this line).
pub(super) const MAC_SCREENS_METHOD: &str = "mac_screen.state";
/// The app method `cmux app hangs` reads: the main thread's stall counts (over 100 and 250 ms),
/// longest stall, busy share and newest stalls by top frame names. The app registers it in every
/// build (AppHangsControl.method, whose test reads this line); it is read-only and clears nothing.
pub(super) const APP_HANGS_METHOD: &str = "app.hangs";
/// The app method `cmux app clicks` reads; the app registers it in every build
/// (ClickTrace.controlMethod, whose test reads this line).
pub(super) const CLICKS_METHOD: &str = "input.clicks";
pub(super) const WAITING_RUN_TIMEOUT: Duration = Duration::from_secs(45);
/// The app methods `cmux app machines` and `cmux app join-line` send; the app
/// registers both in every build (AppControl+Remote.swift). A list read or a
/// mint is one bundled CLI run after the account's token, which the app bounds
/// at 45 s (`AddDeviceCard.automationDeadline`), so the CLI waits a little longer.
pub(super) const MACHINES_METHOD: &str = "machine.list";
pub(super) const JOIN_LINE_METHOD: &str = "device.join_line";
const MACHINE_CALL_TIMEOUT: Duration = Duration::from_secs(50);
/// `errors.list` reads the app's logs first (the app bounds it at 12 s).
const ERRORS_TIMEOUT: Duration = Duration::from_secs(15);
/// A run that waits for a person's answer in the app (an agent's cookie
/// import shows a consent panel, then macOS asks for a password; Invite to
/// Team waits for Send in its dialog; an agent's or script's Share Chat with
/// Guest or Invite People waits for the owner's Make Link or Invite, #30263): the app
/// bounds it at 200 s (`ActionDescriptor.personDeadline`).
pub(super) const PERSON_RUN_TIMEOUT: Duration = Duration::from_secs(210);
/// The CLI names and ids of the actions the app marks `waitsForPerson` (the
/// control socket gives them `personDeadline`). One missing here makes the CLI
/// give up at 45 s on a run the app still finishes: `cloud start-session`
/// waits for a new Cloud machine to come up, and answered
/// `mutation.outcome_unknown` with no chat opened.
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
/// An app that did not get to the request (`busy`, an early `timeout`, a
/// reconnecting daemon; never a refusal the app decided) is asked again after the delay it names
/// (`retry_after_ms`, else this default, doubled each time), until the
/// request's deadline (`run::not_run_deadline`), never a fixed count of tries.
const BUSY_RETRY_DELAY: Duration = Duration::from_millis(100);
const MAX_BUSY_RETRY_DELAY: Duration = Duration::from_secs(1);

/// How `action.run` names its action.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum ActionName {
    /// `cmux action run`: any action id, alias or CLI name.
    Any,
    /// `cmux <noun> <verb>`: only a CLI name the app marks for the CLI; the
    /// app answers `not_found` for anything else and runs nothing.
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
        /// `open -`: the first failed request ends the command, so a refused
        /// URL is never followed by the next one.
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
    /// `browser.page.screenshot`, whose PNG goes to `out` (`-` is stdout,
    /// none is a new file in the temporary directory).
    Screenshot {
        params: Value,
        out: Option<String>,
    },
    /// `browser tab_…@phone <verb>`: a page verb on the tab the iPhone shows
    /// in its own web view, through this Mac's link host (app/phone.rs).
    Phone {
        device: Option<String>,
        then: Box<AppCommand>,
    },
    /// `app renderers`: `renderers.list`, joined into one row per renderer pid (app/renderers.rs).
    Renderers {
        params: Value,
    },
    /// `app renderers profile`: `renderers.profile` on one page (app/renderers.rs).
    RendererProfile {
        params: Value,
    },
    /// `app chat perf`: `agent.chat.perf`, one chat page's frames and record-to-paint times over
    /// `seconds` (app/chat_perf.rs).
    ChatPerf {
        params: Value,
        seconds: u64,
    },
    /// `app perf doctor`: the perf probes, stalls, layout work and per-process CPU and memory over one
    /// window, in one report (app/perf_doctor.rs).
    PerfDoctor(perf_doctor::Command),
    /// `app mac-screen-replay`: `mac_screen.replay`, then `mac_screen.state` until the replay's
    /// pane has presented its frames (app/mac_screen_replay.rs).
    MacScreenReplay(mac_screen_replay::Replay),
    /// `app chat memory`: `agent.chat.memory` pids, read here (app/chat_memory.rs).
    ChatMemory {
        empty: Value,
    },
    /// `app chat perf --page-source`: `agent.chat.perf {"page_source": true}`, how the chat pages
    /// made since launch got their page; no tab, no capture (app/chat_perf.rs).
    ChatPageSource {
        params: Value,
    },
    /// Local settings completion/schema/validation (`app/settings.rs`).
    Settings(settings::Command),
    /// `browser right <verb>` (app/right.rs): `browser.page.right` names the
    /// tab right of the Home chat, then `then` runs on it.
    Right {
        params: Value,
        then: Box<AppCommand>,
    },
    /// `cmux version`: the CLI, the app behind the socket, its updater and
    /// bundled helpers in one report (app/version.rs).
    Version,
    /// `cmux nightly list|install`: another recent nightly build (app/nightly.rs).
    Nightly(nightly::Command),
    /// `cmux live start|stop|status`: edit cmux's web UI while it runs (app/live.rs).
    Live(live::Command),
    Try(try_cmd::Command), // `cmux app try <PR|branch|sha>|undo|status` (app/try_cmd.rs)
    /// `cmux app share`: the build you run as one `cmux app try` line (app/try_cmd/share.rs).
    Share(try_cmd::ShareCommand),
    /// `cmux app publish|versions|rollback|ls`: versioned apps from this machine (app/published.rs).
    Published(cmux_apps::cli::Parsed),
    /// `cmux app launch-times`: the app's recorded launches, read from its file (app/launch_times.rs).
    LaunchTimes(launch_times::Command),
    /// `cmux window record` / `cmux pane record`: a clip from the app's own screenshots (app/record.rs).
    Record(record::Request),
    /// `cmux app health`: chat, model picker and terminal checks (cli/app/health.rs).
    Health(health::Command),
    /// `cmux machine NAME ports`: another machine's listening ports (app/machine_ports.rs).
    MachinePorts(machine_ports::Command),
    /// `cmux app web-pieces check|status`: what each web piece of a web update serves, from the
    /// signed switch file (app/web_pieces.rs).
    WebPieces(web_pieces::Command),
    /// `cmux app web-cas fetch`: a web update by cas/1 Range GETs (app/web_cas.rs).
    WebCas(web_cas::Command),
}

/// Whether `args` (after the global options) is the classic `cmux identify`,
/// which a cmux-tui pane answers from its own session (pane_identify.rs).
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
    // The session host owns history reads and edits (`history.*`), so they
    // work with the app quit; the other `history` words are app actions.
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
        ("app", Some("try")) => AppCommand::Try(try_cmd::parse(rest.get(1..).unwrap_or_default())?),
        ("app", Some(verb @ ("versions" | "use"))) => {
            AppCommand::Nightly(nightly::parse_app(verb, rest.get(1..).unwrap_or_default())?)
        }
        ("app", Some("share")) => {
            AppCommand::Share(try_cmd::parse_share(rest.get(1..).unwrap_or_default())?)
        }
        ("app", _) if published::owns(rest) => {
            AppCommand::Published(published::parse(rest).map_err(UsageError::new)?)
        }
        ("app", Some(verb @ ("versions" | "use"))) => {
            AppCommand::Nightly(nightly::parse_app(verb, rest.get(1..).unwrap_or_default())?)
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
        ("app", Some("perf")) => perf_doctor::parse(rest)?,
        // A recorded screen share played through a Screen Sharing tab with no host peer
        // (`mac_screen.replay`, every build), then its Decode and Present once presented.
        ("app", Some("mac-screen-replay")) => mac_screen_replay::parse(rest)?,
        ("app", Some("chat")) if rest.get(1).is_some_and(|verb| verb == "memory") => {
            chat_memory::parse(rest)?
        }
        // The Cloud desktop tabs (`remote_view.state`, every build): per tab its
        // viewer, whether it is connected and who has control; never a credential
        // or a pixel of the screen.
        ("app", Some("remote-views")) => {
            let options = Options::parse(rest.get(1..).unwrap_or_default(), &["tab"], &[])?;
            let mut params = Map::new();
            if let Some(tab) = options.value("tab") {
                params.insert("tab".into(), json!(tab));
            }
            call(REMOTE_VIEWS_METHOD, Value::Object(params))
        }
        // The Mac Screen tabs (`mac_screen.state`, every build): per device tab its
        // state (requesting, waiting_for_approval, connecting, viewing, failed, ...),
        // the card's error text, whether a picture is up, frame size, time to first
        // frame, fps, round trip and dropped frames; `--tab` takes the tab's id or its
        // page key. Read-only, never a credential or a pixel of the screen.
        ("app", Some("mac-screens")) => {
            let options = Options::parse(rest.get(1..).unwrap_or_default(), &["tab"], &[])?;
            let mut params = Map::new();
            if let Some(tab) = options.value("tab") {
                params.insert("tab".into(), json!(tab));
            }
            call(MAC_SCREENS_METHOD, Value::Object(params))
        }
        // The main thread's stalls (`app.hangs`, every build): counts over 100 and 250 ms,
        // the longest, the main thread's busy share and the newest stalls' top frame names.
        // Read-only; it clears nothing.
        ("app", Some("hangs")) => {
            let options = Options::parse(rest.get(1..).unwrap_or_default(), &["limit"], &[])?;
            let mut params = Map::new();
            if let Some(limit) = options.value("limit") {
                params.insert("limit".into(), json!(parse_limit(limit, "app")?));
            }
            call(APP_HANGS_METHOD, Value::Object(params))
        }
        // Where the person's last presses went (`input.clicks`, every build): per press
        // the window it reached, whether the overlay or a divider catcher took or
        // forwarded it, each page focus grant it led to, and the key window after.
        ("app", Some("clicks")) => {
            let options = Options::parse(rest.get(1..).unwrap_or_default(), &["limit"], &[])?;
            let mut params = Map::new();
            if let Some(limit) = options.value("limit") {
                params.insert("limit".into(), json!(parse_limit(limit, "app clicks")?));
            }
            call(CLICKS_METHOD, Value::Object(params))
        }
        // The Machines section's machines (`machine.list`, every build): this Mac,
        // Cloud, SSH, server and hub-joined machines with their link state. It reads
        // `cmux machine list` once first unless `--no-refresh`.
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
        // Add Device's join line (`device.join_line`, every build): opens the card on
        // its "Any machine" way unless `--no-open`; `--mint` presses Make Line (with
        // `--name`) and waits for the line. The reply carries the line the card holds.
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
            // CLI names contain spaces (for example `cloud exec`), so the
            // shell's natural unquoted spelling remains one action name.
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
        // The app's AI provider accounts, no secrets (`accounts.list`); the
        // other `accounts` verbs are app actions.
        ("accounts", Some("list")) => {
            if rest.len() > 1 {
                return Err(UsageError::new(messages.scope_usage.replace("{scope}", scope)));
            }
            call("accounts.list", json!({}))
        }
        // The Ghostty config keys and keybind actions cmux does not apply
        // (R92 diagnostics): the same report as Settings > Terminal.
        ("ghostty", Some("diagnostics")) => {
            if rest.len() > 1 {
                return Err(UsageError::new(messages.scope_usage.replace("{scope}", scope)));
            }
            call("ghostty.diagnostics", json!({}))
        }
        // The app's error journal: deduplicated warnings, errors, faults and
        // crashes from its log, page consoles, acpmux, the Chief and crash reports.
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
        // `team invite` is Invite to Team's other name (`home invite-to-team`): one action, one dialog.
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

/// An action's `path`, `out`, `cwd` or `fromFolder` argument as the app must read it: a
/// relative path names a folder or file of the caller's working directory, and the app
/// runs elsewhere, so it is made absolute here ([`caller_absolute`]). An absolute path,
/// `~/…`, `-` (stdout: `cmux window screenshot --out -`), or a non-string value is sent
/// unchanged.
fn caller_path(value: Value) -> Value {
    match value.as_str().and_then(caller_absolute) {
        Some(path) => json!(path),
        None => value,
    }
}

/// A relative path of the caller's, joined to this process's working directory (`.` parts
/// dropped); `None` for an absolute path, `~/…`, `-`, the empty text, or no working directory.
/// The one place a CLI path argument of this Mac becomes absolute: [`caller_path`] for app
/// actions, and `cloud start-chat --from-folder` (`cloud_start_chat::local_folder`).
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

/// An action argument's name from its flag: the catalog names arguments in
/// camelCase (`--keep-sessions` is `keepSessions`).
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

/// The text of a `search <text>` read (none for `list`) and the options
/// after it.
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

/// `action.run` for an action id or CLI name: `--target ID`, `--no-wait`
/// (`--wait` is the default), `--interactive`, and `--<argument> VALUE` for
/// each schema argument (`--arg name=value` also works).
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
                // An action with its own `focus` argument (`open-remote`) takes the flag as that argument too,
                // with an optional `true`/`false` after it; the run's own focus follows it.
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
            // `--no-focus` (the CLI's word: `workspace create`, `agent start`, `app open`): the run may not change
            // what the app shows, said in the request (`focus: false`), never sent as an argument the action
            // does not take. An agent's or a probe's `cloud start-session` passes it (cloud_start_chat.rs).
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
        // `--name value`, `--name=value`, or a bare `--name` (true) when no
        // value follows (`cmux app quit --keep-sessions`).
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
            // `--focus=false` for an action with a `focus` argument: the argument, and the run's own focus.
            // Any other value is a usage error, never a silent `true`.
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
            // `--yes` is the CLI's one word for "I confirm" (`device remove
            // --yes`); an action whose argument is `confirm` (`settings set`,
            // `cloud kill-machine`) takes it as `--confirm`.
            "yes" if super::action_hint::action_takes_argument(action, "confirm") => {
                arguments.insert("confirm".into(), value);
            }
            // `--contents-file FILE` (`cloud file-write`): the text read here, so it never sits in
            // this process's argv where `ps` shows it (`cmux migrate` carries files this way).
            "contents-file" if super::action_hint::action_takes_argument(action, "contents") => {
                let path = caller_path(value);
                let path = path.as_str().unwrap_or_default();
                let text = std::fs::read_to_string(path)
                    .map_err(|error| UsageError::new(format!("--contents-file {path}: {error}")))?;
                arguments.insert("contents".into(), json!(text));
            }
            _ => {
                let key = argument_name(&name);
                // A file or folder of the caller's working directory, for an app that runs elsewhere.
                // `fromFolder` (`cloud start-session`) is always a folder of this Mac to copy.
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

/// Whether an action's `cwd` names a folder of the caller's machine. A remote,
/// cloud or agent action's `cwd` is a folder on the machine it runs on
/// (`cmux open-remote HOST --cwd .`, `cmux cloud start-session --cwd src`), so it
/// is sent as typed. `action` is a CLI name (`open-remote`) or an action id
/// (`remote.openRemote`).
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

/// `cmux <noun> move-to-window --new [flags]` is the spelling of
/// `cmux <noun> move-to-new-window [flags]`: the action name and flags to run.
/// `None` for every other command.
pub(super) fn new_window_spelling(name: &str, args: &[String]) -> Option<(String, Vec<String>)> {
    let noun = name.strip_suffix(" move-to-window")?;
    let is_new = |arg: &String| matches!(arg.as_str(), "--new" | "--new=true");
    if !args.iter().any(is_new) {
        return None;
    }
    let rest = args.iter().filter(|arg| !is_new(arg)).cloned().collect();
    Some((format!("{noun} move-to-new-window"), rest))
}

/// `cmux pane record …` (`pane` is not an app scope: its other verbs are app actions or the mux's):
/// the recording, or `None` for any other words.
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

/// Runs `<noun> <verb…> [--flags]` as the app action with that CLI name.
/// `None` when no app answers or the app has no CLI action by that name, so
/// the caller reports its own usage error. One connection, one `action.run`.
pub(super) fn run_cli_action(global: &GlobalArgs, name: &str, args: &[String]) -> Option<i32> {
    let command = run_action(name, args, ActionName::Cli).ok()?;
    if let Some(refusal) = command_refusal(&command) {
        return Some(super::wire::print_operation_error(&refusal, global.output));
    }
    // A named socket that is missing or not an app (a daemon's `--socket`)
    // has no CLI action; the caller reports its own usage error. An action the
    // app's catalog offers says it needs the app, where "unknown action" sent
    // agents hunting for another way (tests/tool-evals r13d: `cmux pane screenshot`
    // headless took GPT 6.1 Sol 25 steps and 550k tokens).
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

/// The line a terminal sees while a run waits for the person's answer in the
/// app (`apps install` shows the App Store's consent card and commits only on
/// its click): without it the command sat silent for up to 200 s and read as a
/// hang (ask-b6bc62ad66). `None` off a terminal (a caller that pipes stderr,
/// like `cmux setup install`, says it itself) or for a run that does not wait
/// for a person.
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
    /// The app ran nothing: no action marked for the CLI has this name
    /// (`scope` is its first word).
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
        AppCommand::Live(command) => {
            let command =
                live::routed(command, global.socket.as_deref(), global.session.as_deref());
            return Ran::Done(live::run(global, &command));
        }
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
        _ => {}
    }
    let mut stream = match connect_command(global) {
        Ok(stream) => stream,
        Err(error) => return Ran::Done(super::wire::print_local_error(&error, global.output, 3)),
    };
    call(global, &mut stream, command)
}

/// The app control connection of an app command ([`command_socket`]). A
/// named socket that is missing or refuses is `socket.unreachable`, and one
/// that does not answer as the cmux app is `socket.wrong_kind`; neither
/// tries another socket.
pub(super) fn connect_command(global: &GlobalArgs) -> Result<UnixStream, Value> {
    connect_command_or_wait(global).map_err(|failure| failure.error)
}

/// A failed [`connect_command`]: the error to print, and whether it may pass by waiting (the app's
/// control server restarting). Told from the connect's own failure, never from another connection.
pub(super) struct ConnectFailure {
    pub error: Value,
    pub may_pass: bool,
}

/// [`connect_command`] that says whether its failure may pass by waiting.
pub(super) fn connect_command_or_wait(global: &GlobalArgs) -> Result<UnixStream, ConnectFailure> {
    let stream = connect_command_or_wait_unchecked(global)?;
    // Warns, once, when the app on the other end is older than this installed CLI.
    if let Ok(socket) = command_socket(global) {
        super::stale_app::warn_if_stale(global, &socket.path);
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
    // `--socket` may name a daemon's socket: the app answers `system.ping`
    // with `pong`, anything else is another kind of socket, and no app
    // request runs there. `--app-socket` names the app socket itself.
    if flag == "--socket" {
        // An app's refusal is an object with a code (a classic app in
        // older password-mode app refuses ping before `auth.login`; a daemon's
        // refusal of the unknown line is a plain string.
        let pong = exchange(&mut stream, "system.ping", json!({}), READ_TIMEOUT);
        let is_app = match &pong {
            Ok(Ok(result)) => result.get("pong") == Some(&Value::Bool(true)),
            Ok(Err(error)) => error.get("code").is_some_and(Value::is_string),
            // A socket that took the connection and then closed it or did not answer is an app between a
            // bind and its first answer (a control server restarting), not another kind of socket.
            Err(message)
                if is_dropped(message) || *message == wait::timeout_message(READ_TIMEOUT) =>
            {
                return Err(ConnectFailure { may_pass: true, error: unreachable(message) });
            }
            // A daemon's refusal of the unknown line is a plain-text line.
            Err(_) => false,
        };
        if !is_app {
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

/// An app action that writes a Chief (cx-ebm.60.9 layer 1): refused for an
/// agent caller like `cmux chief new|edit|delete`, before any connection.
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
        AppCommand::PerfDoctor(command) => {
            return Ran::Done(perf_doctor::run(global, stream, &command));
        }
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
        AppCommand::Version => return Ran::Done(version::run(global)),
        AppCommand::Nightly(command) => return Ran::Done(nightly::run(global, &command)),
        AppCommand::Live(command) => {
            let command =
                live::routed(&command, global.socket.as_deref(), global.session.as_deref());
            return Ran::Done(live::run(global, &command));
        }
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
    // Runs that may create or close something carry a key, so a retry is not a second run.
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
    // An open-ended wait ends on Ctrl-C: the CLI's signal handlers would only
    // set a flag that a blocking read never sees, so give SIGINT, SIGTERM and
    // SIGHUP their default action back (the app's own deadline still ends it).
    #[cfg(unix)]
    if timeout.is_none() && crate::restore_default_termination_signals().is_err() {
        return Ran::Done(130);
    }
    if output_shows_notes(global.output)
        && let Some(note) = settings::waiting_note(method, &params)
    {
        eprintln!("{note}");
    }
    // `tab new-mac-screen` answers with the tab it opened: the Screen Sharing tabs before the run,
    // so the new one is the one that was not there (mac_screen_view).
    let mac_screens_before = super::mac_screen_view::opens_tab(method, &params)
        .then(|| super::mac_screen_view::request_state(stream, None).ok())
        .flatten()
        .map(|state| super::mac_screen_view::keys(&state));
    let response = match wait::request(global, stream, method, &params, timeout)
        .and_then(|response| join_change(global, stream, method, &params, timeout, response))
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
            open_created(global, stream, &params, &value);
            if global.output == OutputMode::Human
                && let Some(line) = super::share_cli::human_line(&params, &value)
                    .or_else(|| super::vm::created_line(&params, &value, global))
            {
                print!("{line}");
                return Ran::Done(0);
            }
            let code = super::wire::print_local_success(&value, global.output);
            // A masked capture says what its grey areas are, so nobody reads one as a blank pane.
            if global.output == OutputMode::Human
                && let Some(note) = page::masked_note(&params, &value)
            {
                println!("{note}");
            }
            Ran::Done(code)
        }
        // `not_found` with no `reason` is the app saying it has no such CLI action; with one, the
        // action ran and its target names nothing, which goes to the caller as an error.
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
            if refused_before_running(&error) {
                report.succeeded();
            } else {
                report.annotate(&mut error, global.output);
            }
            let code = super::wire::print_local_error(&error, global.output, 1);
            report.finish(global.output);
            Ran::Done(code)
        }
    }
}

/// A Cloud machine change that waits for the person's Allow (join.rs): the waiting answer is said
/// at once (a note for a person, the answer itself as a JSON line on stderr for JSON output), then
/// the same run is asked again, each time under a new key (the old one would replay the
/// `pending`), until it ends.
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

/// After a person's `cloud new-machine` (`cmux machine new`) made a machine, the app opens it
/// (`cloud new-terminal-on-machine`): a workspace on the machine is shown, so the window's new-terminal
/// button opens there (Leo, 2026-11-06: "the terminal I open on the top right button works thru
/// that machine"). A JSON or quiet run (a script, an agent) leaves the window as it was, and so
/// does a machine still starting. A failed open is a note: the machine is made either way.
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

/// [`open_created`]'s `cloud new-terminal-on-machine` run: a new machine has no workspace yet,
/// so this opens its first one. Not `cloud open-machine`, which is the app's own (GUI-only, no
/// CLI verb: the CLI's run of it failed with "No CLI command"). `--focus`: a CLI run changes
/// the window only when it asks to (the app's `allowsViewChange`).
fn open_created_command(target: String) -> Result<AppCommand, UsageError> {
    let args = ["--target".to_owned(), target, "--focus".to_owned()];
    run_action("cloud new-terminal-on-machine", &args, ActionName::Cli)
}

/// The machine a person's `cloud new-machine` made, for [`open_created`]; `None` otherwise.
fn created_target(output: OutputMode, params: &Value, value: &Value) -> Option<String> {
    if output != OutputMode::Human || params.get("action")?.as_str()? != "cloud new-machine" {
        return None;
    }
    // `--no-focus`: the run asked to leave the app's view alone, so nothing opens after it either.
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

/// Whether a `not_found` is an action's missing target (it gives a `reason`), not a missing action.
fn names_a_target(error: &Value) -> bool {
    error.get("data").and_then(|data| data.get("reason")).is_some()
}

/// A refusal the CLI asks again for instead of showing it: the app did not get to the request
/// and the cause passes. A `busy` or a `timeout` before the work started (`not_run`) is one. An
/// `unavailable` is one only when the app says so in `data.state: "not_run"`: the read barrier on
/// a daemon connection that was reconnecting (#32724). Every other `unavailable` is a refusal the
/// app decided (`state: "rejected"`, or no state from an app before it said one: a pane that
/// cannot split, a person-only action, a window that is not ready). The same request gets the
/// same answer, so it is reported at once, never held to the request's deadline
/// (`cmux action run splitDown` on the agent chat took 45 s to say why); its text says when a
/// new request can pass. One that may have started (`in_progress`) is reported too.
fn retry_before_running(error: &Value) -> bool {
    match error_code(error) {
        Some("busy" | "timeout") => refused_before_running(error),
        Some("unavailable") => {
            error.pointer("/data/state").and_then(Value::as_str) == Some("not_run")
        }
        _ => false,
    }
}

/// The app says nothing ran (`data.not_run`): it refused before the
/// handler ran or before any of its work started, or a `busy` or `timeout`
/// came before the start. No change may still apply and there is no key to
/// retry. A refusal from the action's work (`unavailable` after a group was
/// made, a send still resending) carries no mark and keeps the retry note.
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

/// The app control socket of a command the app serves (`cmux identify`,
/// `cmux app …`, `cmux window list`, action verbs).
///
/// This is the one owner of the explicit-socket rule for the app (cx-siev):
/// a socket the caller names is the only socket tried, never a default
/// path and never the app the inherited environment names. `--app-socket`
/// names the app socket. Else `--socket` is the target, as in the classic
/// CLI, where it names the app socket; a daemon there is
/// `socket.wrong_kind` ([`connect_command`]). Else `--session` reaches only the
/// app that owns that session. With no explicit route, the app the
/// environment (`CMUX_SOCKET_PATH`, which is itself never replaced) or the
/// bundle names.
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

/// The app half of a daemon command (focus follow, a browser tab the app
/// renders, the agent snapshot, MCP app tools). With an explicit daemon
/// route (`--socket`, `--session`) only the app that owns that daemon is
/// reached, or `--app-socket` (cx-siev): never the app that the inherited
/// environment names for some other session. With no explicit route, the
/// app the environment or the bundle names.
pub(super) fn socket_path(global: &GlobalArgs) -> Result<PathBuf, String> {
    let messages = &crate::localization::catalog().app_control;
    if let Some(path) = &global.app_socket {
        return Ok(path.clone());
    }
    let exe = std::env::current_exe().ok();
    let identity = AppIdentity::detect(|key| std::env::var(key).ok(), exe.as_deref());
    let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
    let Some(flag) = explicit_daemon_route(global) else {
        // No app around this CLI and none in its environment (an ssh shell, a `cmux` copied onto
        // `PATH`): the one cmux NIGHTLY that answers, when exactly one does.
        return identity
            .map(|identity| identity.control_socket(&home))
            .or_else(|| fallback_socket::nightly(&home))
            .ok_or_else(|| messages.no_app.to_owned());
    };
    let no_app = || messages.explicit_no_app.replace("{flag}", flag);
    let (daemon, _) = super::wire::resolve_socket_with_origin(global)
        .map_err(|error| super::wire::resolve_failure_message(&error))?;
    match identity {
        Some(identity) if app_owns_daemon(&identity, &daemon) => Ok(identity.control_socket(&home)),
        _ => Err(no_app()),
    }
}

/// The route that names a daemon explicitly while nothing names the app:
/// `--socket`, `--session`, or `CMUX_TUI_SOCKET`/`CMUX_MUX_SOCKET` without
/// `CMUX_SOCKET_PATH` (an app terminal sets both, so its app stays named).
/// `None`: the app the environment or the bundle names may serve.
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

/// Whether `daemon` is the own session socket of the app `identity` names
/// (`DaemonLauncher`'s session, macOS only).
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

/// No app listens at `socket` (no file, or a stale one): the command needs
/// the app, which a Chief without the app must hear plainly (E17).
pub(super) fn connect(socket: &Path) -> Result<UnixStream, String> {
    connect_for_uid(socket, cmux_tui_core::platform::effective_uid())
        .map_err(|error| connect_message(socket, &error))
}

fn connect_message(socket: &Path, error: &std::io::Error) -> String {
    let messages = &crate::localization::catalog().app_control;
    let template = if socket_gone(error) { messages.needs_app } else { messages.unreachable };
    template.replace("{path}", &socket.display().to_string()).replace("{error}", &error.to_string())
}

/// Nothing at the socket's path, or nothing listening there: an app restarting its control server, or
/// one that quit. A permission or peer-uid failure is not this: it fails the same way every time.
fn socket_gone(error: &std::io::Error) -> bool {
    matches!(error.kind(), std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused)
}

/// Connects to one app socket. The peer-uid check is on this connection,
/// before any request bytes are written, so a shared-directory socket cannot
/// impersonate the user's app.
fn connect_for_uid(socket: &Path, expected_uid: u32) -> std::io::Result<UnixStream> {
    let stream = UnixStream::connect(socket)?;
    cmux_tui_core::platform::require_unix_peer_uid(&stream, expected_uid)?;
    Ok(stream)
}

/// One request and its response. The outer error is transport; the inner
/// one is the app's `{"ok":false,"error":…}`.
/// Every app request first lets the app catch up with the daemon
/// (`after: "sync"`, one daemon round trip), so it sees what an earlier
/// `cmux` call wrote to the daemon (plans/cmux-next/state-ownership.md 4).
/// [`NO_DAEMON_STATE`] skips it. A caller that passes its own
/// `after` keeps it (the `focused` overlay reads the window with `after: 0`,
/// app_focus.rs).
fn with_read_barrier(method: &str, mut params: Value) -> Value {
    if NO_DAEMON_STATE.contains(&method) {
        return params;
    }
    if let Some(object) = params.as_object_mut() {
        object.entry("after").or_insert_with(|| json!("sync"));
    }
    params
}

/// The app methods that read nothing a `cmux` call writes to the daemon, so
/// they skip the read barrier: the liveness probes (a busy daemon must not
/// make a live app look dead), the action catalog (`action.list`,
/// `action.describe`, built from the app's own registry), and the agent
/// dialogs (`feed.list`, read from acpmux). The barrier is a round trip on
/// the app's daemon connection and then a wait for the main actor to publish,
/// inside the app's 2 s deadline; on a loaded app (2026-11-02, a Cloud
/// `start-session` waiting on the person) it timed out `action describe` and
/// `agents dialog list` ("timed out: identify (no reply within 2.0
/// seconds)"), and the CLI's one retry doubled the wait. `agent.acpmux` names
/// the app's acpmux socket from its bundle and environment: `cmux agents chat
/// new` asks it before every start, and on a loaded Mac its barrier held a new
/// chat for seconds before acpmux was asked to create it (cmux#59876).
const NO_DAEMON_STATE: [&str; 6] = [
    "system.ping",
    "system.capabilities",
    "action.list",
    "action.describe",
    "feed.list",
    "agent.acpmux",
];

/// The app methods that place a new tab or report where the caller is: the
/// app opens an agent's tabs in the column right of its chat
/// (`beside_caller`), or in its session's workspace when no tab shows the
/// chat, and marks the caller in `snapshot.get` and `system.identify`.
/// `browser.open_link` and `file.open` are ones: the `BROWSER` and `open`
/// shims of an agent's shell and its `cmux open FILE` run them with no
/// terminal, and with no caller they opened in the focused pane, Home
/// (user, 2026-11-18).
const CALLER_METHODS: [&str; 6] = [
    "action.run",
    "browser.open_link",
    "browser.open_split",
    "file.open",
    "snapshot.get",
    "system.identify",
];

/// Who calls, from the environment: the acpmux agent session
/// (`CMUX_AGENT_SESSION`, set by acpmux for the agent and its cmux MCP
/// server) with the workspace it runs in (`CMUX_WORKSPACE_ID`, where the app
/// places it when no tab shows its chat), else the caller's own terminal
/// (`CMUX_TUI_TERMINAL_ID`).
pub(super) fn caller_from(env: impl Fn(&str) -> Option<String>) -> Option<Value> {
    let set = |key: &str| env(key).filter(|value| !value.is_empty());
    // A Chief turn (`CMUX_CALLER_HOME_CHAT=1`, set by the Chief host): the
    // app does not know a turn's agent session, so it also names the Home
    // chat, where the app places the turn's tabs when the session is unknown.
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

/// `params` with the caller added for a [`CALLER_METHODS`] method that names
/// none, and whether it was added. `browser.open_split` names a terminal with
/// its own `terminal_id`, so it gets only an agent caller. A `caller: null`
/// means no caller (a request for another session than the caller's,
/// frontend_browser.rs): it is removed and none is added.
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
    let Some(caller) = caller_from(|key| std::env::var(key).ok()) else { return (params, false) };
    if method == "browser.open_split" && caller.get("agent_session").is_none() {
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

/// An app from before `caller` refuses it as an unknown param (its
/// `browser.open_split` takes no unknown params): the request is sent again
/// without it, so a newer CLI still opens the tab there. (Newer daemons ignore an unknown
/// param instead of refusing it; this fallback stays for the older builds that refuse.)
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

/// [`request`] that gives up at `deadline`, however long the app keeps answering its liveness
/// ping: past it the answer is a `timeout` refusal ([`deadline_passed`]) and nothing is resent.
/// `None` waits as long as the app lives.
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
    // On a loaded machine the app's 2 s request deadline (mostly its daemon
    // read barrier) can pass while both are healthy. A read changes nothing,
    // so it is asked once more; a mutation is never resent.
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

/// The answer to a request whose caller's deadline passed before the app replied: the same
/// `timeout` refusal the app gives when its own request deadline passes.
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

/// Reads one reply line. `timeout` is how long to wait before asking whether the app is still
/// there, not how long it may take: a loaded app (load 300 on 15 cores, #32724) answers late,
/// and failing the request then shows the caller a timeout for an app that was only busy. While
/// `alive` says the app answers, the read goes on, with a note on stderr for a person; an app
/// that does not answer ends it as before. The same request keeps waiting: nothing is resent.
/// A `deadline` ends the wait however the app answers pings: past it the reply is the
/// [`deadline_passed`] refusal.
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
    // Bytes, not a String: a read cut by the timeout keeps what it read, even half a character.
    let mut response = Vec::new();
    let started = Instant::now();
    // Socket reads one at a time, not `read_until`: that keeps reading while bytes trickle in,
    // each read with a fresh window, so a reply sent in chunks could run past the deadline.
    loop {
        // Each socket read waits one window, or less when the deadline is nearer.
        let Some(window) = window_before(timeout, deadline) else {
            return Ok(Err(deadline_passed(method)));
        };
        // macOS refuses a socket option (EINVAL) once the peer closed: that is a dropped connection too.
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

/// How long the next wait may take: `timeout`, cut to what is left before `deadline`. `None` once
/// the deadline has passed; `Some(None)` waits without a limit.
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

/// Whether the app at the other end of `stream` still answers: a plain `ping` on a new
/// connection, which the app answers before any request work (`PONG`, no main actor, no daemon).
/// It gets one read window; no answer, a refused connection or another answer is no.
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

/// A note for a person that the app is busy and the request still waits (stderr, only when it
/// is a terminal, so piped and JSON output never mix it in).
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

/// An I/O failure's text. A connection the app dropped (a restart of its control server, a close under load)
/// reads as the app's `closed` message: the one transport failure a new connection may heal ([`is_dropped`]).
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

/// Whether a transport failure is a dropped connection, which a new connection may heal. Any other one
/// (an answer this cmux cannot read, a socket that is not the app's) fails the same way every time.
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
    // A socket in cmux-only mode answers a process it did not start with
    // one plain-text line.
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

/// `accounts.list` with `handles_stable: false`: the Keychain salt failed,
/// so the `acct_…` handles last only for this app launch.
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

/// `--key value` / `--key=value` options (repeatable) and boolean flags.
struct Options {
    values: Vec<(String, String)>,
    flags: Vec<String>,
}

impl Options {
    fn parse(args: &[String], valued: &[&str], flags: &[&str]) -> Result<Self, UsageError> {
        let messages = &crate::localization::catalog().app_control;
        let mut options = Options { values: Vec::new(), flags: Vec::new() };
        let mut index = 0;
        while index < args.len() {
            let arg = args[index].as_str();
            let Some(name) = arg.strip_prefix("--") else {
                return Err(UsageError::new(messages.unexpected_argument.replace("{value}", arg)));
            };
            if let Some((name, value)) = name.split_once('=')
                && valued.contains(&name)
            {
                options.values.push((name.into(), value.into()));
            } else if valued.contains(&name) {
                let value = args.get(index + 1).ok_or_else(|| {
                    UsageError::new(messages.missing_value.replace("{flag}", arg))
                })?;
                options.values.push((name.into(), value.clone()));
                index += 1;
            } else if flags.contains(&name) {
                options.flags.push(name.into());
            } else {
                return Err(UsageError::new(messages.unexpected_argument.replace("{value}", arg)));
            }
            index += 1;
        }
        Ok(options)
    }

    fn value(&self, key: &str) -> Option<&str> {
        self.values.iter().rev().find(|(name, _)| name == key).map(|(_, value)| value.as_str())
    }

    fn values(&self, key: &str) -> Vec<&str> {
        self.values
            .iter()
            .filter(|(name, _)| name == key)
            .map(|(_, value)| value.as_str())
            .collect()
    }

    fn flag(&self, key: &str) -> bool {
        self.flags.iter().any(|flag| flag == key)
    }
}

#[cfg(test)]
mod tests;
