//! `cmux-window-rules` over the JSON channel (ops `window_*`): the window
//! handlers' rules. The app reads its tab models, settings and the daemon's
//! answers, sends the facts and acts on the answer (the dialog, the toast,
//! the daemon command).

use cmux_window_rules::close::{self, ClosingTab, TerminalAnswer, Warnings};
use serde::Deserialize;

use crate::ERR_INVALID;
use crate::json_out::{OutputSlice, write_json, write_obj};

#[path = "window_rules_desktop.rs"]
mod desktop;
#[path = "window_rules_misc.rs"]
mod misc;
#[path = "window_rules_notify.rs"]
mod notify;
#[path = "window_rules_workspaces.rs"]
mod workspaces;

/// Whether `operation` is one of this module's.
pub(crate) fn handles(operation: &[u8]) -> bool {
    operation.starts_with(b"window_")
}

fn read<'a, T: Deserialize<'a>>(request: &'a [u8]) -> Result<T, i32> {
    serde_json::from_slice(request).map_err(|_| ERR_INVALID)
}

#[derive(Deserialize)]
struct Toasting {
    #[serde(default)]
    tabs: Vec<ClosingTab>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Closing {
    #[serde(default)]
    tabs: Vec<ClosingTab>,
    #[serde(flatten)]
    warnings: Warnings,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Asked {
    #[serde(default)]
    agents: Vec<Option<String>>,
    #[serde(default)]
    answers: Vec<TerminalAnswer>,
    #[serde(default)]
    unanswered_asks: bool,
    #[serde(flatten)]
    warnings: Warnings,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ChatClosing {
    #[serde(default)]
    chats: Vec<close::ClosingChat>,
    #[serde(default)]
    setting: close::ChatSessionClose,
    warn_agent: bool,
    user: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct KnownToAsk {
    #[serde(default)]
    reads: close::Reads,
    #[serde(default)]
    tabs: Vec<close::ProgramFacts>,
    #[serde(flatten)]
    warnings: Warnings,
}

pub(crate) fn respond_into(
    operation: &[u8],
    request: &[u8],
    out: &mut OutputSlice<'_>,
) -> Result<(), i32> {
    if desktop::handles(operation) {
        out.write_bytes(&desktop::respond_desktop(operation, request)?);
        return Ok(());
    }
    if operation.starts_with(b"window_tabs_") || operation.starts_with(b"window_panes_") {
        return respond_tabs(operation, request, out);
    }
    match operation {
        // What a notification's banner says, and the status alerts and runs it is posted for.
        operation if notify::handles(operation) => {
            out.write_bytes(&notify::respond_notify(operation, request)?);
            Ok(())
        }
        // The smaller handlers' tables and refusals (notifications, history, remote, browser, files, appearance).
        operation if misc::handles(operation) => {
            out.write_bytes(&misc::respond_misc(operation, request)?);
            Ok(())
        }
        // Whether closing these tabs together earns the undo toast.
        b"window_close_toast" => {
            let request: Toasting = read(request)?;
            write_json(out, &close::toast(&request.tabs))
        }
        // What a close reads before it knows its question; `reads` null: it never asks.
        b"window_close_reads" => {
            let request: Closing = read(request)?;
            write_obj!(out, { "reads" => close::reads(&request.tabs, request.warnings) })
        }
        // The close's question from the terminals' answers; `warning` null: close at once.
        b"window_close_warning" => {
            let request: Asked = read(request)?;
            write_obj!(out, {
                "warning" => close::warning(
                    &request.agents,
                    &request.answers,
                    request.unanswered_asks,
                    request.warnings,
                ),
            })
        }
        // What closing agent chat tabs does to their sessions (`app.closeAgentChat`).
        b"window_close_chat" => {
            let request: ChatClosing = read(request)?;
            json!({ "close": close::chat_close(&request.chats, request.setting, request.warn_agent, request.user) })
        }
        // What Cmd-W or Shift-Cmd-W naming no object does in a main window (cmux-window-rules `close_key`).
        b"window_close_key" => {
            let request: cmux_window_rules::close_key::CloseKeyFacts = read(request)?;
            write_obj!(out, { "decision" => cmux_window_rules::close_key::decide(&request) })
        }
        // Whether the close's question is known before the daemon's read (its tabs stay through it).
        b"window_close_known_to_ask" => {
            let request: KnownToAsk = read(request)?;
            write_obj!(out, {
                "ask" => close::known_to_ask(&request.reads, &request.tabs, request.warnings),
            })
        }
        operation
            if operation.starts_with(b"window_chat_")
                || operation.starts_with(b"window_columns_") =>
        {
            respond_chat(operation, request, out)
        }
        _ => {
            out.write_bytes(&respond_workspaces(operation, request)?);
            Ok(())
        }
    }
}

/// The tab and pane rules (`window_tabs_*`, `window_panes_*`; cmux-window-rules `tabs`).
fn respond_tabs(operation: &[u8], request: &[u8], out: &mut OutputSlice<'_>) -> Result<(), i32> {
    use cmux_window_rules::tabs::{self, panes};

    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Number {
        number: i64,
        count: usize,
    }
    #[derive(Deserialize, Default)]
    #[serde(rename_all = "camelCase", default)]
    struct Agent {
        agent: Option<String>,
        session: Option<String>,
    }
    #[derive(Deserialize, Default)]
    #[serde(rename_all = "camelCase", default)]
    struct Tabs {
        tabs: Vec<tabs::DuplicateFacts>,
    }
    #[derive(Deserialize, Default)]
    #[serde(rename_all = "camelCase", default)]
    struct Collapse {
        value: Option<bool>,
        current: bool,
    }
    #[derive(Deserialize, Default)]
    #[serde(rename_all = "camelCase", default)]
    struct Icon {
        user: bool,
        previous: Option<String>,
        icon: Option<String>,
    }
    #[derive(Deserialize, Default)]
    #[serde(rename_all = "camelCase", default)]
    struct Identifiers {
        workspaces: Vec<String>,
        refs: bool,
        workspace: Option<String>,
        pane: Option<String>,
        surface: Option<String>,
    }
    #[derive(Deserialize, Default)]
    #[serde(rename_all = "camelCase", default)]
    struct Text {
        text: String,
    }

    match operation {
        // What a new tab opens next to the selected tab, and the kind New <Kind> Tab names.
        b"window_tabs_new_tab_kind" => {
            let facts: tabs::NewTabFacts = read(request)?;
            write_obj!(out, {
                "kind" => tabs::new_tab_kind(&facts),
                "sameKind" => tabs::same_kind(&facts),
            })
        }
        // What `openBrowser` does with its `url` and `engine` arguments.
        b"window_tabs_browser_open" => write_json(out, &tabs::browser_open(&read(request)?)),
        // Whether a new browser tab opens behind, and whether it is an agent's.
        b"window_tabs_browser_placement" => {
            write_json(out, &tabs::browser_placement(read(request)?))
        }
        // Open in Chromium / Open in WebKit.
        b"window_tabs_reopen" => write_json(out, &tabs::reopen(&read(request)?)),
        // Open Terminal as Chat's route; `harness` alone for a name.
        b"window_tabs_terminal_chat" => {
            let request: Agent = read(request)?;
            write_obj!(out, {
                "chat" => tabs::terminal_chat(request.agent.as_deref(), request.session.as_deref()),
                "harness" => tabs::harness(request.agent.as_deref()),
            })
        }
        // Toggle Terminal and Chat's route for the focused tab.
        b"window_tabs_terminal_chat_toggle" => {
            write_json(out, &tabs::terminal_chat_toggle(&read(request)?))
        }
        // Where a Toggle Terminal and Chat swap lands in the other view: the same turn.
        b"window_tabs_terminal_place" => {
            write_json(out, &tabs::place::terminal_place(&read(request)?))
        }
        b"window_tabs_chat_place" => write_json(out, &tabs::place::chat_place(&read(request)?)),
        // A swap's reads and moves around those places (`TerminalChatPlacing`): what it reads of
        // the terminal, how the hidden terminal scrolls, what the chat shows.
        b"window_tabs_terminal_read" => {
            write_json(out, &tabs::place::terminal_read(&read(request)?))
        }
        b"window_tabs_terminal_scroll" => {
            write_json(out, &tabs::place::terminal_scroll(&read(request)?))
        }
        b"window_tabs_chat_read" => write_json(out, &tabs::place::chat_read(&read(request)?)),
        b"window_tabs_chat_show" => write_json(out, &tabs::place::chat_show(&read(request)?)),
        // What a swap carries of the unsent draft: the composer's into the terminal, or back.
        b"window_tabs_draft_to_terminal" => {
            write_json(out, &tabs::draft::to_terminal(&read(request)?))
        }
        b"window_tabs_draft_to_chat" => write_json(out, &tabs::draft::to_chat(&read(request)?)),
        // The harness's approval dialog on a terminal's screen, for its paired chat; the keys a
        // click on the chat's card types.
        b"window_tabs_terminal_approval" => {
            write_obj!(out, { "approval" => tabs::approval::terminal_approval(&read(request)?) })
        }
        b"window_tabs_terminal_approval_keys" => {
            write_obj!(out, { "keys" => tabs::approval::answer_keys(&read(request)?) })
        }
        // Duplicate Tab per tab; `actions` null: refused (a page tab opens once).
        b"window_tabs_duplicate" => {
            let request: Tabs = read(request)?;
            write_obj!(out, { "actions" => tabs::duplicate(&request.tabs) })
        }
        b"window_tabs_by_number" => {
            let request: Number = read(request)?;
            write_obj!(out, { "index" => tabs::tab_by_number(request.number, request.count) })
        }
        b"window_tabs_move_to_split" => write_json(out, &tabs::move_to_split(&read(request)?)),
        b"window_tabs_group_collapse" => {
            let request: Collapse = read(request)?;
            write_obj!(out, { "collapsed" => tabs::group_collapse(request.value, request.current) })
        }
        b"window_tabs_restart" => {
            write_obj!(out, { "refusal" => tabs::restart_refusal(read(request)?) })
        }
        b"window_tabs_icon_undo" => {
            let request: Icon = read(request)?;
            write_obj!(out, {
                "undo" => tabs::icon_undo(
                    request.user,
                    request.previous.as_deref(),
                    request.icon.as_deref(),
                ),
            })
        }
        // Copy Workspace ID(s) (`workspaces`), or Copy IDs on a tab (`pane` and `surface`).
        b"window_tabs_identifiers" => {
            let request: Identifiers = read(request)?;
            let text = match (request.pane.as_deref(), request.surface.as_deref()) {
                (Some(pane), Some(surface)) => {
                    tabs::identifiers_text(request.workspace.as_deref(), pane, surface)
                }
                _ => tabs::workspace_id_text(&request.workspaces, request.refs),
            };
            write_obj!(out, { "text" => text })
        }
        b"window_panes_by_number" => {
            let request: Number = read(request)?;
            write_obj!(out, { "index" => tabs::pane_by_number(request.number, request.count) })
        }
        b"window_panes_split" => write_json(out, &panes::split(&read(request)?)),
        b"window_panes_auto_direction" => write_json(out, &panes::auto_direction(read(request)?)),
        b"window_panes_tab_bar" => write_json(out, &panes::tab_bar(read(request)?)),
        b"window_tabs_plus_menu" => write_json(out, &tabs::plus_menu::rows(&read(request)?)),
        b"window_panes_terminal_bindings" => {
            write_obj!(out, { "bindings" => panes::TERMINAL_BINDINGS })
        }
        b"window_panes_clear_failure" => {
            let request: Text = read(request)?;
            write_obj!(out, { "kind" => panes::clear_failure_kind(&request.text) })
        }
        b"window_panes_shell_quote" => {
            let request: Text = read(request)?;
            write_obj!(out, { "text" => panes::shell_quoted(&request.text) })
        }
        b"window_panes_go_to_directory" => {
            let request: Text = read(request)?;
            write_obj!(out, { "text" => panes::go_to_directory_input(&request.text) })
        }
        _ => Err(ERR_INVALID),
    }
}

/// The `chat` ops: the chat dock and column placement, then the agent chat handlers' rules.
fn respond_chat(operation: &[u8], request: &[u8], out: &mut OutputSlice<'_>) -> Result<(), i32> {
    use cmux_window_rules::chat;
    match operation {
        // Every chat placement of one pane: a new tab's, a new chat's, the New Tab page's, the dock's.
        b"window_chat_column" => {
            let r: ChatColumn = read(request)?;
            write_json(out, &chat::read(&r.pane, &r.columns, &r.recent, r.zoomed, r.moving))
        }
        // What a person's Cmd-I does.
        b"window_chat_docked_open" => {
            let r: chat::DockedOpen = read(request)?;
            write_json(out, &chat::docked_open(&r))
        }
        // A drop on a pane's edge, and the pane (index) a drop on a workspace lands in.
        b"window_chat_drop" => {
            let r: ChatDrop = read(request)?;
            write_obj!(out, {
                "pane" => chat::drop_pane(&r.chat_docks),
                "split" => chat::drop_split(r.room_decided, r.into_chat_dock),
            })
        }
        // A scripted chat's pane by the windows' focus; null: ask `window_chat_latest`.
        b"window_chat_destination" => {
            let r: ChatDestinationRequest = read(request)?;
            write_obj!(out, { "destination" => chat::destination(&r.windows, &r.workspaces) })
        }
        // The pane focused last across workspaces with a key.
        b"window_chat_latest" => {
            let r: ChatWorkspaces = read(request)?;
            write_obj!(out, { "destination" => chat::latest_pane(&r.workspaces) })
        }
        // The pane a chat's target (`pane`, `workspace`) names.
        b"window_chat_target" => {
            let r: ChatTarget = read(request)?;
            write_obj!(out, { "destination" => chat::target(r.kind, &r.id, &r.workspaces) })
        }
        // The folder a new chat starts in.
        b"window_chat_cwd" => {
            let r: ChatCwd = read(request)?;
            write_obj!(out, {
                "cwd" => chat::cwd(r.given.as_deref(), r.agent_folder.as_deref(), &r.tabs, r.selected),
            })
        }
        // The column and canvas action ids the app binds.
        b"window_columns_actions" => write_json(out, &chat::column_actions()),
        // A column action's plan over the column the app found.
        b"window_columns_plan" => {
            let r: ColumnsPlan = read(request)?;
            write_json(out, &chat::column_plan(&r.action, &r.facts))
        }
        // Why a column action is disabled up front; `unavailable` null: it is not.
        b"window_columns_availability" => {
            let r: ColumnsAvailability = read(request)?;
            write_obj!(out, {
                "unavailable" => chat::column_availability(&r.action, r.column.as_ref()),
            })
        }
        // The capability a dock change lacks; `needs` null: send it.
        b"window_columns_dock" => {
            let r: chat::DockFacts = read(request)?;
            write_obj!(out, { "needs" => chat::dock_needs(r) })
        }
        // How the focused tab of a lone column moves into a new dock.
        b"window_columns_dock_move" => {
            let r: chat::DockMoveFacts = read(request)?;
            write_json(out, &chat::dock_move(&r))
        }
        _ => respond_chat_agent(operation, request, out),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ChatColumn {
    pane: String,
    #[serde(default)]
    columns: Vec<cmux_window_rules::chat::Column>,
    #[serde(default)]
    recent: Vec<String>,
    #[serde(default)]
    zoomed: bool,
    #[serde(default)]
    moving: Option<cmux_window_rules::chat::Moving>,
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct ChatDrop {
    room_decided: bool,
    into_chat_dock: bool,
    chat_docks: Vec<bool>,
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct ChatDestinationRequest {
    windows: Vec<cmux_window_rules::chat::ChatWindow>,
    workspaces: Vec<cmux_window_rules::chat::ChatWorkspace>,
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct ChatWorkspaces {
    workspaces: Vec<cmux_window_rules::chat::ChatWorkspace>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ChatTarget {
    kind: cmux_window_rules::chat::TargetKind,
    id: String,
    #[serde(default)]
    workspaces: Vec<cmux_window_rules::chat::ChatWorkspace>,
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct ChatCwd {
    given: Option<String>,
    agent_folder: Option<String>,
    tabs: Vec<Option<String>>,
    selected: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ColumnsPlan {
    action: String,
    #[serde(default, flatten)]
    facts: cmux_window_rules::chat::ColumnFacts,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ColumnsAvailability {
    action: String,
    #[serde(default)]
    column: Option<cmux_window_rules::chat::ActionColumn>,
}

/// The agent chat handlers' ops (`chat::agent`).
#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct EditorScheme {
    line: Option<i64>,
    bundle_id: Option<String>,
}

fn respond_chat_agent(
    operation: &[u8],
    request: &[u8],
    out: &mut OutputSlice<'_>,
) -> Result<(), i32> {
    use cmux_window_rules::chat::agent;
    match operation {
        // The tables the agent actions bind from.
        b"window_chat_agent_tables" => write_json(out, &agent::tables()),
        // Open in Editor's file-location scheme for the selected editor; null: it gets the file.
        b"window_chat_agent_editor_scheme" => {
            let request: EditorScheme = read(request)?;
            write_obj!(out, {
                "scheme" => agent::editor_scheme(request.line, request.bundle_id.as_deref()),
            })
        }
        // The agent pane page's host-op methods Rust decodes (the host decodes any other itself).
        b"window_chat_agent_host_op_methods" => {
            write_obj!(out, { "methods" => cmux_window_rules::chat::host_op::methods() })
        }
        // One page message (`{method, params}`), checked: what it asks for, or `unsupported`.
        b"window_chat_agent_host_op" => {
            let body: serde_json::Value = read(request)?;
            write_json(out, &cmux_window_rules::chat::host_op::decode(&body))
        }
        // The agent chat zoom after a step, clamped, and its percent.
        b"window_chat_agent_zoom" => {
            let request: AgentZoom = read(request)?;
            write_json(
                out,
                &agent::zoom(request.current, request.delta, request.lower, request.upper),
            )
        }
        // Open File's first step: the picker, a refused place, or the target.
        b"window_chat_agent_file_place" => {
            let request: AgentFilePlace = read(request)?;
            write_json(
                out,
                &agent::file_place(
                    &request.path,
                    request.place.as_deref(),
                    request.names_pane,
                    request.has_focused_pane,
                ),
            )
        }
        // Open File's path check; `refusal` null: go on.
        b"window_chat_agent_file_check" => {
            let request: AgentFileCheck = read(request)?;
            write_obj!(out, {
                "refusal" => agent::file_check(&request.path, request.target, request.remote),
            })
        }
        // The pane a new agent chat opens in.
        b"window_chat_agent_pane_route" => {
            let request: AgentPaneRoute = read(request)?;
            write_obj!(out, {
                "route" => agent::pane_route(
                    request.targeted,
                    request.has_pane,
                    request.top_page,
                    request.has_workspace,
                ),
            })
        }
        // New Agent Chat on a resolved machine: its host argument and plan.
        b"window_chat_agent_host_plan" => {
            let request: agent::HostFacts = read(request)?;
            write_json(out, &agent::host_plan(&request))
        }
        // A script's New Agent Chat aimed at a pane or workspace.
        b"window_chat_agent_targeted_route" => {
            write_json(out, &agent::targeted_route(read(request)?))
        }
        // Where the Memory Inspector's tab goes; `placement` null: a user workspace.
        b"window_chat_agent_inspector_placement" => {
            let request: AgentInspectorPlacement = read(request)?;
            write_obj!(out, {
                "placement" => agent::inspector_placement(
                    request.focused,
                    request.in_home,
                    &request.columns,
                ),
            })
        }
        // The pane a new Memory Inspector column goes right of.
        b"window_chat_agent_inspector_anchor" => {
            let request: agent::AnchorFacts = read(request)?;
            write_json(out, &agent::inspector_anchor(&request))
        }
        // The persisted route of a Chief (`server`, else `chief`, else the default).
        b"window_chat_agent_memory_route" => {
            let request: AgentMemoryRoute = read(request)?;
            write_obj!(out, {
                "route" => agent::memory_route(request.server.as_deref(), request.chief.as_deref()),
            })
        }
        // The Chief a persisted route names; `place` null: unreadable.
        b"window_chat_agent_memory_place" => {
            let request: AgentMemoryPlace = read(request)?;
            write_obj!(out, { "place" => agent::parse_memory_route(&request.route) })
        }
        // The Set Model picker's catalog by harness name.
        b"window_chat_agent_model_catalog" => {
            let request: AgentModelCatalog = read(request)?;
            write_obj!(out, { "harnesses" => agent::model_catalog(&request.harnesses) })
        }
        // An agent-opened workspace's sidebar placement.
        b"window_chat_agent_session_placement" => {
            let request: AgentSessionPlacement = read(request)?;
            write_json(out, &agent::session_placement(request.group, request.top))
        }
        _ => Err(ERR_INVALID),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AgentZoom {
    current: f64,
    delta: f64,
    lower: f64,
    upper: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AgentFilePlace {
    #[serde(default)]
    path: String,
    #[serde(default)]
    place: Option<String>,
    #[serde(default)]
    names_pane: bool,
    #[serde(default)]
    has_focused_pane: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AgentFileCheck {
    #[serde(default)]
    path: String,
    #[serde(default)]
    target: cmux_window_rules::chat::agent::FileTarget,
    #[serde(default)]
    remote: bool,
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct AgentPaneRoute {
    targeted: bool,
    has_pane: bool,
    top_page: bool,
    has_workspace: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AgentInspectorPlacement {
    focused: u64,
    #[serde(default)]
    in_home: bool,
    #[serde(default)]
    columns: Vec<cmux_window_rules::chat::agent::InspectorColumn>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AgentMemoryRoute {
    #[serde(default)]
    server: Option<String>,
    #[serde(default)]
    chief: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AgentMemoryPlace {
    route: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AgentModelCatalog {
    #[serde(default)]
    harnesses: Vec<cmux_window_rules::chat::agent::HarnessModels>,
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct AgentSessionPlacement {
    group: bool,
    top: bool,
}

/// The target, workspace and closed history ops (`window_rules_workspaces.rs`).
fn respond_workspaces(operation: &[u8], request: &[u8]) -> Result<Vec<u8>, i32> {
    workspaces::respond(operation, request)
}
