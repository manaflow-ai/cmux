use super::*;
use serde_json::json;

#[test]
fn normalize_family_maps_common_aliases() {
    assert_eq!(normalize_family("Claude"), "claude");
    assert_eq!(normalize_family("anthropic"), "claude");
    assert_eq!(normalize_family("ChatGPT"), "codex");
    assert_eq!(normalize_family("openai"), "codex");
    assert_eq!(normalize_family("Gemini"), "antigravity");
    assert_eq!(normalize_family("agy"), "antigravity");
    assert_eq!(normalize_family("codex"), "codex");
}

#[test]
fn collect_local_accounts_counts_live_and_quota_blocked_chats_and_excludes_github_by_default() {
    let accounts_reply = json!({
        "accounts": [
            {
                "id": "claude-login", "family": "claude", "name": "Claude Code login",
                "email": "personal@cmux.dev", "plan": "max", "signedIn": true,
                "enabled": true, "builtin": true, "default": true
            },
            {
                "id": "claude-work", "family": "claude", "name": "Work",
                "email": "work@cmux.dev", "plan": "ultra", "signedIn": true,
                "enabled": true, "builtin": false, "default": false,
                "home": "/Users/leo/.cmux/accounts/claude-work"
            },
            {
                "id": "codex-login", "family": "codex", "name": "Codex login",
                "email": "personal@cmux.dev", "plan": "pro", "signedIn": true,
                "enabled": true, "builtin": true, "default": true
            },
            {
                "id": "antigravity-2", "family": "antigravity", "name": "Agy 2",
                "email": "agy2@cmux.dev", "signedIn": true, "enabled": true,
                "builtin": false, "default": true,
                "home": "/Users/leo/.cmux/accounts/antigravity-2"
            },
            {
                "id": "github:leo", "family": "github", "name": "leo",
                "signedIn": true, "enabled": true, "builtin": false, "default": true
            }
        ]
    });
    let routes_reply = json!({
        "routes": [],
        "bindings": {
            "families": {"antigravity": "antigravity-2"},
            "chats": {"s-work": "claude-work"}
        }
    });
    let sessions_reply = json!({
        "sessions": [
            {"sessionId": "s-default", "harness": "claude", "family": "claude", "status": "idle"},
            {
                "sessionId": "s-work", "harness": "claude", "family": "claude", "status": "idle",
                "lastTurn": {"status": "failed", "errorKind": "usage.limit", "errorText": "You've hit your weekly limit"}
            },
            {
                "sessionId": "s-agy", "harness": "antigravity", "family": "antigravity", "status": "idle",
                "lastTurn": {"status": "failed", "errorText": "Individual quota reached for this model"}
            },
            // Closed, ephemeral, and remote sessions must not inflate local counts.
            {"sessionId": "s-closed", "harness": "claude", "family": "claude", "status": "closed"},
            {"sessionId": "s-eph", "harness": "claude", "family": "claude", "status": "idle", "ephemeral": true},
            {"sessionId": "s-peer", "harness": "claude", "family": "claude", "status": "idle", "peer": "leo-home"}
        ]
    });

    let rows = collect_local_accounts(&accounts_reply, &routes_reply, &sessions_reply, None);
    assert_eq!(rows.len(), 4);
    assert!(!rows.iter().any(|r| r.family == "github"));
    // Ordered: claude (default first), codex, antigravity.
    assert_eq!(rows[0].route_id, "claude-login");
    assert_eq!(rows[0].live_chats, 1);
    assert_eq!(rows[0].quota_blocked_chats, 0);
    assert_eq!(rows[1].route_id, "claude-work");
    assert_eq!(rows[1].live_chats, 1);
    assert_eq!(rows[1].quota_blocked_chats, 1);
    assert_eq!(rows[2].route_id, "codex-login");
    assert_eq!(rows[2].live_chats, 0);
    assert_eq!(rows[3].route_id, "antigravity-2");
    assert_eq!(rows[3].live_chats, 1);
    assert_eq!(rows[3].quota_blocked_chats, 1);

    // Filtering by alias `--family gemini` returns only antigravity.
    let agy_only =
        collect_local_accounts(&accounts_reply, &routes_reply, &sessions_reply, Some("gemini"));
    assert_eq!(agy_only.len(), 1);
    assert_eq!(agy_only[0].route_id, "antigravity-2");
}

#[test]
fn collect_peer_accounts_reads_peer_routes_and_active_route() {
    let routes_reply = json!({
        "family": "antigravity",
        "active": {"routeId": "antigravity-2", "scope": "chat"},
        "bindings": {"families": {"antigravity": "antigravity-1"}},
        "builtins": {},
        "routes": [
            {
                "id": "antigravity-1", "name": "Agy 1", "families": ["antigravity"],
                "serves": true, "enabled": true, "signedIn": true, "email": "a1@cmux.dev"
            },
            {
                "id": "antigravity-2", "name": "Agy 2", "families": ["antigravity"],
                "serves": true, "enabled": true, "signedIn": true, "email": "a2@cmux.dev"
            },
            {
                "id": "claude-other", "name": "Claude", "families": ["claude"],
                "serves": false, "enabled": true, "signedIn": true
            }
        ]
    });
    let sessions_reply = json!({
        "sessions": [
            {"sessionId": "s1", "peer": "leo-home", "family": "antigravity", "status": "idle"}
        ]
    });
    let rows = collect_peer_accounts(&routes_reply, &sessions_reply, "leo-home", None);
    let active = rows.iter().find(|r| r.route_id == "antigravity-2").expect("antigravity-2");
    assert!(active.active);
    assert!(!active.default);
    let default = rows.iter().find(|r| r.route_id == "antigravity-1").expect("antigravity-1");
    assert!(default.default);
    assert_eq!(default.live_chats, 1);
    assert!(!rows.iter().any(|r| r.route_id == "claude-other"));
}

#[test]
fn resolve_account_matches_route_id_email_label_and_rejects_ambiguity_or_wrong_family() {
    let entry = |id: &str, fam: &str, label: &str, email: Option<&str>| AccountEntry {
        route_id: id.into(),
        family: fam.into(),
        label: label.into(),
        email: email.map(str::to_owned),
        plan: None,
        signed_in: true,
        enabled: true,
        builtin: false,
        default: false,
        active: false,
        account_home: None,
        live_chats: 0,
        quota_blocked_chats: 0,
        usage: None,
    };
    let accounts = vec![
        entry("claude-work", "claude", "Work", Some("leo@cmux.dev")),
        entry("codex-work", "codex", "Work", Some("leo@cmux.dev")),
        entry("agy-1", "antigravity", "Backup", Some("dup@cmux.dev")),
        entry("agy-2", "antigravity", "Backup", Some("dup@cmux.dev")),
    ];

    // Exact routeId works without family hint.
    assert_eq!(resolve_account(&accounts, "claude-work", None).unwrap().route_id, "claude-work");
    // Email shared across Claude and Codex is ambiguous without family hint...
    let amb = resolve_account(&accounts, "leo@cmux.dev", None).unwrap_err().to_string();
    assert!(amb.contains("ambiguous"), "{amb}");
    assert!(amb.contains("claude-work") && amb.contains("codex-work"), "{amb}");
    // ...but resolves cleanly when narrowed by the target chat's family!
    assert_eq!(
        resolve_account(&accounts, "LEO@CMUX.DEV", Some("codex")).unwrap().route_id,
        "codex-work"
    );
    // Label match narrowed by family.
    assert_eq!(resolve_account(&accounts, "work", Some("claude")).unwrap().route_id, "claude-work");
    // Exact routeId of the wrong family fails with a clear message.
    let wrong = resolve_account(&accounts, "claude-work", Some("codex")).unwrap_err().to_string();
    assert!(wrong.contains("serves claude, not codex"), "{wrong}");
    // Two accounts in the same family with the same email are ambiguous.
    let same_fam_amb =
        resolve_account(&accounts, "dup@cmux.dev", Some("antigravity")).unwrap_err().to_string();
    assert!(same_fam_amb.contains("ambiguous"), "{same_fam_amb}");
    assert!(same_fam_amb.contains("agy-1") && same_fam_amb.contains("agy-2"), "{same_fam_amb}");
}

#[test]
fn is_quota_blocked_classifies_usage_limits_and_ignores_answered_or_normal_failures() {
    assert!(is_quota_blocked(&json!({
        "status": "idle",
        "lastTurn": {"status": "failed", "errorKind": "usage.limit"}
    })));
    assert!(is_quota_blocked(&json!({
        "status": "idle",
        "lastTurn": {"status": "failed", "errorKind": "account.disabled"}
    })));
    assert!(is_quota_blocked(&json!({
        "status": "idle",
        "lastTurn": {"status": "failed", "details": {"action": "switch_account_retry"}}
    })));
    assert!(is_quota_blocked(&json!({
        "status": "idle",
        "lastTurn": {"status": "failed", "errorText": "Model quota reached; resets soon"}
    })));
    assert!(!is_quota_blocked(&json!({
        "status": "idle",
        "lastTurn": {"status": "failed", "errorText": "connection reset by peer"}
    })));
    assert!(!is_quota_blocked(&json!({
        "status": "running",
        "turn": {"doing": {"answered": true}},
        "lastTurn": {"status": "failed", "errorKind": "usage.limit"}
    })));
    assert!(!is_quota_blocked(&json!({
        "status": "closed",
        "lastTurn": {"status": "failed", "errorKind": "usage.limit"}
    })));
}

#[test]
fn summarize_usage_and_format_table_render_5h_and_weekly_windows() {
    let now = 1_700_000_000;
    let reply = json!({
        "id": "claude-work",
        "updatedAt": 1_700_000_000_000_i64,
        "stale": false,
        "usageLimits": {
            "windows": [
                {"id": "session", "usedPercent": 42.4, "windowMins": 300, "resetsAt": now + 8_100},
                {"id": "weekly", "usedPercent": 80.0, "windowMins": 10080, "resetsAt": now + 3 * 86_400 + 4 * 3_600}
            ]
        }
    });
    let usage = summarize_usage(&reply, now);
    assert_eq!(usage.session_5h.as_ref().unwrap().used_percent, 42.4);
    assert_eq!(usage.session_5h.as_ref().unwrap().resets_in.as_deref(), Some("2h15m"));
    assert_eq!(usage.weekly.as_ref().unwrap().used_percent, 80.0);
    assert_eq!(usage.weekly.as_ref().unwrap().resets_in.as_deref(), Some("3d4h"));

    let row = AccountEntry {
        route_id: "claude-work".into(),
        family: "claude".into(),
        label: "Work".into(),
        email: Some("work@cmux.dev".into()),
        plan: Some("ultra".into()),
        signed_in: true,
        enabled: true,
        builtin: false,
        default: false,
        active: true,
        account_home: None,
        live_chats: 2,
        quota_blocked_chats: 1,
        usage: Some(usage),
    };
    let lines = format_table(&[row], true);
    assert_eq!(lines.len(), 2);
    assert!(lines[0].contains("5H") && lines[0].contains("WEEKLY"));
    assert!(lines[1].contains("claude-work"));
    assert!(lines[1].contains("42% (2h15m)"));
    assert!(lines[1].contains("80% (3d4h)"));
    assert!(lines[1].contains("2 (1 blocked)"));
}

struct MockAccountsTransport {
    sessions: Value,
    resolved: std::collections::HashMap<String, String>,
    handler: Box<dyn Fn(&str, &Value) -> Result<Value> + Send + Sync>,
    calls: std::sync::Mutex<Vec<(String, Value)>>,
}

impl MockAccountsTransport {
    fn new(
        sessions: Value,
        handler: impl Fn(&str, &Value) -> Result<Value> + Send + Sync + 'static,
    ) -> Self {
        Self {
            sessions,
            resolved: std::collections::HashMap::new(),
            handler: Box::new(handler),
            calls: std::sync::Mutex::new(Vec::new()),
        }
    }

    fn with_resolved(mut self, key: &str, sid: &str) -> Self {
        self.resolved.insert(key.to_owned(), sid.to_owned());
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

impl AccountsTransport for MockAccountsTransport {
    fn request<'a>(
        &'a self,
        method_name: &'a str,
        params: Value,
    ) -> Pin<Box<dyn Future<Output = Result<Value>> + 'a>> {
        self.calls.lock().unwrap().push((method_name.to_owned(), params.clone()));
        let res = (self.handler)(method_name, &params);
        Box::pin(async move { res })
    }

    fn list_sessions<'a>(&'a self) -> Pin<Box<dyn Future<Output = Result<Value>> + 'a>> {
        let sessions = self.sessions.clone();
        Box::pin(async move { Ok(sessions) })
    }

    fn resolve_id<'a>(
        &'a self,
        key: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<String>> + 'a>> {
        let out = self.resolved.get(key).cloned().unwrap_or_else(|| key.to_owned());
        Box::pin(async move { Ok(out) })
    }
}

#[test]
fn collect_accounts_for_host_counts_peer_live_and_blocked_chats_only() {
    let accounts_reply = json!({
        "peer": "leo-home",
        "accounts": [
            {
                "id": "claude-login", "family": "claude", "name": "Claude Code login",
                "email": "peer@cmux.dev", "signedIn": true, "enabled": true,
                "builtin": true, "default": true
            }
        ]
    });
    let sessions_reply = json!({
        "sessions": [
            {"sessionId": "s-local", "family": "claude", "status": "idle"},
            {"sessionId": "s-other-peer", "peer": "other-box", "family": "claude", "status": "idle"},
            {
                "sessionId": "s-peer-1", "peer": "leo-home", "family": "claude", "status": "idle",
                "lastTurn": {"status": "failed", "errorKind": "usage.limit"}
            },
            {"sessionId": "s-peer-2", "host": "leo-home", "family": "claude", "status": "idle"},
            {"sessionId": "s-peer-closed", "peer": "leo-home", "family": "claude", "status": "closed"}
        ]
    });

    let rows = collect_accounts_for_host(
        &accounts_reply,
        &Value::Null,
        &sessions_reply,
        Some("leo-home"),
        None,
    );
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].route_id, "claude-login");
    assert_eq!(rows[0].live_chats, 2);
    assert_eq!(rows[0].quota_blocked_chats, 1);
}

#[test]
fn format_table_for_peer_renders_peer_header_and_preserves_local_output() {
    let row = AccountEntry {
        route_id: "claude-work".into(),
        family: "claude".into(),
        label: "Work".into(),
        email: Some("work@cmux.dev".into()),
        plan: None,
        signed_in: true,
        enabled: true,
        builtin: false,
        default: true,
        active: true,
        account_home: None,
        live_chats: 1,
        quota_blocked_chats: 0,
        usage: None,
    };
    assert_eq!(
        format_table_for_peer(std::slice::from_ref(&row), false, None),
        format_table(std::slice::from_ref(&row), false)
    );
    let peer_lines = format_table_for_peer(&[row], false, Some("leo-home"));
    assert_eq!(peer_lines[0], "Accounts on leo-home:");
    assert!(peer_lines[1].contains("ROUTE_ID"));
    assert!(peer_lines[2].contains("claude-work"));

    assert_eq!(
        format_table_for_peer(&[], false, Some("leo-home")),
        vec!["No matching accounts configured on leo-home.".to_owned()]
    );
}

#[tokio::test]
async fn execute_with_transport_peer_forwards_peer_to_accounts_and_usage() {
    let now = now_unix_secs();
    let transport = MockAccountsTransport::new(
        json!({
            "sessions": [
                {"sessionId": "s-remote", "peer": "leo-home", "family": "antigravity", "status": "idle"}
            ]
        }),
        move |m, p| match m {
            method::MUX_ACCOUNTS => Ok(json!({
                "peer": p["peer"],
                "accounts": [
                    {
                        "id": "antigravity-2", "family": "antigravity", "name": "Agy 2",
                        "email": "agy2@cloud.dev", "signedIn": true, "enabled": true,
                        "builtin": false, "default": true
                    },
                    {
                        "id": "antigravity-out", "family": "antigravity", "name": "Agy Out",
                        "email": "out@cloud.dev", "signedIn": false, "enabled": true,
                        "builtin": false, "default": false
                    }
                ]
            })),
            method::MUX_ACCOUNT_USAGE => Ok(json!({
                "id": p["id"],
                "peer": p["peer"],
                "kept": true,
                "usageLimits": {
                    "windows": [
                        {"id": "session", "usedPercent": 35.0, "windowMins": 300, "resetsAt": now + 3600}
                    ]
                }
            })),
            other => bail!("unexpected method {other}"),
        },
    );

    let args = AccountsArgs {
        family: Some("gemini".into()),
        usage: true,
        cached: true,
        session: None,
        peer: Some("  leo-home  ".into()),
    };
    let payload = execute_with_transport(&transport, &args).await.unwrap();
    assert_eq!(payload["peer"], "leo-home");
    assert_eq!(payload["family"], "antigravity");
    assert!(payload["session"].is_null());

    let acct_calls = transport.recorded(method::MUX_ACCOUNTS);
    assert_eq!(acct_calls, vec![json!({"peer": "leo-home", "family": "antigravity"})]);
    assert!(transport.recorded(method::MUX_ROUTE_LIST).is_empty());

    let usage_calls = transport.recorded(method::MUX_ACCOUNT_USAGE);
    assert_eq!(
        usage_calls,
        vec![json!({"id": "antigravity-2", "peer": "leo-home", "keptOnly": true})]
    );

    let rows: Vec<AccountEntry> = serde_json::from_value(payload["accounts"].clone()).unwrap();
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0].route_id, "antigravity-2");
    assert_eq!(rows[0].live_chats, 1);
    assert_eq!(rows[0].usage.as_ref().unwrap().session_5h.as_ref().unwrap().used_percent, 35.0);
    assert!(rows[1].usage.is_none(), "signed-out peer account skips usage query");
}

#[tokio::test]
async fn execute_with_transport_peer_session_queries_usage_with_peer() {
    let now = now_unix_secs();
    let transport = MockAccountsTransport::new(json!({"sessions": []}), move |m, p| match m {
        method::MUX_ROUTE_LIST => Ok(json!({
            "family": "claude",
            "active": {"routeId": "claude-work", "scope": "chat"},
            "bindings": {},
            "builtins": {},
            "routes": [{
                "id": "claude-work", "name": "Work", "families": ["claude"],
                "serves": true, "enabled": true, "signedIn": true, "email": "w@cloud.dev"
            }]
        })),
        method::MUX_ACCOUNT_USAGE => Ok(json!({
            "id": p["id"],
            "peer": p["peer"],
            "usageLimits": {
                "windows": [{"id": "session", "usedPercent": 12.0, "windowMins": 300, "resetsAt": now + 600}]
            }
        })),
        other => bail!("unexpected method {other}"),
    })
    .with_resolved("leo-home/s-1", "leo-home/s-1");

    let args = AccountsArgs {
        usage: true,
        session: Some("leo-home/s-1".into()),
        ..AccountsArgs::default()
    };
    let payload = execute_with_transport(&transport, &args).await.unwrap();
    assert_eq!(payload["peer"], "leo-home");
    assert_eq!(payload["session"], "leo-home/s-1");
    assert_eq!(
        transport.recorded(method::MUX_ACCOUNT_USAGE),
        vec![json!({"id": "claude-work", "peer": "leo-home"})]
    );
}

#[tokio::test]
async fn execute_with_transport_peer_fails_closed_on_invalid_offline_or_mismatch() {
    let transport = MockAccountsTransport::new(json!({"sessions": []}), |m, p| match m {
        method::MUX_ACCOUNTS => bail!("no peer {:?}", p["peer"].as_str().unwrap_or("")),
        other => bail!("unexpected {other}"),
    })
    .with_resolved("other/s-1", "other/s-1")
    .with_resolved("leo-home/local-1", "local-1");

    let empty_err = execute_with_transport(
        &transport,
        &AccountsArgs { peer: Some("   ".into()), ..AccountsArgs::default() },
    )
    .await
    .unwrap_err()
    .to_string();
    assert!(empty_err.contains("non-empty"), "{empty_err}");
    assert!(transport.recorded(method::MUX_ACCOUNTS).is_empty());

    let unknown_err = execute_with_transport(
        &transport,
        &AccountsArgs { peer: Some("ghost-box".into()), ..AccountsArgs::default() },
    )
    .await
    .unwrap_err()
    .to_string();
    assert!(unknown_err.contains("no peer"), "{unknown_err}");

    let mismatch_peer_err = execute_with_transport(
        &transport,
        &AccountsArgs {
            peer: Some("leo-home".into()),
            session: Some("other/s-1".into()),
            ..AccountsArgs::default()
        },
    )
    .await
    .unwrap_err()
    .to_string();
    assert!(mismatch_peer_err.contains("other") && mismatch_peer_err.contains("leo-home"));

    let mismatch_local_err = execute_with_transport(
        &transport,
        &AccountsArgs {
            peer: Some("leo-home".into()),
            session: Some("local-1".into()),
            ..AccountsArgs::default()
        },
    )
    .await
    .unwrap_err()
    .to_string();
    assert!(mismatch_local_err.contains("local") && mismatch_local_err.contains("leo-home"));
}
