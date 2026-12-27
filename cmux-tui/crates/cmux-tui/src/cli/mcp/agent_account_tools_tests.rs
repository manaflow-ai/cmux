use super::*;

#[test]
fn descriptors_are_well_formed_and_listed_in_first_party_catalog() {
    let tools = descriptors();
    assert_eq!(tools.len(), 2);
    for tool in &tools {
        assert_eq!(tool["inputSchema"]["additionalProperties"], false);
        assert!(tool["description"].as_str().unwrap().len() > 20);
    }
    let accounts = tools.iter().find(|t| t["name"] == ACCOUNTS).expect("agent_accounts");
    assert_eq!(accounts["annotations"]["readOnlyHint"], true);
    assert_eq!(accounts["annotations"]["destructiveHint"], false);

    let switch = tools.iter().find(|t| t["name"] == SWITCH_ACCOUNT).expect("agent_switch_account");
    assert_eq!(switch["annotations"]["readOnlyHint"], false);
    assert_eq!(switch["annotations"]["destructiveHint"], false);
    assert_eq!(switch["inputSchema"]["required"], json!(["to"]));

    let first_party = crate::cli::mcp::tool_list::first_party();
    assert!(first_party.iter().any(|t| t["name"] == ACCOUNTS));
    assert!(first_party.iter().any(|t| t["name"] == SWITCH_ACCOUNT));
}

#[test]
fn parse_accounts_args_validates_fields() {
    let ok = parse_accounts_args(
        &serde_json::from_value::<Map<String, Value>>(json!({
            "family": "antigravity",
            "usage": true,
            "cached": true,
            "session": "leo-home/s-1"
        }))
        .unwrap(),
    )
    .unwrap();
    assert_eq!(ok.family.as_deref(), Some("antigravity"));
    assert!(ok.usage);
    assert!(ok.cached);
    assert_eq!(ok.session.as_deref(), Some("leo-home/s-1"));

    let cached_without_usage = parse_accounts_args(
        &serde_json::from_value::<Map<String, Value>>(json!({"cached": true})).unwrap(),
    );
    assert!(cached_without_usage.is_err());

    let unknown = parse_accounts_args(
        &serde_json::from_value::<Map<String, Value>>(json!({"bogus": 1})).unwrap(),
    );
    assert!(unknown.is_err());
}

#[test]
fn parse_switch_args_accepts_single_multi_and_batch_and_rejects_empty_target() {
    let single = parse_switch_args(
        &serde_json::from_value::<Map<String, Value>>(json!({
            "session": "s-1",
            "to": "work@cmux.dev",
            "replace_tab": true,
            "wake": true,
            "wake_prompt": "Resume task"
        }))
        .unwrap(),
    )
    .unwrap();
    assert_eq!(single.sessions, vec!["s-1".to_owned()]);
    assert_eq!(single.to, "work@cmux.dev");
    assert!(single.replace_tab);
    assert!(single.wake);
    assert_eq!(single.wake_prompt.as_deref(), Some("Resume task"));

    let batch = parse_switch_args(
        &serde_json::from_value::<Map<String, Value>>(json!({
            "to": "antigravity-2",
            "from": "antigravity-1",
            "only_quota_blocked": true
        }))
        .unwrap(),
    )
    .unwrap();
    assert!(batch.sessions.is_empty());
    assert_eq!(batch.from.as_deref(), Some("antigravity-1"));
    assert!(batch.only_quota_blocked);

    // Neither sessions nor batch filter is rejected.
    let no_selection = parse_switch_args(
        &serde_json::from_value::<Map<String, Value>>(json!({"to": "antigravity-2"})).unwrap(),
    );
    assert!(no_selection.is_err());

    // wake_prompt without wake is rejected.
    let bad_wake = parse_switch_args(
        &serde_json::from_value::<Map<String, Value>>(json!({
            "session": "s-1",
            "to": "antigravity-2",
            "wake_prompt": "hi"
        }))
        .unwrap(),
    );
    assert!(bad_wake.is_err());
}

#[cfg(unix)]
#[test]
fn backend_tab_ops_opens_in_background_and_closes_via_tab_close() {
    use std::cell::RefCell;

    use acpmux::cli::switch_account::TabOps as _;

    use crate::cli::mcp::{CallFailure, FailureKind, Prefix};

    struct StubBackend {
        app_calls: RefCell<Vec<(String, Value)>>,
        resource_calls: RefCell<Vec<RequestPlan>>,
    }

    impl Backend for StubBackend {
        fn resource(
            &self,
            _session: Option<&str>,
            plan: RequestPlan,
            _prefixes: &[Prefix],
        ) -> Result<Value, CallFailure> {
            self.resource_calls.borrow_mut().push(plan);
            Ok(json!({"closed": true}))
        }

        fn app(
            &self,
            method: &str,
            params: Value,
            _timeout: Duration,
            _idempotency_key: Option<&str>,
            _mutation: bool,
        ) -> Result<Value, CallFailure> {
            self.app_calls.borrow_mut().push((method.to_owned(), params));
            if method == "snapshot.get" {
                Ok(json!({
                    "topology": {
                        "workspaces": [{
                            "id": "ws_1",
                            "panes": [{
                                "id": "pane_7",
                                "tabs": [
                                    {"id": "tab_old", "kind": "conversation", "agent_session": "acp:s-agy-1"}
                                ]
                            }]
                        }]
                    }
                }))
            } else {
                Ok(json!({"tab_id": "tab_new"}))
            }
        }

        fn browser(
            &self,
            _request: crate::cli::mcp::browser_tools::Request,
            _mutation: bool,
        ) -> Result<Value, CallFailure> {
            Err(CallFailure::local(FailureKind::NotRun, "unsupported", "unused"))
        }

        fn session_events(
            &self,
            _session: Option<&str>,
            _cursor: Option<&Value>,
            _deadline: std::time::Instant,
            _tick: Duration,
            _on_wake: &mut dyn FnMut(Option<&Value>) -> bool,
        ) -> Result<(), CallFailure> {
            Ok(())
        }
    }

    let backend = StubBackend {
        app_calls: RefCell::new(Vec::new()),
        resource_calls: RefCell::new(Vec::new()),
    };
    let ops = BackendTabOps { backend: &backend };

    let tabs = ops.conversation_tabs().unwrap();
    assert_eq!(tabs.len(), 1);
    assert_eq!(tabs[0].tab_id, "tab_old");
    assert_eq!(tabs[0].pane_id.as_deref(), Some("pane_7"));
    assert_eq!(tabs[0].session_id, "s-agy-1");

    let opened = ops.open_session_tab("s-agy-2", "pane_7", Some("leo-home")).unwrap();
    assert_eq!(opened.as_deref(), Some("tab_new"));
    let app_calls = backend.app_calls.borrow();
    assert_eq!(app_calls[1].0, "action.run");
    assert_eq!(app_calls[1].1["action"], "agent.openSessionTab");
    assert_eq!(app_calls[1].1["target"], "pane:pane_7");
    assert_eq!(app_calls[1].1["background"], true);
    assert_eq!(app_calls[1].1["args"]["session"], "s-agy-2");
    assert_eq!(app_calls[1].1["args"]["host"], "leo-home");

    ops.close_tab("tab_old").unwrap();
    let res_calls = backend.resource_calls.borrow();
    assert_eq!(res_calls.len(), 1);
    assert_eq!(res_calls[0].operation.name().ok().as_deref(), Some("tab.close"));
    assert_eq!(res_calls[0].params["tab"], "tab_old");
}

#[test]
fn cmux_agent_routes_accounts_and_switch_account_through_acpmux() {
    for verb in ["accounts", "switch-account"] {
        let args = vec!["agent".to_owned(), "--json".to_owned(), verb.to_owned()];
        assert!(crate::cli::agent_engine_requested(&args), "{verb}");
    }
    let help = match crate::cli::parse(
        &["help".to_owned(), "agent".to_owned()],
        crate::cli::Surface::Cmux,
    )
    .expect("agent help")
    {
        crate::cli::ParsedCommand::Help(text) => text,
        _ => panic!("expected agent help"),
    };
    assert!(help.contains("agent accounts"));
    assert!(help.contains("agent switch-account"));
}
