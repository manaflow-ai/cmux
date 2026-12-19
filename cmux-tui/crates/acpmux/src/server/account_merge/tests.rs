use std::path::PathBuf;

use serde_json::{Value, json};

use super::*;

fn state_dir(name: &str) -> PathBuf {
    let dir =
        std::env::temp_dir().join(format!("acpmux-account-merge-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn facts(scope: &str, email: Option<&str>, plan: Option<&str>) -> Facts {
    Facts {
        scope: scope.into(),
        email: email.map(str::to_owned),
        mergeable: true,
        signed_in: true,
        enabled: true,
        healthy: true,
        active: false,
        builtin: false,
        richness: 0,
        plan: plan.map(str::to_owned),
    }
}

fn connection(
    id: &str,
    kind: &str,
    family: &str,
    email: Option<&str>,
    plan: Option<&str>,
) -> Value {
    json!({
        "id": id,
        "kind": kind,
        "provider": family,
        "families": [family],
        "label": id,
        "email": email,
        "plan": plan,
        "signed_in": true,
        "enabled": true,
        "default_for": [],
    })
}

fn key(row: &Value, snake: bool) -> Option<&str> {
    row.get(if snake { "merge_key" } else { "mergeKey" }).and_then(Value::as_str)
}

// --- The six ways an account gets onto Settings > Models -----------------------------------------

/// 1. The Codex CLI's own login (`codex-login`) and 2. a ChatGPT browser sign-in (`chatgpt-plan`)
/// of the same email are one account; the CLI login, the default, represents it.
#[test]
fn codex_login_and_chatgpt_plan_of_one_email_merge() {
    let state = state_dir("codex-chatgpt");
    let mut rows = vec![
        connection("chatgpt", "chatgpt-plan", "codex", Some("lucas@example.com"), Some("plus")),
        connection("codex-login", "codex-login", "codex", Some("LUCAS@example.com"), Some("pro")),
    ];
    rows[1]["default_for"] = json!(["codex"]);
    annotate_connections(&state, &mut rows);
    assert_eq!(key(&rows[0], true), Some("lucas@example.com\u{0}personal"));
    assert_eq!(key(&rows[0], true), key(&rows[1], true));
    assert!(rows[1]["merge_rank"].as_u64() > rows[0]["merge_rank"].as_u64());
}

/// 3. A second ChatGPT account in its own home ("ChatGPT 2", an `_acpmux/accounts` row) of the same
/// email joins it; one of another email stays its own row.
#[test]
fn shadow_home_account_joins_by_email_only() {
    let state = state_dir("shadow");
    let mut rows = vec![
        json!({"id": "codex-login", "family": "codex", "signedIn": true, "email": "lucas@example.com", "plan": "pro", "builtin": true, "default": true}),
        json!({"id": "codex-2", "family": "codex", "signedIn": true, "email": "Lucas@Example.com", "plan": "plus"}),
        json!({"id": "codex-3", "family": "codex", "signedIn": true, "email": "other@example.com", "plan": "plus"}),
    ];
    annotate_accounts(&state, &mut rows);
    assert_eq!(key(&rows[0], false), key(&rows[1], false));
    assert_ne!(key(&rows[0], false), key(&rows[2], false));
}

/// 4. The Claude Code login (`claude-login`) and a Claude subscription added in its own home
/// (`subscription`) of one email merge, and the group shows the bigger plan.
#[test]
fn claude_login_and_subscription_merge_with_the_bigger_plan() {
    let state = state_dir("claude");
    let mut rows = vec![
        connection(
            "claude-login",
            "claude-login",
            "claude",
            Some("lucas@example.com"),
            Some("pro"),
        ),
        connection(
            "claude-2",
            "subscription",
            "claude",
            Some("lucas@example.com"),
            Some("max_20x"),
        ),
    ];
    annotate_connections(&state, &mut rows);
    assert_eq!(key(&rows[0], true), key(&rows[1], true));
    assert!(rows[1]["plan_rank"].as_u64() > rows[0]["plan_rank"].as_u64());
}

/// 5. A Claude setup token (`claude-token`) and an API key never merge, even when they name the
/// same email as a login.
#[test]
fn setup_tokens_and_keys_never_merge() {
    let state = state_dir("token");
    let mut rows = vec![
        connection(
            "claude-login",
            "claude-login",
            "claude",
            Some("lucas@example.com"),
            Some("pro"),
        ),
        connection("claude-token", "claude-token", "claude", Some("lucas@example.com"), None),
        connection("anthropic-key", "api-key", "claude", Some("lucas@example.com"), None),
        connection("endpoint", "endpoint", "claude", Some("lucas@example.com"), None),
    ];
    annotate_connections(&state, &mut rows);
    assert!(key(&rows[0], true).is_some());
    for row in &rows[1..] {
        assert_eq!(key(row, true), None, "{row}");
    }
    let mut accounts = vec![
        json!({"id": "or", "family": "openrouter", "signedIn": true, "email": "a@b.co", "key": true}),
    ];
    annotate_accounts(&state, &mut accounts);
    assert_eq!(key(&accounts[0], false), None);
}

/// 6. A CLI's own sign-in (`native-login`, Antigravity) merges with a direct subscription of the
/// same email in the picker, where it is the family's built-in entry.
#[test]
fn native_login_builtin_merges_with_a_route_in_the_picker() {
    let state = state_dir("native");
    let mut reply = json!({
        "family": "antigravity",
        "active": null,
        "builtins": {"antigravity": {"signedIn": true, "enabled": true, "email": "lucas@example.com"}},
        "routes": [
            {"id": "ag-2", "kind": "direct-subscription", "families": ["antigravity"], "signedIn": true, "email": "lucas@example.com"},
            {"id": "ag-key", "kind": "direct-api-key", "families": ["antigravity"], "signedIn": true, "email": "lucas@example.com"},
            {"id": "router", "kind": "subrouter", "families": ["antigravity"], "email": "lucas@example.com"},
        ],
    });
    annotate_route_list(&state, &mut reply);
    let builtin = &reply["builtins"]["antigravity"];
    assert_eq!(key(builtin, false), Some("lucas@example.com\u{0}personal"));
    assert_eq!(key(&reply["routes"][0], false), key(builtin, false));
    assert_eq!(key(&reply["routes"][1], false), None);
    assert_eq!(key(&reply["routes"][2], false), None);
    // No chat route is active: the built-in login is, and leads.
    assert!(builtin["mergeRank"].as_u64() > reply["routes"][0]["mergeRank"].as_u64());
}

// --- The remembered email (was the page's `cmux.accountEmails.v1`) -------------------------------

/// A route whose source stops naming its email keeps the one last seen signed in, and so keeps
/// merging; signing out forgets it.
#[test]
fn a_remembered_email_keeps_a_route_merged_until_it_signs_out() {
    let state = state_dir("remember");
    let mut rows =
        vec![connection("claude-2", "subscription", "claude", Some("lucas@example.com"), None)];
    annotate_connections(&state, &mut rows);
    assert_eq!(remembered(&state).get("claude-2").map(String::as_str), Some("lucas@example.com"));

    let mut reply = json!({
        "family": "claude",
        "active": null,
        "builtins": {"claude": {"signedIn": true, "enabled": true, "email": "lucas@example.com"}},
        "routes": [
            {"id": "claude-2", "kind": "direct-subscription", "families": ["claude"], "signedIn": true},
            {"id": "claude-token", "kind": "claude-token", "families": ["claude"], "signedIn": true},
        ],
    });
    remember(&state, &[("claude-token".into(), Some("lucas@example.com".into()))]);
    annotate_route_list(&state, &mut reply);
    assert_eq!(reply["routes"][0]["email"], "lucas@example.com");
    assert_eq!(key(&reply["routes"][0], false), key(&reply["builtins"]["claude"], false));
    // A setup token's email is its organization's login, never a remembered one.
    assert!(reply["routes"][1].get("email").is_none());

    let mut rows = vec![connection("claude-2", "subscription", "claude", None, None)];
    rows[0]["signed_in"] = json!(false);
    annotate_connections(&state, &mut rows);
    assert!(!remembered(&state).contains_key("claude-2"));
}

#[test]
fn the_builtin_entry_takes_its_login_rows_remembered_email() {
    let state = state_dir("builtin-email");
    remember(&state, &[("codex-login".into(), Some("lucas@example.com".into()))]);
    let mut reply =
        json!({"builtins": {"codex": {"signedIn": true, "enabled": true}}, "routes": []});
    annotate_route_list(&state, &mut reply);
    assert_eq!(reply["builtins"]["codex"]["email"], "lucas@example.com");
    assert_eq!(builtin_login_id("grok"), "grok-native-login");
}

// --- The rule (ported from the page's dedupeAccountsByEmail tests) -------------------------------

#[test]
fn normalizes_emails() {
    assert_eq!(
        normalize_email(Some("  Lucas@LucasRib.com ")).as_deref(),
        Some("lucas@lucasrib.com")
    );
    assert_eq!(normalize_email(Some("")), None);
    assert_eq!(normalize_email(Some("   ")), None);
    assert_eq!(normalize_email(Some("CLI login")), None);
    assert_eq!(normalize_email(None), None);
}

#[test]
fn merges_one_email_and_keeps_first_appearance_order() {
    let rows = vec![
        facts("codex", Some("a@x.com"), None),
        facts("codex", Some("b@x.com"), None),
        facts("codex", Some("A@X.com"), None),
    ];
    let g = groups(&rows);
    assert_eq!(g, vec![(Some("a@x.com".into()), vec![0, 2]), (Some("b@x.com".into()), vec![1])]);
}

#[test]
fn the_healthiest_member_represents_the_group() {
    let mut signed_out = facts("claude", Some("a@x.com"), None);
    signed_out.signed_in = false;
    let mut off = facts("claude", Some("a@x.com"), None);
    off.enabled = false;
    let mut unhealthy = facts("claude", Some("a@x.com"), None);
    unhealthy.healthy = false;
    let good = facts("claude", Some("a@x.com"), None);
    let g = groups(&[signed_out, off, unhealthy, good]);
    assert_eq!(g[0].1, vec![3, 1, 2, 0]);
}

#[test]
fn active_then_richness_then_builtin_then_plan_break_ties() {
    let mut active = facts("codex", Some("a@x.com"), None);
    active.active = true;
    let mut rich = facts("codex", Some("a@x.com"), None);
    rich.richness = 2;
    let mut builtin = facts("codex", Some("a@x.com"), None);
    builtin.builtin = true;
    let big = facts("codex", Some("a@x.com"), Some("pro"));
    let plain = facts("codex", Some("a@x.com"), None);
    let g = groups(&[plain, big, builtin, rich, active]);
    assert_eq!(g[0].1, vec![4, 3, 2, 1, 0]);
}

#[test]
fn never_merges_across_scopes_or_without_an_email_or_when_not_mergeable() {
    let mut key = facts("claude", Some("a@x.com"), None);
    key.mergeable = false;
    let rows = vec![
        facts("claude", Some("a@x.com"), None),
        facts("codex", Some("a@x.com"), None),
        facts("claude", None, None),
        facts("claude", Some("not an email"), None),
        key,
    ];
    assert_eq!(groups(&rows).len(), 5);
}

#[test]
fn plan_tiers() {
    let r = |p: Option<&str>| plan_tier_rank(p);
    assert!(r(Some("ultra")) > r(Some("max")));
    assert!(r(Some("max_20x")) > r(Some("max_5x")));
    assert!(r(Some("max")) > r(Some("pro")));
    assert!(r(Some("plus")) > r(Some("free")));
    assert!(r(Some("free")) > r(None));
    assert!(r(Some("enterprise")) > r(Some("team")));
}

#[test]
fn account_kinds() {
    assert_eq!(account_kind_of_plan(Some("max_20x")), Some("personal"));
    assert_eq!(account_kind_of_plan(Some("Plus")), Some("personal"));
    assert_eq!(account_kind_of_plan(Some("team")), Some("team"));
    assert_eq!(account_kind_of_plan(Some("enterprise")), Some("enterprise"));
    assert_eq!(account_kind_of_plan(Some("  ")), None);
}

/// One email with a personal Plus and a Team workspace is two accounts; a row with no plan joins
/// the first kind seen.
#[test]
fn personal_and_org_accounts_of_one_email_stay_apart() {
    let rows = vec![
        facts("codex", Some("a@x.com"), Some("plus")),
        facts("codex", Some("a@x.com"), Some("team")),
        facts("codex", Some("a@x.com"), None),
        facts("codex", Some("a@x.com"), Some("pro")),
    ];
    let g = groups(&rows);
    assert_eq!(g.len(), 2);
    assert_eq!(g[0].1.len(), 3);
    assert!(g[0].1.contains(&2));
    assert_eq!(g[1].1, vec![1]);
    let only_team =
        vec![facts("codex", Some("a@x.com"), Some("team")), facts("codex", Some("a@x.com"), None)];
    assert_eq!(groups(&only_team).len(), 1);
}

#[test]
fn the_page_reads_the_keys_on_settings_rows_and_the_swift_and_rust_converters_keep_them() {
    // The converters (cmux-config `app_ops::models::connection`, SettingsModels.swift) map these
    // snake_case names to mergeKey/mergeRank/planRank; this pins the names they read.
    let state = state_dir("names");
    let mut rows = vec![connection("codex-login", "codex-login", "codex", Some("a@x.com"), None)];
    annotate_connections(&state, &mut rows);
    for name in ["merge_key", "merge_rank", "plan_rank"] {
        assert!(rows[0].get(name).is_some(), "{name}");
    }
}
