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
