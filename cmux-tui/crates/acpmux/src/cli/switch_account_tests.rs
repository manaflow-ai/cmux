use std::collections::HashMap;
use std::sync::Mutex;

use super::*;
use crate::rpc::RpcError;
use serde_json::json;

struct MockTabs {
    tabs: Vec<ConversationTab>,
    open_result: Mutex<Result<Option<String>, String>>,
    opened: Mutex<Vec<(String, String, Option<String>)>>,
    closed: Mutex<Vec<String>>,
}

impl MockTabs {
    fn new(tabs: Vec<ConversationTab>) -> Self {
        Self {
            tabs,
            open_result: Mutex::new(Ok(Some("tab_new".into()))),
            opened: Mutex::new(Vec::new()),
            closed: Mutex::new(Vec::new()),
        }
    }

    fn failing_open(tabs: Vec<ConversationTab>, msg: &str) -> Self {
        Self {
            tabs,
            open_result: Mutex::new(Err(msg.to_owned())),
            opened: Mutex::new(Vec::new()),
            closed: Mutex::new(Vec::new()),
        }
    }
}

impl TabOps for MockTabs {
    fn conversation_tabs(&self) -> Result<Vec<ConversationTab>> {
        Ok(self.tabs.clone())
    }

    fn open_session_tab(
        &self,
        session: &str,
        pane: &str,
        host: Option<&str>,
    ) -> Result<Option<String>> {
        self.opened.lock().unwrap().push((
            session.to_owned(),
            pane.to_owned(),
            host.map(str::to_owned),
        ));
        self.open_result.lock().unwrap().clone().map_err(|e| anyhow!(e))
    }

    fn close_tab(&self, tab_id: &str) -> Result<()> {
        self.closed.lock().unwrap().push(tab_id.to_owned());
        Ok(())
    }
}

type Handler = Box<dyn Fn(&str, &Value) -> Result<Value> + Send + Sync>;

struct MockTransport {
    features: Vec<String>,
    resolved: HashMap<String, (String, Value)>,
    handler: Handler,
    calls: Mutex<Vec<(String, Value)>>,
    wakes: Mutex<Vec<(String, String)>>,
}

impl MockTransport {
    fn new(
        features: Vec<&str>,
        handler: impl Fn(&str, &Value) -> Result<Value> + Send + Sync + 'static,
    ) -> Self {
        Self {
            features: features.into_iter().map(str::to_owned).collect(),
            resolved: HashMap::new(),
            handler: Box::new(handler),
            calls: Mutex::new(Vec::new()),
            wakes: Mutex::new(Vec::new()),
        }
    }

    fn with_session(mut self, key: &str, id: &str, info: Value) -> Self {
        self.resolved.insert(key.to_owned(), (id.to_owned(), info));
        self
    }

    fn recorded(&self, method_name: &str) -> Vec<Value> {
        self.calls
            .lock()
            .unwrap()
            .iter()
            .filter(|(m, _)| m == method_name)
            .map(|(_, p)| p.clone())
            .collect()
    }
}

impl SwitchTransport for MockTransport {
    fn daemon_lists(&self, feature: &str) -> bool {
        self.features.iter().any(|f| f == feature)
    }

    fn request<'a>(
        &'a self,
        method_name: &'a str,
        params: Value,
    ) -> Pin<Box<dyn Future<Output = Result<Value>> + 'a>> {
        self.calls.lock().unwrap().push((method_name.to_owned(), params.clone()));
        let res = (self.handler)(method_name, &params);
        Box::pin(async move { res })
    }

    fn resolve_session<'a>(
        &'a self,
        key: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<(String, Value)>> + 'a>> {
        let found =
            self.resolved.get(key).cloned().ok_or_else(|| anyhow!("unknown session {key:?}"));
        Box::pin(async move { found })
    }

    fn wake_session<'a>(
        &'a self,
        session_id: &'a str,
        text: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<(String, Value)>> + 'a>> {
        self.wakes.lock().unwrap().push((session_id.to_owned(), text.to_owned()));
        Box::pin(async move { Ok(("wake-prompt-1".to_owned(), json!({"queued": true}))) })
    }
}

fn sample_accounts() -> Value {
    json!({
        "accounts": [
            {
                "id": "claude-login", "family": "claude", "name": "Personal",
                "email": "personal@cmux.dev", "signedIn": true, "enabled": true,
                "builtin": true, "default": true
            },
            {
                "id": "claude-work", "family": "claude", "name": "Work",
                "email": "work@cmux.dev", "signedIn": true, "enabled": true,
                "builtin": false, "default": false
            },
            {
                "id": "antigravity-1", "family": "antigravity", "name": "Agy 1",
                "email": "agy1@cmux.dev", "signedIn": true, "enabled": true,
                "builtin": false, "default": true,
                "home": "/home/agy-1"
            },
            {
                "id": "antigravity-2", "family": "antigravity", "name": "Agy 2",
                "email": "agy2@cmux.dev", "signedIn": true, "enabled": true,
                "builtin": false, "default": false,
                "home": "/home/agy-2"
            }
        ]
    })
}

fn account_home_mismatch_err(target_route_id: Option<&str>) -> anyhow::Error {
    let mut data = json!({"reason": ACCOUNT_HOME_MISMATCH_REASON});
    if let Some(tid) = target_route_id {
        data["targetRouteId"] = json!(tid);
    }
    DaemonError(RpcError::invalid_params("account home mismatch").with_data(data)).into()
}

#[tokio::test]
async fn in_place_switch_sends_stop_work_only_when_daemon_lists_feature() {
    for has_feature in [true, false] {
        let features = if has_feature { vec![CHAT_ROUTE_STOP_WORK_FEATURE] } else { vec![] };
        let transport = MockTransport::new(features, |m, _p| match m {
            method::MUX_SESSIONS => Ok(json!({"sessions": []})),
            method::MUX_ACCOUNTS => Ok(sample_accounts()),
            method::MUX_ROUTE_LIST => Ok(json!({"routes": [], "bindings": {}})),
            method::MUX_CHAT_ROUTE_SET => Ok(json!({"routeId": "claude-work", "applied": "now"})),
            other => bail!("unexpected {other}"),
        })
        .with_session(
            "s1",
            "s1",
            json!({"sessionId": "s1", "family": "claude", "status": "idle"}),
        );

        let tabs = MockTabs::new(vec![]);
        let args = SwitchAccountArgs {
            sessions: vec!["s1".into()],
            to: "work@cmux.dev".into(),
            replace_tab: true,
            wake: true,
            ..SwitchAccountArgs::default()
        };
        let report = execute_with_ops(&transport, &tabs, &args).await.unwrap();
        assert_eq!(report.succeeded, 1);
        assert_eq!(report.failed, 0);
        let item = &report.results[0];
        assert_eq!(item.mode, "in_place");
        assert_eq!(item.session_id, "s1");
        assert_eq!(item.to_route_id.as_deref(), Some("claude-work"));
        assert!(!item.tab_replaced, "in-place switch does not replace tabs");
        assert!(item.woken);
        assert_eq!(tabs.opened.lock().unwrap().len(), 0);
        assert_eq!(tabs.closed.lock().unwrap().len(), 0);

        let calls = transport.recorded(method::MUX_CHAT_ROUTE_SET);
        assert_eq!(calls.len(), 1);
        assert_eq!(calls[0]["when"], "now");
        assert_eq!(calls[0]["routeId"], "claude-work");
        assert_eq!(calls[0].get("stopWork").and_then(Value::as_bool), has_feature.then_some(true));
    }
}

#[tokio::test]
async fn account_home_mismatch_forks_replaces_tab_and_wakes_new_session() {
    let transport = MockTransport::new(vec![CHAT_ROUTE_STOP_WORK_FEATURE], |m, _p| match m {
        method::MUX_SESSIONS => Ok(json!({"sessions": []})),
        method::MUX_ACCOUNTS => Ok(sample_accounts()),
        method::MUX_ROUTE_LIST => Ok(json!({"routes": [], "bindings": {}})),
        method::MUX_CHAT_ROUTE_SET => Err(account_home_mismatch_err(None)),
        method::ACP_SESSION_FORK => Ok(json!({"sessionId": "s-agy-fork"})),
        other => bail!("unexpected {other}"),
    })
    .with_session(
        "s-agy",
        "s-agy",
        json!({"sessionId": "s-agy", "family": "antigravity", "status": "idle"}),
    );

    let tabs = MockTabs::new(vec![ConversationTab {
        tab_id: "tab_old".into(),
        pane_id: Some("pane_42".into()),
        workspace_id: Some("ws_1".into()),
        session_id: "s-agy".into(),
    }]);
    let args = SwitchAccountArgs {
        sessions: vec!["s-agy".into()],
        to: "agy2@cmux.dev".into(),
        replace_tab: true,
        wake: true,
        wake_prompt: Some("Continue on agy 2".into()),
        ..SwitchAccountArgs::default()
    };

    let report = execute_with_ops(&transport, &tabs, &args).await.unwrap();
    assert_eq!(report.succeeded, 1);
    let item = &report.results[0];
    assert_eq!(item.mode, "forked");
    assert_eq!(item.old_session_id, "s-agy");
    assert_eq!(item.new_session_id, "s-agy-fork");
    assert!(item.tab_replaced);
    assert_eq!(item.pane_id.as_deref(), Some("pane_42"));
    assert_eq!(item.opened_tab_id.as_deref(), Some("tab_new"));
    assert_eq!(item.closed_tab_id.as_deref(), Some("tab_old"));
    assert!(item.woken);

    let forks = transport.recorded(method::ACP_SESSION_FORK);
    assert_eq!(forks.len(), 1);
    assert_eq!(forks[0], json!({"sessionId": "s-agy", "live": true, "routeId": "antigravity-2"}));
    assert_eq!(*tabs.opened.lock().unwrap(), vec![("s-agy-fork".into(), "pane_42".into(), None)]);
    assert_eq!(*tabs.closed.lock().unwrap(), vec!["tab_old".to_owned()]);
    assert_eq!(
        *transport.wakes.lock().unwrap(),
        vec![("s-agy-fork".into(), "Continue on agy 2".into())]
    );
}

#[tokio::test]
async fn replace_tab_never_closes_old_tab_if_opening_new_tab_fails() {
    let transport = MockTransport::new(vec![], |m, _p| match m {
        method::MUX_SESSIONS => Ok(json!({"sessions": []})),
        method::MUX_ACCOUNTS => Ok(sample_accounts()),
        method::MUX_ROUTE_LIST => Ok(json!({"routes": [], "bindings": {}})),
        method::MUX_CHAT_ROUTE_SET => Err(account_home_mismatch_err(Some("antigravity-2"))),
        method::ACP_SESSION_FORK => Ok(json!({"sessionId": "s-fork-2"})),
        other => bail!("unexpected {other}"),
    })
    .with_session(
        "s-old",
        "s-old",
        json!({"sessionId": "s-old", "family": "antigravity", "status": "idle"}),
    );

    let tabs = MockTabs::failing_open(
        vec![ConversationTab {
            tab_id: "tab_old".into(),
            pane_id: Some("pane_1".into()),
            workspace_id: None,
            session_id: "s-old".into(),
        }],
        "app not running",
    );
    let args = SwitchAccountArgs {
        sessions: vec!["s-old".into()],
        to: "antigravity-2".into(),
        replace_tab: true,
        ..SwitchAccountArgs::default()
    };

    let report = execute_with_ops(&transport, &tabs, &args).await.unwrap();
    assert_eq!(report.succeeded, 1);
    assert!(!report.results[0].tab_replaced);
    assert!(report.results[0].tab_warning.as_deref().unwrap().contains("app not running"));
    assert!(tabs.closed.lock().unwrap().is_empty(), "old tab must stay open when open fails");
}

#[tokio::test]
async fn batch_from_and_only_quota_blocked_switches_only_matching_chats() {
    let transport = MockTransport::new(vec![], |m, p| match m {
        method::MUX_SESSIONS => Ok(json!({
            "sessions": [
                {
                    "sessionId": "s-blocked", "family": "antigravity", "status": "idle",
                    "lastTurn": {"status": "failed", "errorKind": "usage.limit"}
                },
                {
                    "sessionId": "s-healthy", "family": "antigravity", "status": "idle",
                    "lastTurn": {"status": "completed"}
                },
                {
                    "sessionId": "s-other-acct", "family": "antigravity", "status": "idle",
                    "lastTurn": {"status": "failed", "errorKind": "usage.limit"}
                }
            ]
        })),
        method::MUX_ACCOUNTS => Ok(sample_accounts()),
        method::MUX_ROUTE_LIST => {
            if p.get("sessionId").and_then(Value::as_str) == Some("s-other-acct") {
                Ok(json!({"active": {"routeId": "antigravity-2"}}))
            } else {
                Ok(json!({
                    "routes": [],
                    "bindings": {
                        "families": {"antigravity": "antigravity-1"},
                        "chats": {"s-other-acct": "antigravity-2"}
                    }
                }))
            }
        }
        method::MUX_CHAT_ROUTE_SET => Err(account_home_mismatch_err(None)),
        method::ACP_SESSION_FORK => Ok(json!({"sessionId": "s-blocked-fork"})),
        other => bail!("unexpected {other}"),
    });

    let tabs = MockTabs::new(vec![]);
    let args = SwitchAccountArgs {
        to: "antigravity-2".into(),
        from: Some("agy1@cmux.dev".into()),
        only_quota_blocked: true,
        ..SwitchAccountArgs::default()
    };

    let report = execute_with_ops(&transport, &tabs, &args).await.unwrap();
    assert_eq!(report.matched, 1);
    assert_eq!(report.succeeded, 1);
    assert_eq!(report.results[0].old_session_id, "s-blocked");
    assert_eq!(report.results[0].new_session_id, "s-blocked-fork");
}

#[tokio::test]
async fn peer_chat_resolves_against_peer_routes_forks_and_opens_with_host() {
    let transport = MockTransport::new(vec![], |m, p| match m {
        method::MUX_SESSIONS => Ok(json!({"sessions": []})),
        method::MUX_ACCOUNTS => Ok(sample_accounts()),
        method::MUX_ROUTE_LIST => {
            if p.get("sessionId").and_then(Value::as_str) == Some("leo-home/remote-1") {
                Ok(json!({
                    "family": "antigravity",
                    "active": {"routeId": "peer-agy-1", "scope": "chat"},
                    "bindings": {},
                    "builtins": {},
                    "routes": [
                        {
                            "id": "peer-agy-1", "name": "Peer Agy 1", "families": ["antigravity"],
                            "serves": true, "enabled": true, "signedIn": true, "email": "p1@cloud.dev"
                        },
                        {
                            "id": "peer-agy-2", "name": "Peer Agy 2", "families": ["antigravity"],
                            "serves": true, "enabled": true, "signedIn": true, "email": "p2@cloud.dev"
                        }
                    ]
                }))
            } else {
                Ok(json!({"routes": [], "bindings": {}}))
            }
        }
        method::MUX_CHAT_ROUTE_SET => Err(account_home_mismatch_err(None)),
        method::ACP_SESSION_FORK => {
            Ok(json!({"sessionId": "remote-fork-9", "peer": "leo-home"}))
        }
        other => bail!("unexpected {other}"),
    })
    .with_session(
        "leo-home/remote-1",
        "leo-home/remote-1",
        json!({"sessionId": "remote-1", "peer": "leo-home", "family": "antigravity", "status": "idle"}),
    );

    let tabs = MockTabs::new(vec![ConversationTab {
        tab_id: "tab_remote".into(),
        pane_id: Some("pane_remote".into()),
        workspace_id: Some("ws_remote".into()),
        session_id: "remote-1".into(),
    }]);
    let args = SwitchAccountArgs {
        sessions: vec!["leo-home/remote-1".into()],
        to: "p2@cloud.dev".into(),
        replace_tab: true,
        wake: true,
        ..SwitchAccountArgs::default()
    };

    let report = execute_with_ops(&transport, &tabs, &args).await.unwrap();
    assert_eq!(report.succeeded, 1);
    let item = &report.results[0];
    assert_eq!(item.peer.as_deref(), Some("leo-home"));
    assert_eq!(item.to_route_id.as_deref(), Some("peer-agy-2"));
    assert_eq!(item.new_session_id, "leo-home/remote-fork-9");
    assert!(item.tab_replaced);
    assert_eq!(
        *tabs.opened.lock().unwrap(),
        vec![("remote-fork-9".into(), "pane_remote".into(), Some("leo-home".into()))]
    );
    assert_eq!(*tabs.closed.lock().unwrap(), vec!["tab_remote".to_owned()]);
    assert_eq!(transport.wakes.lock().unwrap()[0].0, "leo-home/remote-fork-9");
}

#[test]
fn parse_conversation_tabs_handles_flat_and_nested_topology_with_acp_prefix() {
    let flat = json!({
        "tabs": [
            {"id": "tab_1", "pane_id": "pane_a", "workspace_id": "ws_1", "agent_session": "acp:sess-1"},
            {"id": "tab_2", "pane_id": "pane_a", "workspace_id": "ws_1", "content_kind": "terminal"}
        ]
    });
    let parsed_flat = parse_conversation_tabs(&flat);
    assert_eq!(parsed_flat.len(), 1);
    assert_eq!(parsed_flat[0].tab_id, "tab_1");
    assert_eq!(parsed_flat[0].pane_id.as_deref(), Some("pane_a"));
    assert_eq!(parsed_flat[0].session_id, "sess-1");
    assert!(parsed_flat[0].matches_session("sess-1"));
    assert!(parsed_flat[0].matches_session("leo-home/sess-1"));

    let nested = json!({
        "topology": {
            "workspaces": [{
                "id": "ws_2",
                "panes": [{
                    "id": "pane_b",
                    "tabs": [
                        {"id": "tab_9", "kind": "conversation", "agent_session": "acp:sess-9"}
                    ]
                }]
            }]
        }
    });
    let parsed_nested = parse_conversation_tabs(&nested);
    assert_eq!(parsed_nested.len(), 1);
    assert_eq!(parsed_nested[0].tab_id, "tab_9");
    assert_eq!(parsed_nested[0].pane_id.as_deref(), Some("pane_b"));
    assert_eq!(parsed_nested[0].workspace_id.as_deref(), Some("ws_2"));
    assert_eq!(parsed_nested[0].session_id, "sess-9");
}
