//! Where an agent's new terminal goes when the agent names no place: beside
//! its own chat, in its own workspace. A workspace agent asked to "open it
//! to the right" opened a terminal in Home (Lawrence 2026-10-25): a
//! terminal creation with no pane went to the daemon's active pane, and an
//! open_url with no workspace to Home. One rule, shared by the CLI and the
//! MCP server: the app's `beside` answer (`system.identify`) names the
//! column right of the chat; a tab goes there, and with no such column a
//! split right of the chat makes it. Within that column a terminal goes to
//! the pane that already holds one; a lone pane of another kind (a browser)
//! gets a split below it, the column's lower pane; two or more panes, the
//! lowest. Never a third column (Leo 2026-10-31: "imo in this case, just open
//! it on the existing. you only need the rightmost botom auto split when
//! there's a terminal that gets opened when there's already a browser, and
//! vice versa"), the app's RightColumnPlacement rule.
//!
//! A browser created with no place (`cmux browser open URL`, `cmux tab create
//! browser`) by anyone, an agent or a person's terminal, is a tab in the
//! column right of the caller when there is one (the pane holding a browser,
//! else the lowest), never over the caller's terminal (Lawrence 2026-11-15).
//!
//! This module only decides; each transport sends the requests.

use serde_json::{Map, Value, json};

/// The parent selectors a creation may name.
pub(super) const PARENTS: [&str; 3] = ["workspace", "screen", "pane"];

/// Where a creation with no place goes, from the app's identity answer.
#[derive(Debug, PartialEq)]
pub(super) enum Placement {
    /// A tab in the existing column right of the chat.
    Pane { workspace: String, pane: String },
    /// The column right of the chat is one pane of another kind: a new pane
    /// split below it, in that column.
    SplitBelow { workspace: String, pane: String },
    /// No column yet: split right of the chat's pane as a new column.
    NewColumn { workspace: String, chat_pane: String },
}

/// Whether a `tab.create_terminal` names no place, so it goes beside the
/// caller.
pub(super) fn names_no_place(params: &Map<String, Value>) -> bool {
    PARENTS.iter().all(|key| params.get(*key).is_none())
}

/// The placement `identity` (the app's `system.identify` answer) gives, or
/// `None` when the app does not place the caller.
pub(super) fn placement(identity: &Value) -> Option<Placement> {
    let caller = identity.get("caller")?;
    if caller.get("found").and_then(Value::as_bool) == Some(false) {
        return None;
    }
    let workspace = caller.get("workspace").and_then(Value::as_str)?.to_owned();
    let beside = identity.get("beside");
    if let Some(pane) = beside.and_then(|beside| beside.get("pane")).and_then(Value::as_str) {
        // `panes`: the whole column, top to bottom, with the kinds each holds (an app
        // that does not list it keeps the first pane, as before).
        let column: Vec<(&str, bool)> = beside
            .and_then(|beside| beside.get("panes"))
            .and_then(Value::as_array)
            .map(|panes| {
                panes
                    .iter()
                    .filter_map(|entry| {
                        let id = entry.get("id").and_then(Value::as_str)?;
                        let terminal = entry
                            .get("kinds")
                            .and_then(Value::as_array)
                            .is_some_and(|kinds| kinds.iter().any(|kind| kind == "terminal"));
                        Some((id, terminal))
                    })
                    .collect()
            })
            .unwrap_or_default();
        let chosen = match column.as_slice() {
            [] => Placement::Pane { workspace, pane: pane.to_owned() },
            panes => {
                if let Some((same, _)) = panes.iter().rev().find(|(_, terminal)| *terminal) {
                    Placement::Pane { workspace, pane: (*same).to_owned() }
                } else if let [(only, _)] = panes {
                    Placement::SplitBelow { workspace, pane: (*only).to_owned() }
                } else {
                    let lowest = panes.last().map_or(pane, |(id, _)| *id);
                    Placement::Pane { workspace, pane: lowest.to_owned() }
                }
            }
        };
        return Some(chosen);
    }
    let chat_pane = caller.get("pane").and_then(Value::as_str)?.to_owned();
    Some(Placement::NewColumn { workspace, chat_pane })
}

/// Where a browser tab created with no place goes (`cmux browser open URL`,
/// `cmux tab create browser`), from the app's identity answer: a tab in the
/// existing column right of the caller, in the pane there that already holds
/// a browser, else the column's lowest pane, never a split below it and never
/// the caller's own pane (Lawrence 2026-11-15: an agent's `cmux browser open`
/// of its page put the tab over the terminal it ran in, "i expected it to just
/// open in the right side"). `None` with no column on the right: the creation
/// keeps the daemon's default (a split would make a terminal pane first).
pub(super) fn browser_placement(identity: &Value) -> Option<Placement> {
    let caller = identity.get("caller")?;
    if caller.get("found").and_then(Value::as_bool) == Some(false) {
        return None;
    }
    let workspace = caller.get("workspace").and_then(Value::as_str)?.to_owned();
    let beside = identity.get("beside")?;
    let pane = beside.get("pane").and_then(Value::as_str)?;
    let column: Vec<(&str, bool)> = beside
        .get("panes")
        .and_then(Value::as_array)
        .map(|panes| {
            panes
                .iter()
                .filter_map(|entry| {
                    let id = entry.get("id").and_then(Value::as_str)?;
                    let browser = entry
                        .get("kinds")
                        .and_then(Value::as_array)
                        .is_some_and(|kinds| kinds.iter().any(|kind| kind == "browser"));
                    Some((id, browser))
                })
                .collect()
        })
        .unwrap_or_default();
    let chosen = column
        .iter()
        .rev()
        .find(|(_, browser)| *browser)
        .or(column.last())
        .map_or(pane, |(id, _)| *id);
    Some(Placement::Pane { workspace, pane: chosen.to_owned() })
}

/// The tab a browser or an agent's terminal placed in a pane goes right after, from that pane's
/// `tab.list` answer: the caller agent `session`'s latest tab there (its
/// `extra.created_by.session`), else the pane's selected tab, so the tab
/// lands next to what the agent already opened, not at the strip's end (Leo,
/// ask-9a479b69cf: "it'd be nice if you could literally open the tab right
/// after your existing tab. that would often make a lot of these things much
/// easier."). `None` for an empty pane: the strip's end is all there is.
pub(super) fn anchor_tab(tabs: &Value, session: Option<&str>) -> Option<String> {
    let tabs = tabs.get("value").filter(|value| value.is_array()).unwrap_or(tabs).as_array()?;
    let index = |tab: &&Value| tab.get("index").and_then(Value::as_u64).unwrap_or(0);
    let own = session.and_then(|session| {
        tabs.iter()
            .filter(|tab| {
                tab.pointer("/extra/created_by/session").and_then(Value::as_str) == Some(session)
            })
            .max_by_key(index)
    });
    let selected =
        || tabs.iter().find(|tab| tab.get("focused").and_then(Value::as_bool) == Some(true));
    own.or_else(selected)?.get("id").and_then(Value::as_str).map(str::to_owned)
}

/// The params of the `tab.list` that reads `pane` for [`anchor_tab`].
pub(super) fn pane_tabs_params(
    create: &Map<String, Value>,
    workspace: &str,
    pane: &str,
) -> Map<String, Value> {
    let mut list = Map::new();
    for key in ["machine", "session"] {
        if let Some(value) = create.get(key) {
            list.insert(key.into(), value.clone());
        }
    }
    list.insert("workspace".into(), json!(workspace));
    list.insert("pane".into(), json!(pane));
    list
}

/// The `pane.split` params that open the terminal a `tab.create_terminal`
/// asked for as a new column right of `chat_pane`: its command, directory
/// and size carry over; `name` does not (a split has none), so the caller
/// renames the new tab after.
pub(super) fn split_params(
    create: &Map<String, Value>,
    workspace: &str,
    chat_pane: &str,
) -> Map<String, Value> {
    let mut split = split_below_params(create, workspace, chat_pane);
    split.insert("direction".into(), json!("right"));
    // A column that shares the window with the chat, never one wider than it.
    split.insert("fit".into(), json!(true));
    split
}

/// [`split_params`] for [`Placement::SplitBelow`]: a new pane below `pane`, in
/// its column (no new column, so no viewport width).
pub(super) fn split_below_params(
    create: &Map<String, Value>,
    workspace: &str,
    pane: &str,
) -> Map<String, Value> {
    let mut split = Map::new();
    for key in ["machine", "session", "argv", "shell", "cwd", "cols", "rows", "correlation_key"] {
        if let Some(value) = create.get(key) {
            split.insert(key.into(), value.clone());
        }
    }
    split.insert("workspace".into(), json!(workspace));
    split.insert("pane".into(), json!(pane));
    split.insert("direction".into(), json!("down"));
    split
}

/// The `tab.rename` params that give the split's new tab the name its
/// creation asked for, when it asked for one.
pub(super) fn rename_params(
    create: &Map<String, Value>,
    workspace: &str,
    created: &Value,
) -> Option<Map<String, Value>> {
    let name = create.get("name")?;
    let tab = created.get("tab_id")?;
    let mut rename = Map::new();
    for key in ["machine", "session"] {
        if let Some(value) = create.get(key) {
            rename.insert(key.into(), value.clone());
        }
    }
    rename.insert("workspace".into(), json!(workspace));
    rename.insert("tab".into(), tab.clone());
    rename.insert("name".into(), name.clone());
    Some(rename)
}

/// What [`apply_cli`] did with a CLI request.
#[cfg(unix)]
pub(super) enum CliOutcome {
    /// Not a creation with no place, or the app does not place an agent.
    Unchanged,
    /// The request now names the column right of the chat.
    Placed,
    /// A new column was made in its stead; this is the exit code.
    Answered(i32),
}

/// [`placement`] for `cmux tab create terminal` run by an agent
/// (`CMUX_AGENT_SESSION`, or a Chief turn's `CMUX_CALLER_HOME_CHAT`) with
/// no `--workspace`, `--screen` or `--pane`, on the request's own
/// connection, when the app that owns `daemon_socket` places it. A person's
/// terminal opens it in its own pane instead (command/plan.rs).
/// [`browser_placement`] for `cmux browser open` / `cmux tab create browser`
/// with no place, run by anyone: a browser never opens over the terminal that
/// asked for it.
#[cfg(unix)]
pub(super) fn apply_cli(
    global: &super::GlobalArgs,
    plan: &mut super::command::RequestPlan,
    reader: &mut std::io::BufReader<Box<dyn cmux_tui_core::platform::transport::Stream>>,
    daemon_socket: &std::path::Path,
    idempotency_key: Option<&str>,
) -> CliOutcome {
    use cmux_tui_core::resource::ResourceOperation;

    use super::command::WireOperation;

    let creates_terminal =
        matches!(plan.operation, WireOperation::Typed(ResourceOperation::TabCreateTerminal));
    let creates_browser =
        matches!(plan.operation, WireOperation::Typed(ResourceOperation::TabCreateBrowser));
    // An agent chat, or a Chief turn the app places beside the Home chat.
    let env = |key: &str| std::env::var(key).ok().filter(|value| !value.is_empty());
    let agent =
        env("CMUX_AGENT_SESSION").is_some() || env("CMUX_CALLER_HOME_CHAT").as_deref() == Some("1");
    let Some(params) = plan.params.as_object_mut() else { return CliOutcome::Unchanged };
    // A browser with no place goes beside any caller (an agent's or a person's
    // terminal); a terminal only beside an agent's chat.
    if !(creates_browser || creates_terminal && agent) || !names_no_place(params) {
        return CliOutcome::Unchanged;
    }
    // Only the app that owns this daemon places a terminal in its topology:
    // a Cloud Chief turn reaches the person's Mac app over a relay while its
    // daemon is the VM's, where the Mac's ids name nothing.
    let app = if creates_browser {
        super::app::socket_path(global).ok()
    } else {
        let local = params
            .get("machine")
            .and_then(Value::as_str)
            .is_none_or(|machine| machine == "current");
        local.then(|| super::frontend_browser::owning_app_socket(global, daemon_socket)).flatten()
    };
    let Some(app) = app else { return CliOutcome::Unchanged };
    let identity = super::app::connect(&app).and_then(|mut app| {
        super::app::request(&mut app, "system.identify", json!({}), super::app::READ_TIMEOUT)
    });
    let decide = if creates_browser { browser_placement } else { placement };
    let Some(placed) = identity.ok().and_then(Result::ok).and_then(|identity| decide(&identity))
    else {
        return CliOutcome::Unchanged;
    };
    match placed {
        Placement::Pane { workspace, pane } => {
            // A browser or an agent's terminal goes right after the caller's
            // own tab there, else the selected one (tab-create-browser-after-v1,
            // tab-create-terminal-after-v1; an older daemon gets the strip's
            // end, as before).
            let capability = if creates_browser {
                cmux_tui_core::server::TAB_CREATE_BROWSER_AFTER_CAPABILITY
            } else {
                cmux_tui_core::server::TAB_CREATE_TERMINAL_AFTER_CAPABILITY
            };
            let after = super::launch_credential::advertises(reader, daemon_socket, capability)
                .then(|| {
                    let list = pane_tabs_params(params, &workspace, &pane);
                    super::resolve::call(reader, ResourceOperation::TabList, list, None).ok()
                })
                .flatten()
                .and_then(|tabs| anchor_tab(&tabs, super::wire::agent_session().as_deref()));
            params.insert("workspace".into(), json!(workspace));
            params.insert("pane".into(), json!(pane));
            if let Some(after) = after {
                params.insert("after".into(), json!(after));
            }
            CliOutcome::Placed
        }
        Placement::NewColumn { workspace, chat_pane } => {
            let split = split_params(params, &workspace, &chat_pane);
            split_cli(global, plan, reader, idempotency_key, split, &workspace)
        }
        Placement::SplitBelow { workspace, pane } => {
            let split = split_below_params(params, &workspace, &pane);
            split_cli(global, plan, reader, idempotency_key, split, &workspace)
        }
    }
}

/// Answers a CLI `tab create terminal` with `split` (a new column or a pane
/// below one), then names the new tab as the creation asked.
#[cfg(unix)]
fn split_cli(
    global: &super::GlobalArgs,
    plan: &super::command::RequestPlan,
    reader: &mut std::io::BufReader<Box<dyn cmux_tui_core::platform::transport::Stream>>,
    idempotency_key: Option<&str>,
    split: Map<String, Value>,
    workspace: &str,
) -> CliOutcome {
    use cmux_tui_core::resource::ResourceOperation;

    let key = idempotency_key.map(|key| format!("{key}-beside"));
    let created =
        match super::resolve::call(reader, ResourceOperation::PaneSplit, split, key.as_deref()) {
            Ok(created) => created,
            Err(failure) => return CliOutcome::Answered(failure.report(global.output)),
        };
    let path = created.get("value").filter(|value| value.is_object()).unwrap_or(&created);
    let rename = plan.params.as_object().and_then(|params| rename_params(params, workspace, path));
    if let Some(rename) = rename {
        let key = idempotency_key.map(|key| format!("{key}-name"));
        if let Err(failure) =
            super::resolve::call(reader, ResourceOperation::TabRename, rename, key.as_deref())
        {
            return CliOutcome::Answered(failure.report(global.output));
        }
    }
    CliOutcome::Answered(super::wire::print_result(global, plan, created))
}

/// [`apply_cli`] at the CLI's send step (wire.rs): `Ok(Some(bytes))` for
/// a request that now names the column right of the chat, `Ok(None)` for
/// one left as it was, `Err(exit code)` when a new column answered it.
#[cfg(unix)]
pub(super) fn run_cli(
    global: &super::GlobalArgs,
    plan: &mut super::command::RequestPlan,
    request: &mut Value,
    reader: &mut std::io::BufReader<Box<dyn cmux_tui_core::platform::transport::Stream>>,
    daemon_socket: &std::path::Path,
    caller_route: bool,
    key_report: &super::wire::KeyReport,
) -> Result<Option<Vec<u8>>, i32> {
    if !caller_route {
        return Ok(None);
    }
    let key = request.get("idempotency_key").and_then(Value::as_str).map(str::to_owned);
    match apply_cli(global, plan, reader, daemon_socket, key.as_deref()) {
        CliOutcome::Unchanged => Ok(None),
        CliOutcome::Placed => {
            request["params"] = plan.params.clone();
            super::wire::encode_request(request).map(Some)
        }
        CliOutcome::Answered(code) => {
            if code == 0 {
                key_report.succeeded();
            }
            key_report.finish(global.output);
            Err(code)
        }
    }
}

#[cfg(test)]
#[path = "beside_tests.rs"]
mod tests;
