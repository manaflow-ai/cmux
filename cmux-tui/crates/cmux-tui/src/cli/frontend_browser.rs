//! `tab create browser` and `browser open` in a session a cmux app owns.
//!
//! The cmux app draws only the browser tabs it renders itself (frontend
//! browser tabs, with an engine and a profile). A `tab.create_browser` sent
//! straight to the daemon makes a daemon-rendered tab, which the app shows as
//! a blank pane. So when an app owns the session, the CLI runs the app's own
//! `openBrowser` action (the path the palette, keyboard and tab strip use):
//! the app resolves the engine (`browser.defaultEngine`) and the profile.
//!
//! Where the tab goes (plans/cmux-next/state-ownership.md, section 3):
//! 1. the pane the command names (`--workspace`, `--screen`, `--pane`);
//! 2. else the pane of the caller's own terminal (`CMUX_TUI_TERMINAL_ID`);
//! 3. else the focused pane of the app's front window (no target: the app
//!    resolves it). The daemon's shared active pane is only the default for
//!    a CLI with no app, which keeps the old daemon path;
//! 4. else, when the front window shows a page (Home, History: no pane, so
//!    the app refuses a run with no target), the daemon's default pane, the
//!    target before 772c55184089. The app still opens the tab, and then its
//!    window shows it (`tab.focus`), or the person would see nothing.
//!
//! An app refusal of a run it never started (`unavailable`, `not_run`) is
//! final: the CLI prints it and no retry note, as nothing may still apply.
//!
//! The app's `openBrowser` takes a tab target, so a named pane is given by
//! one of its tabs (the daemon resolves the selectors). A workspace or
//! screen with no pane named is only that place's shown pane: the run says
//! so (`beside_chat`), and the app opens the tab in the column right of an
//! agent chat that pane holds, never among the chat's own tabs (Lawrence
//! 2026-11-19: "agent chat that is on left, will open stuff to the right").
//! A named pane gets the tab. The reply is the
//! daemon's created path of the new tab, the same shape `tab.create_browser`
//! answers.

use std::io::BufReader;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};

use cmux_tui_core::platform::transport;
use cmux_tui_core::resource::{PROTOCOL, ResourceOperation};
use serde_json::{Map, Value, json};

use super::GlobalArgs;
use super::app::{ActionName, action_run_params, insert_run_key, request_with_retry};
use super::command::{RequestPlan, WireOperation};
use super::resolve::{Failure, read, read_response, response_failure, send_request};

type Reader = BufReader<Box<dyn transport::Stream>>;

/// The parent selectors a browser creation may name.
const PARENTS: [&str; 3] = ["workspace", "screen", "pane"];

/// Whether `plan` creates a browser tab the app should render: one on this
/// machine (another machine's tab is that machine's daemon's to place).
fn applies(plan: &RequestPlan) -> bool {
    let this_machine =
        plan.params.get("machine").is_none_or(|machine| machine.as_str() == Some("current"));
    matches!(plan.operation, WireOperation::Typed(ResourceOperation::TabCreateBrowser))
        && plan.params.get("frontend_browser_id").is_none()
        && this_machine
}

/// The app's control socket, connected, when an app owns the session at
/// `daemon_socket` and answers there. `--app-socket` names that app
/// explicitly; otherwise the app this `cmux` belongs to owns the session
/// when the daemon socket is that app's own daemon socket.
pub(super) fn owning_app(global: &GlobalArgs, daemon_socket: &Path) -> Option<UnixStream> {
    super::app::connect(&owning_app_socket(global, daemon_socket)?).ok()
}

/// The control socket path of [`owning_app`], unconnected.
pub(super) fn owning_app_socket(global: &GlobalArgs, daemon_socket: &Path) -> Option<PathBuf> {
    if global.app_socket.is_none() && !app_daemon_is(daemon_socket) {
        return None;
    }
    super::app::socket_path(global).ok()
}

/// Whether `daemon_socket` is the own daemon of the app this `cmux`
/// belongs to (app.rs `app_owns_daemon`).
pub(super) fn app_daemon_is(daemon_socket: &Path) -> bool {
    let exe = std::env::current_exe().ok();
    crate::app_identity::AppIdentity::detect(|key| std::env::var(key).ok(), exe.as_deref())
        .is_some_and(|identity| super::app::app_owns_daemon(&identity, daemon_socket))
}

/// Runs a browser creation through the app when `plan` is one and an app
/// owns the session: `Some(exit code)`, or `None` for the daemon path.
/// `caller_route` says the request addresses the caller's own session, so
/// its terminal (`CMUX_TUI_TERMINAL_ID`) names the pane.
pub(super) fn run_in_app(
    global: &GlobalArgs,
    plan: &RequestPlan,
    request: &Value,
    reader: &mut Reader,
    daemon_socket: &Path,
    caller_route: bool,
    key_report: &super::wire::KeyReport,
) -> Option<i32> {
    if !applies(plan) {
        return None;
    }
    let mut app = owning_app(global, daemon_socket)?;
    let key = request.get("idempotency_key").and_then(Value::as_str);
    let _ = reader.get_mut().set_read_timeout(super::wire::response_read_timeout(plan, true));
    Some(match open(reader, &mut app, plan, caller_route, key) {
        Ok(result) => {
            key_report.succeeded();
            super::wire::print_result(global, plan, result)
        }
        Err(failure) => {
            if never_ran(&failure) {
                key_report.succeeded();
            }
            let code = failure.report(global.output);
            key_report.finish(global.output);
            code
        }
    })
}

/// The caller's own terminal when the request addresses the caller's
/// session. An agent session (`CMUX_AGENT_SESSION`) names no terminal: the
/// app places its tab beside the agent's chat (`caller` in `action.run`).
fn caller_terminal(caller_route: bool) -> Option<String> {
    let env = |key: &str| std::env::var(key).ok().filter(|value| !value.is_empty());
    if !caller_route || env("CMUX_AGENT_SESSION").is_some() {
        return None;
    }
    env("CMUX_TUI_TERMINAL_ID")
}

/// The `caller` of the app run for a request that names another session
/// than the caller's own (cx-91xd): only an agent session, which the app
/// finds by its own topology. The caller's terminal belongs to the caller's
/// session, so it is never named there; `null` sends no caller at all
/// (`app::with_caller`).
fn other_session_caller() -> Value {
    super::app::caller_from(|key| std::env::var(key).ok())
        .filter(|caller| caller.get("agent_session").is_some())
        .unwrap_or(Value::Null)
}

/// [`run_in_app`] for a caller that reports results itself (`cmux mcp
/// serve`): `Some` with the created path, or the failure, when an app owns
/// the session; `None` for the daemon path. Without this an MCP
/// `tab_create_browser` made a daemon-rendered tab the app shows blank.
pub(super) fn open_in_app(
    global: &GlobalArgs,
    plan: &RequestPlan,
    reader: &mut Reader,
    daemon_socket: &Path,
    key: Option<&str>,
) -> Option<Result<Value, Failure>> {
    if !applies(plan) {
        return None;
    }
    let mut app = owning_app(global, daemon_socket)?;
    // The caller's session: no session named, by the server's options or
    // by the call (a named session is in `global.session` or the plan).
    let named = plan.params.get("session").and_then(Value::as_str);
    let caller_route = super::wire::routes_to_caller_session(global)
        && named.is_none_or(|session| session == "current");
    let _ = reader.get_mut().set_read_timeout(super::wire::response_read_timeout(plan, true));
    Some(open(reader, &mut app, plan, caller_route, key))
}

/// Opens the browser tab through the app and returns the daemon's created
/// path for it. `caller_route` says the request addresses the caller's own
/// session (its terminal names the pane, and the run names the caller);
/// `key` is the request's idempotency key, reused for the app run.
pub(super) fn open(
    reader: &mut Reader,
    app: &mut UnixStream,
    plan: &RequestPlan,
    caller_route: bool,
    key: Option<&str>,
) -> Result<Value, Failure> {
    let params = plan
        .params
        .as_object()
        .ok_or_else(|| Failure::Transport("cmux: request params are not an object".into()))?;
    let route = route(params);
    let url = params.get("url").and_then(Value::as_str).unwrap_or_default();
    // `--engine` (`webkit` or `cef`); absent: the app's `browser.defaultEngine`.
    let engine = params.get("engine").and_then(Value::as_str);
    let caller_terminal = caller_terminal(caller_route);
    let target = target_tab(reader, &route, params, caller_terminal.as_deref())?;
    let beside_chat = names_no_pane(&route, params);
    let caller = (!caller_route).then(other_session_caller);
    let key = match key {
        Some(key) => key.to_owned(),
        None => super::command::random_prefixed("mutation")
            .map_err(|error| app_failure("app.transport", error.to_string()))?,
    };
    let opened = run_open(app, url, engine, target.as_deref(), beside_chat, caller.as_ref(), &key);
    let (reply, tab, on_default_pane) = match opened {
        // The window shows a page: no focused pane to open in.
        Err(failure) if target.is_none() && opens_on_default_pane(&failure) => {
            // No default pane either: the app's refusal says why.
            let Ok(default) = read(reader, ResourceOperation::TabGet, default_pane_tab(&route))
                .and_then(|tab| string_field(&tab, "id", "tab"))
            else {
                return Err(failure);
            };
            let default_key = format!("{key}.default");
            let (reply, tab) =
                run_open(app, url, engine, Some(&default), false, caller.as_ref(), &default_key)?;
            (reply, tab, true)
        }
        opened => {
            let (reply, tab) = opened?;
            (reply, tab, false)
        }
    };
    if let Some(name) = params.get("name").and_then(Value::as_str) {
        let mut rename = route.clone();
        rename.insert("tab".into(), json!(tab));
        rename.insert("name".into(), json!(name));
        mutate(reader, ResourceOperation::TabRename, rename, &format!("{key}.name"))?;
    }
    let path = created_path(reader, &route, &tab)?;
    let replayed = reply.get("replayed").and_then(Value::as_bool).unwrap_or(false);
    // A replay groups nothing: the first run did, and the person may have ungrouped it since.
    if !replayed && let Some(name) = super::wire::agent_name() {
        agent_group(reader, &route, &path, &name, &agent_group_key(&key));
    }
    if on_default_pane {
        reveal(app, &tab, &path);
    }
    Ok(json!({"value": path, "replayed": replayed}))
}

/// The colours an agent's tab group takes: the nine but grey, which reads as none.
const AGENT_GROUP_COLORS: [&str; 8] =
    ["blue", "red", "yellow", "green", "pink", "purple", "cyan", "orange"];
/// The longest agent group name kept: a tab strip chip, not a sentence.
const AGENT_GROUP_NAME_CHARS: usize = 48;

/// What an agent's new tab does about the tab groups of its pane.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum AgentGroup {
    /// It is in a group already (opened right after a grouped tab, it joined that group).
    Stays,
    /// It joins the agent's group of that pane.
    Joins(String),
    /// The pane has no group of that agent: the tab starts one.
    Starts,
}

/// [`AgentGroup`] for `tab` from its pane's `tab_group.list` answer and the agent's group `name`.
pub(super) fn agent_group_plan(groups: &Value, tab: &str, name: &str) -> AgentGroup {
    let groups = groups.get("value").filter(|value| value.is_array()).unwrap_or(groups);
    let groups = groups.as_array().map(Vec::as_slice).unwrap_or_default();
    let holds = |group: &Value| {
        group["tab_ids"].as_array().is_some_and(|tabs| tabs.iter().any(|id| id == tab))
    };
    if groups.iter().any(holds) {
        return AgentGroup::Stays;
    }
    groups
        .iter()
        .find(|group| group["name"].as_str() == Some(name))
        .and_then(|group| group["id"].as_str())
        .map_or(AgentGroup::Starts, |id| AgentGroup::Joins(id.to_owned()))
}

/// The tab group name of an agent named `name`: its first line with text, at most
/// [`AGENT_GROUP_NAME_CHARS`] characters; a longer name ends in a short hash of the whole, so
/// two agents sharing a long prefix keep two groups. None when nothing is left.
pub(super) fn agent_group_name(name: &str) -> Option<String> {
    let line = name
        .lines()
        .map(|line| line.chars().filter(|c| !c.is_control()).collect::<String>())
        .map(|line| line.trim().to_owned())
        .find(|line| !line.is_empty())?;
    if line.chars().count() <= AGENT_GROUP_NAME_CHARS {
        return Some(line);
    }
    let head: String = line.chars().take(AGENT_GROUP_NAME_CHARS - 6).collect();
    Some(format!("{}~{:05x}", head.trim_end(), fnv1a(&line) & 0xf_ffff))
}

/// FNV-1a: stable across builds and machines, unlike the std hasher.
fn fnv1a(text: &str) -> u64 {
    text.bytes().fold(0xcbf2_9ce4_8422_2325_u64, |hash, byte| {
        (hash ^ u64::from(byte)).wrapping_mul(0x100_0000_01b3)
    })
}

/// The idempotency key of the grouping step of the open keyed `key`: deterministic, so a retry
/// of the open retries the same step, and short whatever the length of `key` (the daemon takes
/// keys of at most 128 bytes).
pub(super) fn agent_group_key(key: &str) -> String {
    format!("agent-group-{:016x}", fnv1a(key))
}

/// The colour of agent `name`'s group: the same agent gets the same colour in every pane.
pub(super) fn agent_group_color(name: &str) -> &'static str {
    let index = (fnv1a(name) % AGENT_GROUP_COLORS.len() as u64) as usize;
    AGENT_GROUP_COLORS.get(index).copied().unwrap_or(AGENT_GROUP_COLORS[0])
}

/// Puts the browser tab an agent opened (`path`, `tab.create_browser`'s created path) in that
/// agent's tab group of its pane, named after the agent and coloured, so the person sees which
/// tabs an agent drives (Leo, 2026-12-12: "idk why you, when operating it, didnt create a tab
/// group and just have that demarcated as whatever name and a colour. cmux should be able to
/// just do taht automatically"). The first tab starts the group; later ones join it. Best
/// effort: the tab is open either way, so a refusal prints one line and the open succeeds. The
/// daemon keys groups by id, not name, so the read and the create run under
/// [`with_agent_group_lock`]: two opens at the same instant would otherwise both read no group
/// and start two.
fn agent_group(
    reader: &mut Reader,
    route: &Map<String, Value>,
    path: &Value,
    agent: &str,
    key: &str,
) {
    let (Some(tab), Some(pane), Some(name)) =
        (path["tab_id"].as_str(), path["pane_id"].as_str(), agent_group_name(agent))
    else {
        return;
    };
    let mut list = route.clone();
    list.insert("pane_id".into(), json!(pane));
    let lock_dir = cmux_tui_core::platform::fallback_runtime_dir();
    let _held = with_agent_group_lock(&lock_dir, AGENT_GROUP_LOCK_WAIT);
    let grouped = read(reader, ResourceOperation::TabGroupList, list).and_then(|groups| {
        let mut params = route.clone();
        params.insert("tabs".into(), json!([tab]));
        match agent_group_plan(&groups, tab, &name) {
            AgentGroup::Stays => return Ok(()),
            AgentGroup::Joins(group) => {
                params.insert("tab_group".into(), json!(group));
                mutate(reader, ResourceOperation::TabGroupAddTabs, params, key)
            }
            AgentGroup::Starts => {
                params.insert("name".into(), json!(name));
                params.insert("color".into(), json!(agent_group_color(&name)));
                mutate(reader, ResourceOperation::TabGroupCreate, params, key)
            }
        }
        .map(drop)
    });
    if let Err(failure) = grouped {
        let reason = match &failure {
            Failure::Resource(error) => error["message"].as_str().unwrap_or("refused").to_owned(),
            Failure::Transport(message) => message.clone(),
            _ => "refused".to_owned(),
        };
        eprintln!("cmux: tab {tab} opened, but not in the {name} tab group: {reason}");
    }
}

/// How long an open waits for another open's grouping step: a list and a create, milliseconds.
// timeout: a bound on waiting for another open's grouping step, not a request; past it grouping goes on unlocked.
const AGENT_GROUP_LOCK_WAIT: std::time::Duration = std::time::Duration::from_secs(3);

/// Takes the user's agent-tab-group lock (`agent-groups.lock` in `dir`, one file whatever the
/// agent or pane, so nothing accumulates), waiting at most `wait`; held until the returned file
/// drops. `None` when it cannot be had in time: grouping goes on unlocked, since a duplicate group
/// is better than an open that hangs.
pub(super) fn with_agent_group_lock(
    dir: &Path,
    wait: std::time::Duration,
) -> Option<std::fs::File> {
    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
    let _ = std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir);
    let file = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .mode(0o600)
        .open(dir.join("agent-groups.lock"))
        .ok()?;
    let deadline = std::time::Instant::now() + wait;
    loop {
        match file.try_lock() {
            Ok(()) => return Some(file),
            Err(std::fs::TryLockError::WouldBlock) if std::time::Instant::now() < deadline => {
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            Err(_) => return None,
        }
    }
}

/// Makes the app's window show `tab` (opened on the daemon's default pane,
/// which the window does not show). Best effort: the tab exists either way,
/// so a failure prints one line and the command still succeeds.
fn reveal(app: &mut UnixStream, tab: &str, path: &Value) {
    let focus = super::app_focus::AppFocus::Tab;
    let Err(error) = super::app_focus::focus_in_app(app, &focus, tab) else { return };
    let workspace = path.get("workspace_id").and_then(Value::as_str).unwrap_or("its workspace");
    eprintln!("{}", reveal_failure(workspace, &error));
}

/// The line a failed reveal prints.
pub(super) fn reveal_failure(workspace: &str, error: &Value) -> String {
    let reason = ["message", "code"]
        .iter()
        .find_map(|key| error.get(*key).and_then(Value::as_str))
        .unwrap_or("unknown error");
    format!("cmux: tab opened in {workspace}, but the window could not show it: {reason}")
}

/// Runs `openBrowser` for `url` (in `engine`, else the app's default) on
/// `target` with idempotency key `key`:
/// the app's reply and the tab it created. `beside_chat`: `target` is the
/// shown pane of a workspace or screen the command named, not a pane it
/// named ([`names_no_pane`]). `caller` replaces the caller the
/// environment names (`app::with_caller`); `None` keeps that one.
fn run_open(
    app: &mut UnixStream,
    url: &str,
    engine: Option<&str>,
    target: Option<&str>,
    beside_chat: bool,
    caller: Option<&Value>,
    key: &str,
) -> Result<(Value, String), Failure> {
    let mut params = open_browser_params(url, engine, target);
    if beside_chat {
        params.insert("beside_chat".into(), json!(true));
    }
    if let Some(caller) = caller {
        params.insert("caller".into(), caller.clone());
    }
    let mut run = Value::Object(params);
    insert_run_key(&mut run, Some(key)).map_err(|error| app_failure("app.transport", error))?;
    let reply = match request_with_retry(app, "action.run", &run, super::app::WAITING_RUN_TIMEOUT) {
        Ok(Ok(reply)) => reply,
        Ok(Err(error)) => return Err(Failure::Resource(resource_error(error))),
        Err(transport) => return Err(app_failure("app.unreachable", transport)),
    };
    let tab = created_tab(&reply).ok_or_else(|| {
        app_failure(
            "operation.failed",
            "the app opened no browser tab (its openBrowser reply names no created tab)".into(),
        )
    })?;
    Ok((reply, tab))
}

/// Whether the app refused a run it never started: `unavailable` (not in
/// this context, for example a page with no tabs) or a `not_run` state.
pub(super) fn never_ran(failure: &Failure) -> bool {
    let Failure::Resource(error) = failure else { return false };
    let details = &error["details"];
    error["code"] == "unavailable" || details["not_run"] == true || details["state"] == "not_run"
}

/// Whether an untargeted run the app refused opens on the daemon's default
/// pane instead (the window shows a page, so there is no focused pane). A
/// caller the app cannot place (`caller_unavailable`) never does: the default
/// pane is the focused workspace, Home, not the agent's own (user, 2026-11-18).
pub(super) fn opens_on_default_pane(failure: &Failure) -> bool {
    never_ran(failure)
        && !matches!(failure, Failure::Resource(error) if error["code"] == "caller_unavailable")
}

/// The `tab.get` selector for the shown tab of the daemon's default pane
/// (its current workspace, screen and pane).
pub(super) fn default_pane_tab(route: &Map<String, Value>) -> Map<String, Value> {
    let mut selector = route.clone();
    for key in PARENTS.iter().chain(["tab"].iter()) {
        selector.insert((*key).into(), json!("current"));
    }
    selector
}

/// The `action.run` params of `openBrowser` for `url`, on `target` (a tab
/// whose pane gets the new tab) or, with none, the app's focused pane.
/// `engine` (`webkit`, `cef`) asks for that engine; with none the app uses
/// `browser.defaultEngine` (Chromium unless set to WebKit).
pub(super) fn open_browser_params(
    url: &str,
    engine: Option<&str>,
    target: Option<&str>,
) -> Map<String, Value> {
    let origin = super::app::action_origin();
    let mut params = action_run_params("openBrowser", ActionName::Any, origin);
    let mut args = Map::new();
    args.insert("url".into(), json!(url));
    if let Some(engine) = engine {
        args.insert("engine".into(), json!(engine));
    }
    params.insert("args".into(), Value::Object(args));
    if let Some(tab) = target {
        params.insert("target".into(), json!(format!("tab:{tab}")));
    }
    params
}

/// A tab of the pane the new browser tab goes to, or `None` for the app's
/// focused pane.
fn target_tab(
    reader: &mut Reader,
    route: &Map<String, Value>,
    params: &Map<String, Value>,
    caller_terminal: Option<&str>,
) -> Result<Option<String>, Failure> {
    if let Some(selector) = named_pane_tab(reader, route, params)? {
        let tab = read(reader, ResourceOperation::TabGet, selector)?;
        return Ok(Some(string_field(&tab, "id", "tab")?));
    }
    if let Some(terminal) = caller_terminal {
        let mut selector = route.clone();
        selector.insert("terminal".into(), json!(terminal));
        let snapshot = read(reader, ResourceOperation::TerminalGet, selector)?;
        return Ok(Some(string_field(&snapshot, "tab_id", "terminal")?));
    }
    Ok(None)
}

/// The `tab.get` selector for the shown tab of the pane the command names.
/// The daemon resolves a `current` selector only under a full chain of
/// parents, and a `current` parent of an exact id could be another one, so
/// the named pane's screen and the named screen's workspace come from the
/// daemon. `None` when the command names no parent.
fn named_pane_tab(
    reader: &mut Reader,
    route: &Map<String, Value>,
    params: &Map<String, Value>,
) -> Result<Option<Map<String, Value>>, Failure> {
    let Some(mut selector) = named_parents(route, params) else { return Ok(None) };
    for (child, field, parent, operation) in [
        ("pane", "screen_id", "screen", ResourceOperation::PaneGet),
        ("screen", "workspace_id", "workspace", ResourceOperation::ScreenGet),
    ] {
        if selector.contains_key(parent) {
            continue;
        }
        let Some(id) = selector.get(child).cloned() else { continue };
        let mut lookup = route.clone();
        lookup.insert(child.into(), id);
        let snapshot = read(reader, operation, lookup)?;
        selector.insert(parent.into(), json!(string_field(&snapshot, field, child)?));
    }
    Ok(Some(with_current_below(selector)))
}

/// Whether the command names a workspace or a screen and no pane: its
/// target is then that place's shown pane, which the app leaves to an agent
/// chat it holds (`beside_chat`).
pub(super) fn names_no_pane(route: &Map<String, Value>, params: &Map<String, Value>) -> bool {
    !params.contains_key("pane") && named_parents(route, params).is_some()
}

/// The route and the parents the command names; `None` when it names none.
pub(super) fn named_parents(
    route: &Map<String, Value>,
    params: &Map<String, Value>,
) -> Option<Map<String, Value>> {
    PARENTS.iter().rposition(|key| params.contains_key(*key))?;
    let mut selector = route.clone();
    for key in PARENTS {
        if let Some(value) = params.get(key) {
            selector.insert(key.into(), value.clone());
        }
    }
    Some(selector)
}

/// `selector` with `current` for each level below its deepest parent.
pub(super) fn with_current_below(mut selector: Map<String, Value>) -> Map<String, Value> {
    let deepest =
        PARENTS.iter().rposition(|key| selector.contains_key(*key)).map_or(0, |at| at + 1);
    for key in PARENTS[deepest..].iter().chain(["tab"].iter()) {
        selector.insert((*key).into(), json!("current"));
    }
    selector
}

/// The public id of the tab an `openBrowser` run created.
pub(super) fn created_tab(reply: &Value) -> Option<String> {
    reply
        .get("created")?
        .as_array()?
        .iter()
        .filter_map(Value::as_str)
        .find(|id| id.starts_with("tab_"))
        .map(str::to_owned)
}

/// `tab.create_browser`'s created path for `tab`: tab -> pane -> screen.
fn created_path(
    reader: &mut Reader,
    route: &Map<String, Value>,
    tab: &str,
) -> Result<Value, Failure> {
    let mut selector = route.clone();
    selector.insert("tab".into(), json!(tab));
    let tab_snapshot = read(reader, ResourceOperation::TabGet, selector)?;
    let pane = string_field(&tab_snapshot, "pane_id", "tab")?;
    let mut selector = route.clone();
    selector.insert("pane".into(), json!(pane));
    let screen =
        string_field(&read(reader, ResourceOperation::PaneGet, selector)?, "screen_id", "pane")?;
    let mut selector = route.clone();
    selector.insert("screen".into(), json!(screen));
    let workspace = string_field(
        &read(reader, ResourceOperation::ScreenGet, selector)?,
        "workspace_id",
        "screen",
    )?;
    Ok(json!({
        "kind": "browser",
        "workspace_id": workspace,
        "screen_id": screen,
        "pane_id": pane,
        "tab_id": tab,
        "browser_id": tab_snapshot.get("content_id").cloned().unwrap_or(Value::Null),
    }))
}

fn string_field(snapshot: &Value, field: &str, kind: &str) -> Result<String, Failure> {
    snapshot.get(field).and_then(Value::as_str).map(str::to_owned).ok_or_else(|| {
        Failure::Transport(format!("protocol error: the daemon's {kind} snapshot has no {field}"))
    })
}

fn route(params: &Map<String, Value>) -> Map<String, Value> {
    ["machine", "session"]
        .into_iter()
        .filter_map(|key| params.get(key).map(|value| (key.to_string(), value.clone())))
        .collect()
}

/// One mutation on the daemon connection with idempotency key `key`.
fn mutate(
    reader: &mut Reader,
    operation: ResourceOperation,
    params: Map<String, Value>,
    key: &str,
) -> Result<Value, Failure> {
    let id = super::wire::random_request_id()
        .map_err(|error| Failure::Transport(format!("cmux: {error}")))?;
    let request = json!({
        "protocol": PROTOCOL,
        "type": "request",
        "id": id,
        "operation": operation.wire_name(),
        "params": params,
        "idempotency_key": key,
    });
    let encoded = super::resolve::encode_request_bytes(&request)
        .map_err(|error| Failure::Transport(format!("cmux: {error}")))?;
    send_request(reader, &encoded)?;
    match read_response(reader, &id).map_err(response_failure)? {
        Ok(result) => Ok(result),
        Err(error) => Err(Failure::Resource(
            super::older_daemon::replace(reader, &error, operation.wire_name(), None)
                .unwrap_or(error),
        )),
    }
}

/// An app error (`{code, message, data}`) in the resource error shape.
fn resource_error(error: Value) -> Value {
    json!({
        "code": error.get("code").cloned().unwrap_or_else(|| json!("operation.failed")),
        "message": error.get("message").cloned().unwrap_or_else(|| json!("the app refused openBrowser")),
        "details": error.get("data").cloned().unwrap_or_else(|| json!({})),
        "retryable": false,
    })
}

fn app_failure(code: &str, message: String) -> Failure {
    Failure::Resource(json!({"code": code, "message": message, "details": {}, "retryable": false}))
}

#[cfg(test)]
mod tests;
