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
#[cfg(test)]
const DEADLINE: Duration = Duration::from_millis(1500);

/// The caller's place; a field the session did not report stays `None`.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub(crate) struct Place {
    #[cfg(test)]
    pub session_name: Option<String>,
    #[cfg(test)]
    pub session_id: Option<String>,
    #[cfg(test)]
    pub workspace: Option<String>,
    #[cfg(test)]
    pub workspace_name: Option<String>,
    #[cfg(test)]
    pub screen: Option<String>,
    #[cfg(test)]
    pub pane: Option<String>,
    #[cfg(test)]
    pub tab: Option<String>,
    #[cfg(test)]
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
#[cfg(test)]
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

/// The context text for `place`: static and cache-friendly (no per-pane IDs or behavioral steers).
pub(crate) fn text(place: &Place) -> String {
    // `"$CMUX_TUI_CLI"` only when the pane set it to an absolute path; else
    // it runs `""` there, and `cmux` is the one to run.
    let (cmux, own) = match &place.cli {
        Some(path) => (
            "\"$CMUX_TUI_CLI\"",
            format!("Use `\"$CMUX_TUI_CLI\"` ({path}) for this session's cmux CLI."),
        ),
        None => ("cmux", "Use `cmux` for this session's cmux CLI.".to_owned()),
    };
    format!(
        "cmux: you run in a cmux terminal pane (`current` names your own pane). {own} \
         Run `{cmux} --json identify` for workspace/pane/terminal ids, `{cmux} agent list` to find \
         other agents, or `{cmux} skill show` for the full CLI guide."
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
pub(crate) fn print(_socket: &Path, terminal: Option<&str>) {
    let cli = env::var("CMUX_TUI_CLI")
        .ok()
        .filter(|path| Path::new(path).is_absolute() && !path.contains(['\n', '\r']));
    let text = terminal
        .filter(|terminal| terminal.starts_with("term_"))
        .map(|_| text(&Place { cli: cli.clone(), ..Place::default() }));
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
