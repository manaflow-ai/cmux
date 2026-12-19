//! What an agent learns about cmux when its session starts in a cmux
//! terminal: that it runs in cmux, the ids of its session, workspace, screen,
//! pane, tab and terminal, that `"$CMUX_TUI_CLI"` is the session's own
//! `cmux` (when the pane sets it to an absolute path; else `cmux`), focus
//! rules (`current` names your own pane), and the exact on-demand commands for
//! the guide, identity checks, and listing/contacting peer agents.
//!
//! It goes to the model as the `SessionStart` hook's `additionalContext`.
//! Claude Code gets it from the extra `SessionStart` hook the `claude` shim
//! adds (`cmux-tui agent session-context`, claude_wrapper.rs), which runs the
//! build that spawned the pane; Codex from the shim's own `SessionStart` hook
//! (`CMUX_TUI_HOOK_ROUTE=launch`). Hooks installed by `agent hook install`
//! add nothing here, so no agent gets it twice.

use super::*;

/// The whole read (six local requests on one connection) stays far below
/// the hook timeouts.
const DEADLINE: Duration = Duration::from_millis(1500);

/// The caller's place; a field the session did not report stays `None`.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub(crate) struct Place {
    pub session_name: Option<String>,
    pub session_id: Option<String>,
    pub workspace: Option<String>,
    pub workspace_name: Option<String>,
    pub screen: Option<String>,
    pub pane: Option<String>,
    pub tab: Option<String>,
    pub terminal: String,
    /// `CMUX_TUI_CLI`: the absolute path of the session's own `cmux`.
    pub cli: Option<String>,
}

/// Whether the hook for `source`'s `native_event` carries the context: the
/// Codex shim's own `SessionStart` (the route it names, never an installed
/// hook whose command echoes its own `{}`).
pub(super) fn applies(
    source: &str,
    native_event: &str,
    getenv: impl Fn(&str) -> Option<std::ffi::OsString>,
) -> bool {
    source == "codex"
        && native_event == "SessionStart"
        && getenv(HOOK_ROUTE_ENV).is_some_and(|value| value == "launch")
}

/// Reads the place of `terminal` from the session at `socket`, on one
/// connection. Only the terminal is required; the rest is filled as far as
/// the session answers.
pub(crate) fn read(socket: &Path, terminal: &str) -> Place {
    let deadline = answer_deadline::within(DEADLINE);
    // One connection for the whole read. When the session does not take it,
    // or a request on it gets no answer, each later record is not known.
    let mut connection = inbox::Connection::open(socket, deadline).ok();
    let mut request = |operation: &str, params: Value| {
        connection.as_mut()?.request(operation, params, false).ok()
    };
    let text = |record: &Option<Value>, key: &str| {
        record
            .as_ref()
            .and_then(|record| record.get(key))
            .and_then(Value::as_str)
            .map(str::to_owned)
    };
    let mut place = Place { terminal: terminal.to_owned(), ..Place::default() };
    let session = request("session.get", json!({}));
    place.session_name = text(&session, "name");
    place.session_id = text(&session, "id");
    let terminal_record = request("terminal.get", json!({"terminal": terminal}));
    let Some(tab) = text(&terminal_record, "tab_id") else { return place };
    let tab_record = request("tab.get", json!({"tab": tab}));
    place.tab = Some(tab);
    let Some(pane) = text(&tab_record, "pane_id") else { return place };
    let pane_record = request("pane.get", json!({"pane": pane}));
    place.pane = Some(pane);
    let Some(screen) = text(&pane_record, "screen_id") else { return place };
    let screen_record = request("screen.get", json!({"screen": screen}));
    place.screen = Some(screen);
    let Some(workspace) = text(&screen_record, "workspace_id") else { return place };
    let workspace_record = request("workspace.get", json!({"workspace": workspace}));
    place.workspace_name = text(&workspace_record, "name");
    place.workspace = Some(workspace);
    place
}

/// The context text for `place`.
pub(crate) fn text(place: &Place) -> String {
    let id = |value: &Option<String>| value.as_deref().unwrap_or("unknown").to_owned();
    let session = match (&place.session_name, &place.session_id) {
        (Some(name), Some(id)) => format!("`{name}` ({id})"),
        (Some(name), None) => format!("`{name}`"),
        (None, Some(id)) => id.clone(),
        (None, None) => "unknown".to_owned(),
    };
    let workspace = match &place.workspace_name {
        Some(name) if !name.is_empty() => format!("{} (\"{name}\")", id(&place.workspace)),
        _ => id(&place.workspace),
    };
    // `"$CMUX_TUI_CLI"` only when the pane set it to an absolute path; else
    // it runs `""` there, and `cmux` is the one to run.
    let (cmux, own) = match &place.cli {
        Some(path) => (
            "\"$CMUX_TUI_CLI\"",
            format!(
                "Run this session's own cmux as `\"$CMUX_TUI_CLI\"` ({path}); a `cmux` on PATH \
                 can be another, older build."
            ),
        ),
        None => ("cmux", "Run cmux as `cmux`.".to_owned()),
    };
    format!(
        "cmux: you run in a cmux terminal (a cmux-tui pane). Session {session}; workspace \
         {workspace}; screen {}; pane {}; tab {}; terminal {}.\n\
         {own} `current` names your own pane, not the one the person looks at. Do not move the \
         person's focus, type into your own terminal, or close panes you did not open.\n\
         - `{cmux} --json identify`: check your live session, workspace, pane, and terminal ids.\n\
         - `{cmux} agent list`: list other agents in this session on demand when you need to \
         contact one.\n\
         - `{cmux} terminal NAME send --text '...' --wait idle`: message an agent of this \
         session (Claude Code's SendMessage and other cross-session tools do not reach them and \
         can reach another person's session).\n\
         - `{cmux} terminal current screen read`: if the person reports a warning missing from \
         your tool output, read your pane. A hook can fail even when the command succeeds.\n\
         - Save finished local pages and reports with `{cmux} --json artifact create --file PATH`. \
         In your reply, use the returned `link` as a Markdown link, or give `artifact.id` if absent.\n\
         - `{cmux} skill show`: full agent guide (identity, targeting, `terminal send --wait`, \
         `screen wait`, reads, errors, cleanup).",
        id(&place.screen),
        id(&place.pane),
        id(&place.tab),
        place.terminal,
    )
}

/// The `SessionStart` hook output that adds `text` to the model's context;
/// the empty object without one.
pub(crate) fn output(text: Option<&str>) -> Value {
    match text {
        Some(text) => json!({
            "hookSpecificOutput": {
                "hookEventName": "SessionStart",
                "additionalContext": text,
            }
        }),
        None => json!({}),
    }
}

/// Prints the context for the caller `terminal` of the session at `socket`
/// as the hook's one JSON object (the empty object outside a terminal).
pub(crate) fn print(socket: &Path, terminal: Option<&str>) {
    let cli = env::var("CMUX_TUI_CLI")
        .ok()
        .filter(|path| Path::new(path).is_absolute() && !path.contains(['\n', '\r']));
    let text = terminal
        .filter(|terminal| terminal.starts_with("term_"))
        .map(|terminal| text(&Place { cli: cli.clone(), ..read(socket, terminal) }));
    let output = output(text.as_deref());
    answer_deadline::answer(|| {
        let mut stdout = io::stdout().lock();
        let _ = writeln!(stdout, "{output}");
        let _ = stdout.flush();
    });
}

#[cfg(test)]
#[path = "session_context_tests.rs"]
mod tests;
