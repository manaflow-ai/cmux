//! `action_history`: read-only MCP tool returning the user and agent action
//! journal (`cmux history [--since ...] [--kind ...] [--actor ...] --json`).
//!
//! Chief and subagents call this before reopening, recreating, or modifying a
//! workspace or tab so they never undo an explicit user close.

use serde_json::{Map, Value, json};

use super::{Backend, envelope, failure_result, success, tool_error, v2_tools};

pub(super) const NAME: &str = "action_history";

pub(super) fn descriptor() -> Value {
    json!({
        "name": NAME,
        "title": "Read recent user and agent cmux actions",
        "description": "Read the append-only cmux action journal (workspace/tab/pane/screen open, close, rename, move, focus, split, pin; window close; menu/shortcut commands; UI control clicks; secret-scrubbed shell commands (`terminal.command`); chat message sends (`conversation.send`); and privacy-safe typing presence without typed text). Defaults to `actor: \"user\"` (only the user's own actions inside cmux); pass `actor: \"all\"` or `actor: \"agent\"` to inspect agent/CLI/MCP actions too. Always call this before reopening or recreating a workspace or tab to check whether the user explicitly closed it.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "since": {
                    "type": "string",
                    "description": "Relative window back from now, e.g. '15m', '1h', '24h', '7d'."
                },
                "kind": {
                    "type": "string",
                    "description": "Filter by action kind: open, close, rename, move, focus, split, pin, unpin, command, click, typing, reopen."
                },
                "actor": {
                    "type": "string",
                    "description": "Filter by actor or actor_kind: user (default), all, agent, chief, cli, mcp, daemon."
                },
                "target_kind": {
                    "type": "string",
                    "description": "Filter by target_kind: workspace, tab, pane, screen, window, terminal, chat, browser, surface, control, menu, shortcut, action."
                },
                "workspace": {
                    "type": "string",
                    "description": "Filter by workspace public id (ws_...)."
                },
                "tab": {
                    "type": "string",
                    "description": "Filter by tab public id (tab_...)."
                },
                "limit": {
                    "type": "integer",
                    "minimum": 1,
                    "maximum": 1000,
                    "description": "Maximum number of newest matching actions to return (default 100)."
                }
            }
        },
        "annotations": {
            "readOnlyHint": true,
            "destructiveHint": false,
            "idempotentHint": true,
            "openWorldHint": false
        }
    })
}

pub(super) fn call(
    backend: &impl Backend,
    name: &str,
    arguments: &Map<String, Value>,
) -> Option<Value> {
    if name != NAME {
        return None;
    }
    let mut params = Map::new();
    for key in ["since", "kind", "actor", "target_kind", "workspace", "workspace_key", "tab"] {
        if let Some(value) = arguments.get(key)
            && !value.is_null()
        {
            let Some(text) = value.as_str() else {
                return Some(tool_error(envelope(
                    v2_tools::invalid(format!("action_history {key} must be a string")),
                    "not_run",
                    None,
                )));
            };
            if key == "since"
                && let Err(err) = cmux_tui_core::action_journal::parse_since_ms(
                    text,
                    cmux_tui_core::action_journal::now_unix_ms(),
                )
            {
                return Some(tool_error(envelope(v2_tools::invalid(err), "not_run", None)));
            }
            if key == "actor" && text.eq_ignore_ascii_case("all") {
                continue;
            }
            params.insert(key.to_owned(), json!(text));
        }
    }
    // Default to actor="user" when omitted so agents see only the user's own
    // actions inside cmux unless they explicitly request actor="all" or another actor.
    if !arguments.contains_key("actor") || arguments.get("actor").is_some_and(Value::is_null) {
        params.insert("actor".to_owned(), json!("user"));
    }
    if let Some(limit_val) = arguments.get("limit")
        && !limit_val.is_null()
    {
        let Some(limit) = limit_val.as_u64().filter(|n| (1..=1000).contains(n)) else {
            return Some(tool_error(envelope(
                v2_tools::invalid("action_history limit must be an integer from 1 to 1000"),
                "not_run",
                None,
            )));
        };
        params.insert("limit".to_owned(), json!(limit));
    } else {
        params.insert("limit".to_owned(), json!(100));
    }

    // Try running app first so live unflushed ring buffer records are included.
    if let Ok(value) = backend.app(
        super::super::app::action_history::APP_METHOD,
        Value::Object(params.clone()),
        super::super::app::READ_TIMEOUT,
        None,
        false,
    ) {
        return Some(success(value, false));
    }

    // Fallback to session daemon when app control socket is unavailable.
    params.insert("cmd".to_owned(), json!("action-history"));
    Some(match backend.daemon(Value::Object(params)) {
        Ok(value) => success(value, false),
        Err(failure) => failure_result(failure),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    struct StubBackend {
        app_response: Option<Value>,
        daemon_response: Option<Value>,
        last_app_params: std::sync::Mutex<Option<Value>>,
    }

    impl StubBackend {
        fn new(app_response: Option<Value>, daemon_response: Option<Value>) -> Self {
            Self { app_response, daemon_response, last_app_params: std::sync::Mutex::new(None) }
        }
    }

    impl Backend for StubBackend {
        fn resource(
            &self,
            _session: Option<&str>,
            _plan: super::super::super::command::RequestPlan,
            _prefixes: &[super::super::Prefix],
        ) -> Result<Value, super::super::CallFailure> {
            Err(super::super::CallFailure::local(
                super::super::FailureKind::NotRun,
                "unused",
                "unused",
            ))
        }

        fn daemon(&self, _request: Value) -> Result<Value, super::super::CallFailure> {
            self.daemon_response.clone().ok_or_else(|| {
                super::super::CallFailure::local(
                    super::super::FailureKind::NotRun,
                    "socket.unreachable",
                    "no daemon",
                )
            })
        }

        fn app(
            &self,
            _method: &str,
            params: Value,
            _timeout: std::time::Duration,
            _idempotency_key: Option<&str>,
            _mutation: bool,
        ) -> Result<Value, super::super::CallFailure> {
            if let Ok(mut slot) = self.last_app_params.lock() {
                *slot = Some(params);
            }
            self.app_response.clone().ok_or_else(|| {
                super::super::CallFailure::local(
                    super::super::FailureKind::NotRun,
                    "socket.unreachable",
                    "no app",
                )
            })
        }

        fn browser(
            &self,
            _request: super::super::browser_tools::Request,
            _mutation: bool,
        ) -> Result<Value, super::super::CallFailure> {
            Err(super::super::CallFailure::local(
                super::super::FailureKind::NotRun,
                "unused",
                "unused",
            ))
        }

        fn session_events(
            &self,
            _session: Option<&str>,
            _cursor: Option<&Value>,
            _deadline: std::time::Instant,
            _tick: std::time::Duration,
            _on_wake: &mut dyn FnMut(Option<&Value>) -> bool,
        ) -> Result<(), super::super::CallFailure> {
            Err(super::super::CallFailure::local(
                super::super::FailureKind::NotRun,
                "unused",
                "unused",
            ))
        }
    }

    #[test]
    fn falls_back_to_daemon_when_app_unavailable() {
        let backend = StubBackend::new(
            None,
            Some(json!({
                "total": 1,
                "entries": [{"kind": "close", "actor": "user", "workspace_id": "ws_1"}]
            })),
        );
        let mut args = Map::new();
        args.insert("since".into(), json!("1h"));
        args.insert("kind".into(), json!("close"));
        args.insert("actor".into(), json!("user"));
        let res = call(&backend, NAME, &args);
        assert!(res.is_some());
        let text = res.map(|v| v.to_string()).unwrap_or_default();
        assert!(text.contains("ws_1"));
    }

    #[test]
    fn defaults_to_user_actor_and_supports_all_override() {
        let backend = StubBackend::new(Some(json!({ "total": 0, "entries": [] })), None);
        let _ = call(&backend, NAME, &Map::new());
        let first_actor = backend
            .last_app_params
            .lock()
            .ok()
            .and_then(|g| g.clone())
            .and_then(|v| v.get("actor").and_then(Value::as_str).map(str::to_owned));
        assert_eq!(first_actor.as_deref(), Some("user"));

        let mut all_args = Map::new();
        all_args.insert("actor".into(), json!("all"));
        let _ = call(&backend, NAME, &all_args);
        let second_actor = backend
            .last_app_params
            .lock()
            .ok()
            .and_then(|g| g.clone())
            .and_then(|v| v.get("actor").cloned());
        assert!(second_actor.is_none(), "actor=all must omit actor filter");
    }

    #[test]
    fn rejects_invalid_since() {
        let backend = StubBackend::new(None, None);
        let mut args = Map::new();
        args.insert("since".into(), json!("nope"));
        let res = call(&backend, NAME, &args);
        assert!(res.is_some());
        if let Some(v) = res {
            assert_eq!(v.get("isError").and_then(Value::as_bool), Some(true));
        }
    }
}
