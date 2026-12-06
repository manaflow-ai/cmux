//! Where a call that names no place acts: the caller's own place for
//! `current` and `focused` ([`super::caller_scope`]), and beside the
//! caller's chat for a new terminal or link ([`crate::cli::beside`]).

use std::borrow::Cow;

use serde_json::{Map, Value, json};

use super::transport::{self, CallFailure, FailureKind};
use super::{
    Backend, Server, caller_scope, envelope, failure_result, success, tool_error, v2_tools,
};
use cmux_json::JsonSet as _;

/// The app's `system.identify` answer, whose `caller` names the chat's
/// workspace, screen, pane and tab and whose `beside` names the column
/// right of it; `None` when the environment names no caller (a client
/// outside a cmux chat or terminal).
pub(super) fn app_identity(global: &crate::cli::GlobalArgs) -> Result<Option<Value>, CallFailure> {
    if crate::cli::app::caller_from(|key| std::env::var(key).ok()).is_none() {
        return Ok(None);
    }
    let timeout = crate::cli::app::READ_TIMEOUT;
    transport::app_method(global, "system.identify", json!({}), timeout, None, false).map(Some)
}

/// What the person looks at: the app's focus from `snapshot.get` (its
/// window, workspace, pane and tab ids).
pub(super) fn app_focus(global: &crate::cli::GlobalArgs) -> Result<Option<Value>, CallFailure> {
    let timeout = crate::cli::app::READ_TIMEOUT;
    let snapshot = transport::app_method(global, "snapshot.get", json!({}), timeout, None, false)?;
    Ok(snapshot.get("topology").and_then(|topology| topology.get("focus")).cloned())
}

impl<B: Backend> Server<B> {
    /// A terminal tab or web link that names no place goes beside the
    /// caller's chat, in its own workspace ([`super::beside`]): the column
    /// right of the chat takes it, and with none a split makes one (that
    /// split's answer is the `Err`, the call's result). A client the app
    /// does not place keeps the daemon's default.
    pub(super) fn place_beside<'a>(
        &self,
        tool: &v2_tools::V2Tool,
        arguments: &'a Map<String, Value>,
    ) -> Result<Cow<'a, Map<String, Value>>, Value> {
        let terminal = tool.wire == "tab.create_terminal";
        let open_url = tool.wire == "workspace.open_url";
        // `pane: "current"` would put the terminal over this chat's own pane; models write
        // it by reflex for "on my right" (tests/tool-evals r13a: GPT 6 Astra and 6.1 Sol in
        // 8 samples, after the sheet said no pane). It goes beside the chat like no pane;
        // the chat's own pane by its id still works.
        // `workspace: "current"` too, which models write beside it; any other parent stays.
        let current = |key: &str| arguments.get(key).and_then(Value::as_str) == Some("current");
        let own_pane = terminal
            && current("pane")
            && crate::cli::beside::PARENTS.iter().all(|key| {
                *key == "pane"
                    || !arguments.contains_key(*key)
                    || (*key == "workspace" && current(key))
            });
        let unplaced = if own_pane {
            let mut without = arguments.clone();
            without.remove("pane");
            without.remove("workspace");
            Cow::Owned(without)
        } else {
            Cow::Borrowed(arguments)
        };
        if !(terminal || open_url)
            || arguments.contains_key("session")
            || !crate::cli::beside::names_no_place(&unplaced)
        {
            return Ok(Cow::Borrowed(arguments));
        }
        let identity = match self.backend.identity() {
            Ok(identity) => identity,
            // No app: a terminal still goes beside the chat, from the
            // daemon's own layout. A link keeps the daemon's
            // `workspace.open_url`, since `browser.open_split` needs the app.
            Err(_) if terminal => self.daemon_identity(),
            Err(_) => None,
        };
        let Some(placement) =
            identity.and_then(|identity| crate::cli::beside::placement(&identity))
        else {
            return Ok(Cow::Borrowed(arguments));
        };
        if open_url {
            return Err(self.open_beside(&unplaced));
        }
        let mut with_place = Map::clone(&unplaced);
        match placement {
            crate::cli::beside::Placement::Pane { workspace, pane } => {
                if let Some(after) = self.terminal_anchor(&unplaced, &workspace, &pane) {
                    with_place.insert("after".into(), json!(after));
                }
                with_place.insert("workspace".into(), json!(workspace));
                with_place.insert("pane".into(), json!(pane));
            }
            crate::cli::beside::Placement::NewColumn { workspace, chat_pane } => {
                let split = crate::cli::beside::split_params(&unplaced, &workspace, &chat_pane);
                return Err(self.split_for(&unplaced, &workspace, split));
            }
            crate::cli::beside::Placement::SplitBelow { workspace, pane } => {
                let split = crate::cli::beside::split_below_params(&unplaced, &workspace, &pane);
                return Err(self.split_for(&unplaced, &workspace, split));
            }
        }
        Ok(Cow::Owned(with_place))
    }

    /// A link an agent opens with no workspace: the app's `browser.open_split`
    /// (the path `cmux open URL` takes), whose `beside_caller` rule puts the
    /// page in the column right of the chat, or a new column there. The
    /// daemon's `workspace.open_url` would open it in Home, or, with the
    /// workspace named, in the chat's own pane when the chat is not docked.
    fn open_beside(&self, arguments: &Map<String, Value>) -> Value {
        let key = arguments.get("idempotency_key").and_then(Value::as_str);
        let mut params =
            json!({"url": arguments.get("url").cloned().unwrap_or(Value::Null), "focus": false});
        if let Some(key) = key {
            params.set("idempotency_key", json!(key));
        }
        let timeout = crate::cli::app::waiting_run_timeout("openBrowser");
        match self.backend.app("browser.open_split", params, timeout, key, true) {
            Ok(value) => success(value, true),
            Err(failure) => failure_result(failure),
        }
    }

    /// The terminal a `tab_create_terminal` asked for, opened by `split` (a
    /// new column right of the chat, or a pane below the column's lone pane
    /// of another kind), then given its name.
    fn split_for(
        &self,
        arguments: &Map<String, Value>,
        workspace: &str,
        mut split: Map<String, Value>,
    ) -> Value {
        let key = arguments.get("idempotency_key").and_then(Value::as_str);
        if let Some(key) = key {
            split.insert("idempotency_key".into(), json!(format!("{key}-beside")));
        }
        let Some(tool) = v2_tools::find("pane_split") else {
            return tool_error(envelope(
                v2_tools::invalid("pane_split is unavailable"),
                "not_run",
                None,
            ));
        };
        let result = self.call_v2(tool, &split);
        if result["isError"] == true {
            return result;
        }
        // A change answers `{revision, value}`; `value` is the created path.
        let answer = &result["structuredContent"];
        let created = if answer["value"].is_object() { &answer["value"] } else { answer };
        if let Some(mut rename) = crate::cli::beside::rename_params(arguments, workspace, created) {
            rename.remove("machine");
            if let Some(key) = key {
                rename.insert("idempotency_key".into(), json!(format!("{key}-name")));
            }
            // The terminal exists either way; a missing rename tool leaves it unnamed.
            if let Some(tool) = v2_tools::find("tab_rename") {
                let renamed = self.call_v2(tool, &rename);
                if renamed["isError"] == true {
                    return renamed;
                }
            }
        }
        result
    }

    /// Puts the caller's own ids in place of `current` selectors and the
    /// app's focus in place of `focused` ([`caller_scope`]). A call to
    /// another session than the server's has neither there.
    pub(super) fn place_caller(
        &self,
        call: &mut v2_tools::CallPlan,
    ) -> Result<caller_scope::Applied, Value> {
        let Some(params) = call.plan.params.as_object_mut() else {
            return Ok(caller_scope::Applied::default());
        };
        if call.session.is_some() {
            return Ok(caller_scope::Applied::default());
        }
        // A `current` browser is the one nearest the caller (#26648). A bare
        // `browser: current` that the app cannot place keeps the daemon's chain,
        // as before; a `current` level still needs the caller.
        let browser = crate::cli::caller_browser::wants(params);
        if browser
            && !caller_scope::wants_caller(params)
            && let Ok(Some(identity)) = self.backend.identity()
            && identity.get("caller").is_some_and(caller_scope::is_placed)
        {
            crate::cli::caller_browser::apply(params, &identity)?;
        }
        let caller = if caller_scope::wants_caller(params) {
            match self.backend.identity() {
                // The app answers an agent session it has no chat for
                // with `found: false` and no workspace.
                Ok(Some(identity)) => {
                    let caller = identity.get("caller").cloned().unwrap_or(Value::Null);
                    if !caller_scope::is_placed(&caller) {
                        return Err(caller_scope::unresolved("the app does not know this chat"));
                    }
                    if browser {
                        crate::cli::caller_browser::apply(params, &identity)?;
                    }
                    Some(caller)
                }
                Ok(None) => None,
                // No app (a cmux TUI or Cloud session): the daemon knows the
                // caller's terminal, as it does for the CLI (resolve.rs
                // `caller_path_of`).
                Err(failure) => match self.daemon_caller() {
                    Some(caller) => Some(caller),
                    None => {
                        let message = failure
                            .error
                            .get("message")
                            .and_then(Value::as_str)
                            .unwrap_or("no answer");
                        return Err(caller_scope::unresolved(message));
                    }
                },
            }
        } else {
            None
        };
        // An app that cannot say what is in front leaves the daemon's
        // `current`, its active object.
        let focus = caller_scope::wants_focus(params)
            .then(|| self.backend.focus().ok().flatten())
            .flatten();
        Ok(caller_scope::apply_tracked(params, caller.as_ref(), focus.as_ref()))
    }

    /// Runs a planned v2 daemon call, self-healing once if a `"current"`-substituted selector is
    /// rejected as `not_found`.
    pub(super) fn run_v2_resource(
        &self,
        tool: &v2_tools::V2Tool,
        arguments: &Map<String, Value>,
        call: v2_tools::CallPlan,
        applied: &caller_scope::Applied,
        plain_history: bool,
    ) -> Result<Value, CallFailure> {
        let session = call.session.clone();
        let key = call.plan.idempotency_key.clone();
        match self.backend.resource(call.session.as_deref(), call.plan, &call.prefixes) {
            Ok(value) => Ok(value),
            Err(failure)
                if failure.kind == FailureKind::Rejected
                    && session.is_none()
                    && !applied.current_substitutions.is_empty() =>
            {
                self.heal_stale_current(
                    tool,
                    arguments,
                    applied,
                    plain_history,
                    key.as_deref(),
                    failure,
                )
            }
            Err(failure) => Err(failure),
        }
    }

    /// When a `"current"`-substituted selector (`pane`, `screen`, `tab`, or `workspace`) is
    /// rejected as `not_found` by the daemon (no mutation ran), tries once to self-heal:
    /// 1. Refreshes `system.identify` and retries if the app now reports a different id.
    /// 2. Tries authoritative `daemon_caller()` (terminal lookup via `CMUX_TUI_TERMINAL_ID`).
    /// 3. For an explicit allowlist of safe read-only / additive layout operations on `pane` or
    ///    `screen` (never destructive or tab-targeted mutations), falls back to the caller
    ///    workspace's live daemon list (`pane_list` / `screen_list`).
    /// If healing still cannot resolve a live target, rewrites the opaque error to explain that
    /// `current` was stale and what to pass instead.
    fn heal_stale_current(
        &self,
        tool: &v2_tools::V2Tool,
        arguments: &Map<String, Value>,
        applied: &caller_scope::Applied,
        plain_history: bool,
        idempotency_key: Option<&str>,
        failure: CallFailure,
    ) -> Result<Value, CallFailure> {
        let Some((initial_field, stale_id)) =
            caller_scope::matched_stale_current(applied, &failure.error)
        else {
            return Err(failure);
        };
        let mut field = initial_field;
        let stale_id = stale_id.to_owned();
        let rewrite = |failed: CallFailure, target_field: &str, stale: &str| CallFailure {
            kind: FailureKind::Rejected,
            error: caller_scope::stale_current_error(target_field, stale, &failed.error),
            idempotency_key: failed.idempotency_key,
        };
        let send_with_caller =
            |caller: Value,
             identity: Option<&Value>,
             target_field: &str,
             avoid: &[&str]|
             -> Option<(caller_scope::Applied, Result<Value, CallFailure>)> {
                let mut retry = tool.plan(arguments).ok()?;
                if let Some(key) = idempotency_key {
                    retry.plan.idempotency_key = Some(key.to_owned());
                }
                let params = retry.plan.params.as_object_mut()?;
                if crate::cli::caller_browser::wants(params)
                    && let Some(identity) = identity
                    && crate::cli::caller_browser::apply(params, identity).is_err()
                {
                    return None;
                }
                let focus = caller_scope::wants_focus(params)
                    .then(|| self.backend.focus().ok().flatten())
                    .flatten();
                let retry_applied =
                    caller_scope::apply_tracked(params, Some(&caller), focus.as_ref());
                let next_id = params.get(target_field).and_then(Value::as_str)?;
                if next_id == "current" || avoid.contains(&next_id) {
                    return None;
                }
                if plain_history {
                    params.insert("styled".into(), json!(false));
                }
                let answer =
                    self.backend.resource(retry.session.as_deref(), retry.plan, &retry.prefixes);
                Some((retry_applied, answer))
            };

        let mut last_failure = failure;
        let mut last_stale = stale_id.clone();

        // Step 1: refresh caller identity from the app (`system.identify` with `after: "sync"`).
        if let Ok(Some(identity)) = self.backend.identity()
            && let Some(caller) =
                identity.get("caller").filter(|caller| caller_scope::is_placed(caller))
            && let Some((retry_applied, answer)) =
                send_with_caller(caller.clone(), Some(&identity), field, &[&stale_id])
        {
            match answer {
                Ok(value) => return Ok(value),
                Err(retry_failure) if retry_failure.kind == FailureKind::Rejected => {
                    if let Some((retry_field, retry_stale)) =
                        caller_scope::matched_stale_current(&retry_applied, &retry_failure.error)
                    {
                        field = retry_field;
                        last_stale = retry_stale.to_owned();
                        last_failure = retry_failure;
                    } else {
                        return Err(retry_failure);
                    }
                }
                Err(other) => return Err(other),
            }
        }

        // Step 2a: authoritative terminal-backed caller lookup from the live daemon (when running
        // in a terminal with `CMUX_TUI_TERMINAL_ID`).
        let avoid = [stale_id.as_str(), last_stale.as_str()];
        if let Some(caller) = self.daemon_caller()
            && caller.get(field).and_then(Value::as_str).is_some_and(|id| !avoid.contains(&id))
            && let Some((retry_applied, answer)) = send_with_caller(caller, None, field, &avoid)
        {
            match answer {
                Ok(value) => return Ok(value),
                Err(retry_failure) if retry_failure.kind == FailureKind::Rejected => {
                    if let Some((retry_field, retry_stale)) =
                        caller_scope::matched_stale_current(&retry_applied, &retry_failure.error)
                    {
                        field = retry_field;
                        last_stale = retry_stale.to_owned();
                        last_failure = retry_failure;
                    } else {
                        return Err(retry_failure);
                    }
                }
                Err(other) => return Err(other),
            }
        }

        // Step 2b: for an explicit allowlist of safe read-only / additive layout ops on `pane` or
        // `screen` (never destructive ops or mutations with `tab: "current"`), fall back to the
        // caller workspace's live daemon pane/screen list.
        let has_current_tab = arguments.get("tab").and_then(Value::as_str) == Some("current");
        if !has_current_tab && allows_workspace_fallback(tool.wire, field) {
            let avoid = [stale_id.as_str(), last_stale.as_str()];
            if let Some(caller) = self.live_workspace_fallback(applied, field, &avoid)
                && let Some((retry_applied, answer)) = send_with_caller(caller, None, field, &avoid)
            {
                return match answer {
                    Ok(value) => Ok(value),
                    Err(retry_failure) if retry_failure.kind == FailureKind::Rejected => {
                        if let Some((retry_field, retry_stale)) =
                            caller_scope::matched_stale_current(
                                &retry_applied,
                                &retry_failure.error,
                            )
                        {
                            Err(rewrite(retry_failure, retry_field, retry_stale))
                        } else {
                            Err(retry_failure)
                        }
                    }
                    Err(other) => Err(other),
                };
            }
        }

        Err(rewrite(last_failure, field, &last_stale))
    }

    /// Resolves a live `pane` or `screen` strictly inside the caller's own workspace from the
    /// daemon directly (`pane_list` / `screen_list`).
    fn live_workspace_fallback(
        &self,
        applied: &caller_scope::Applied,
        field: &str,
        avoid: &[&str],
    ) -> Option<Value> {
        let workspace = applied.caller_workspace.as_deref()?;
        let list_tool = match field {
            "pane" => v2_tools::find("pane_list")?,
            "screen" => v2_tools::find("screen_list")?,
            _ => return None,
        };
        let mut list_args = Map::new();
        list_args.insert("workspace".into(), json!(workspace));
        list_args.insert("limit".into(), json!(500));
        let call = list_tool.plan(&list_args).ok()?;
        let answer = self.backend.resource(None, call.plan, &call.prefixes).ok()?;
        let items = answer.get("items").and_then(Value::as_array).or_else(|| answer.as_array())?;
        let live = items
            .iter()
            .filter(|item| {
                item.get("id").and_then(Value::as_str).is_some_and(|id| !avoid.contains(&id))
            })
            .collect::<Vec<_>>();
        let chosen = live
            .iter()
            .find(|item| {
                item.get("focused").and_then(Value::as_bool) == Some(true)
                    || item.get("active").and_then(Value::as_bool) == Some(true)
            })
            .or_else(|| live.first())?;
        let live_id = chosen.get("id")?.as_str()?;
        let mut caller = Map::new();
        caller.insert("workspace".into(), json!(workspace));
        caller.insert(field.into(), json!(live_id));
        if field == "pane"
            && let Some(screen) =
                chosen.get("screen_id").or_else(|| chosen.get("screen")).and_then(Value::as_str)
        {
            caller.insert("screen".into(), json!(screen));
        }
        Some(Value::Object(caller))
    }

    /// A `tab_move` that names its destination pane but not that pane's screen and
    /// workspace, or no index, gets them: a pane is in one screen of one workspace, and a
    /// moved tab goes last (the daemon clamps an index past the end). Agents looked the
    /// move up in the docs and then the pane's parents before every move (tests/tool-evals
    /// r13d: 2 to 3 steps). Only the destination workspace named: its active screen and
    /// pane (`current` under a named workspace is its active child, not the caller's).
    pub(super) fn tab_move_destination<'a>(
        &self,
        tool: &v2_tools::V2Tool,
        arguments: &'a Map<String, Value>,
    ) -> Result<Cow<'a, Map<String, Value>>, Value> {
        let keys = ["destination_workspace", "destination_screen", "destination_pane", "index"];
        if tool.wire != "tab.move" || keys.iter().all(|key| arguments.contains_key(*key)) {
            return Ok(Cow::Borrowed(arguments));
        }
        let mut filled = arguments.clone();
        filled.entry("index").or_insert(json!(u32::MAX));
        if !filled.contains_key("destination_pane") {
            if let Some(workspace) = filled.get("destination_workspace").cloned() {
                // A workspace made with no content has no pane to take the tab: say so,
                // where the daemon answered "no current screen" (tests/tool-evals r14a:
                // GPT 6 Astra spent 3 steps after it).
                let mut list = Map::new();
                if let Some(session) = arguments.get("session") {
                    list.insert("session".into(), session.clone());
                }
                list.insert("workspace".into(), workspace);
                list.insert("limit".into(), json!(1));
                let panes = self.read(v2_tools::find("pane_list"), &list)?;
                if panes.get("items").and_then(Value::as_array).is_some_and(Vec::is_empty) {
                    return Err(tool_error(envelope(
                        v2_tools::invalid(
                            "tab_move: that workspace has no pane to take the tab (it was \
                             made empty); pane_create {workspace} makes one, then pass its \
                             destination_pane",
                        ),
                        "not_run",
                        None,
                    )));
                }
                filled.entry("destination_screen").or_insert(json!("current"));
                filled.insert("destination_pane".into(), json!("current"));
            }
            return Ok(Cow::Owned(filled));
        }
        if filled.contains_key("destination_screen") && filled.contains_key("destination_workspace")
        {
            return Ok(Cow::Owned(filled));
        }
        // The lookups run in the move's session: the call's, else the one the tab names.
        let session = arguments.get("session").cloned().or_else(|| {
            let tab = arguments.get("tab").and_then(Value::as_str)?;
            Some(json!(tab.rsplit_once(':')?.0))
        });
        let scope = |id: &str, value: &Value| {
            let mut lookup = Map::new();
            if let Some(session) = &session {
                lookup.insert("session".into(), session.clone());
            }
            lookup.insert(id.into(), value.clone());
            lookup
        };
        let pane = filled.get("destination_pane").cloned().unwrap_or(Value::Null);
        let record = self.read(v2_tools::find("pane_get"), &scope("pane", &pane))?;
        let (Some(id), Some(screen)) =
            (record.get("id").cloned(), record.get("screen_id").cloned())
        else {
            return Ok(Cow::Borrowed(arguments));
        };
        // The pane's own id: a destination field is sent as written, so `current`, a
        // prefix or `<session>:` would reach the daemon unresolved.
        filled.insert("destination_pane".into(), id);
        if !filled.contains_key("destination_workspace") {
            let record = self.read(v2_tools::find("screen_get"), &scope("screen", &screen))?;
            let Some(workspace) = record.get("workspace_id").cloned() else {
                return Ok(Cow::Borrowed(arguments));
            };
            filled.insert("destination_workspace".into(), workspace);
        }
        filled.entry("destination_screen").or_insert(screen);
        Ok(Cow::Owned(filled))
    }

    /// One read through the same path as a direct call (`current`, prefixes and the
    /// `<session>:` qualifier resolve as there): its record, or the failed call's answer.
    pub(super) fn read(
        &self,
        tool: Option<&v2_tools::V2Tool>,
        arguments: &Map<String, Value>,
    ) -> Result<Value, Value> {
        let Some(tool) = tool else {
            return Err(tool_error(envelope(
                v2_tools::invalid("a lookup tool is unavailable"),
                "not_run",
                None,
            )));
        };
        let answer = self.call_v2(tool, arguments);
        if answer.get("isError").and_then(Value::as_bool) == Some(true) {
            return Err(answer);
        }
        let record = answer.get("structuredContent").cloned().unwrap_or(Value::Null);
        Ok(record.get("value").cloned().unwrap_or(record))
    }

    /// The tab an agent's `tab_create_terminal` placed in `pane` goes right
    /// after, as `cmux tab create terminal` does ([`crate::cli::beside::anchor_tab`]):
    /// its latest tab there, else the selected one (Leo, ask-cc97b9bb08: "it'd
    /// be nice if you could literally open the tab right after your existing
    /// tab"). `None` from a daemon without `tab-create-terminal-after-v1`, which
    /// would refuse the field, or an empty pane: the strip's end.
    fn terminal_anchor(
        &self,
        create: &Map<String, Value>,
        workspace: &str,
        pane: &str,
    ) -> Option<String> {
        let identity = self.backend.daemon(json!({"cmd": "identify"})).ok()?;
        let capabilities = crate::session::parse_identity_capabilities(&identity).ok()?;
        if !capabilities.contains(cmux_tui_core::server::TAB_CREATE_TERMINAL_AFTER_CAPABILITY) {
            return None;
        }
        let list = crate::cli::beside::pane_tabs_params(create, workspace, pane);
        let call = v2_tools::find("tab_list")?.plan(&list).ok()?;
        let tabs = self.backend.resource(None, call.plan, &call.prefixes).ok()?;
        crate::cli::beside::anchor_tab(&tabs, crate::cli::wire::agent_session().as_deref())
    }

    /// The app's `system.identify` answer built from the session daemon
    /// alone, for a session no app owns: the caller ([`Self::daemon_caller`])
    /// and, as `beside`, the pane right of the caller's. A terminal with no
    /// place then goes beside the chat, as with the app, not into the chat's
    /// own pane.
    fn daemon_identity(&self) -> Option<Value> {
        let caller = self.daemon_caller()?;
        let pane = caller.get("pane")?.as_str()?;
        let tool = v2_tools::find("pane_neighbor_get")?;
        let mut arguments = Map::new();
        arguments.insert("pane".into(), json!(pane));
        arguments.insert("direction".into(), json!("right"));
        let call = tool.plan(&arguments).ok()?;
        let answer = self.backend.resource(None, call.plan, &call.prefixes).ok()?;
        let right = answer
            .get("value")
            .unwrap_or(&answer)
            .pointer("/pane/id")
            .and_then(Value::as_str)
            .map(str::to_owned);
        Some(match right {
            Some(right) => json!({"caller": caller, "beside": {"pane": right}}),
            None => json!({"caller": caller}),
        })
    }

    /// The caller's place from the session daemon alone: the terminal in
    /// `CMUX_TUI_TERMINAL_ID` and the tab, pane, screen and workspace that
    /// hold it. `None` without that terminal or when the daemon does not
    /// place it. Without this, every `current` over MCP failed in a session
    /// no app owns, while the same CLI call worked (tests/tool-evals
    /// `no-app-current`, 2026-10-27).
    fn daemon_caller(&self) -> Option<Value> {
        let terminal = self.backend.caller_terminal()?;
        let mut caller = Map::new();
        caller.insert("terminal_id".into(), json!(terminal));
        let mut id = terminal;
        for (tool, selector, parent, level) in [
            ("terminal_get", "terminal", "tab_id", "tab"),
            ("tab_get", "tab", "pane_id", "pane"),
            ("pane_get", "pane", "screen_id", "screen"),
            ("screen_get", "screen", "workspace_id", "workspace"),
        ] {
            let tool = v2_tools::find(tool)?;
            let mut arguments = Map::new();
            arguments.insert(selector.into(), json!(id));
            let call = tool.plan(&arguments).ok()?;
            let answer = self.backend.resource(None, call.plan, &call.prefixes).ok()?;
            let record = answer.get("value").unwrap_or(&answer);
            id = record.get(parent)?.as_str()?.to_owned();
            caller.insert(level.into(), json!(id));
        }
        Some(Value::Object(caller))
    }
}

/// Explicit allowlist of read-only and additive layout operations that may fall back to the
/// caller workspace's live `pane_list` / `screen_list` when `system.identify` remains stale.
/// Destructive (`*.close`), input/signal, focus, and move operations are intentionally excluded.
fn allows_workspace_fallback(wire: &str, field: &str) -> bool {
    match field {
        "pane" => matches!(
            wire,
            "pane.get"
                | "pane.list"
                | "pane.neighbor.get"
                | "pane.tree.get"
                | "pane.split"
                | "screen.get"
                | "screen.list"
                | "screen.layout.export"
                | "tab.list"
                | "tab.create_terminal"
        ),
        "screen" => matches!(
            wire,
            "screen.get"
                | "screen.list"
                | "screen.layout.export"
                | "pane.list"
                | "pane.get"
                | "pane.neighbor.get"
                | "pane.split"
                | "tab.list"
                | "tab.create_terminal"
        ),
        _ => false,
    }
}
