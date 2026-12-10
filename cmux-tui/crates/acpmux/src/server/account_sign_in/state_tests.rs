use super::*;
use crate::account_lifecycle::{Mark, SignIn};

fn row(id: &str, family: &str, signed_in: bool) -> Value {
    json!({"id": id, "family": family, "name": id, "signedIn": signed_in, "enabled": true, "builtin": false})
}

fn signing(login: &str, family: &str, expires: u64) -> Mark {
    Mark {
        state: State::SigningIn,
        family: family.into(),
        at_ms: 1,
        sign_in: Some(SignIn {
            login_id: login.into(),
            url: "https://auth.openai.com/codex/device".into(),
            user_code: Some("ABCD-EFGH".into()),
            auto_url: None,
            needs_code: false,
            expires_at_ms: expires,
        }),
        problem: None,
    }
}

#[test]
fn a_row_carries_its_kind_and_the_state_its_files_say() {
    let mut builtin = row("codex-login", "codex", true);
    builtin["builtin"] = json!(true);
    let v = account_view(&builtin, None, 10, None);
    assert_eq!(v["kind"], "login");
    assert_eq!(v["state"], "signedIn");
    assert!(v.get("signIn").is_none());
    let mut key = row("or-1", "openrouter", true);
    key["key"] = json!(true);
    assert_eq!(account_view(&key, None, 10, None)["kind"], "key");
    assert_eq!(account_view(&row("github:me", "github", true), None, 10, None)["kind"], "github");
    assert_eq!(
        account_view(&row("claude-2", "claude", false), None, 10, None)["kind"],
        "subscription"
    );
}

#[test]
fn a_running_sign_in_shows_its_card_on_its_row() {
    let mark = signing("L1", "codex", 1_000);
    let v = account_view(&row("codex-2", "codex", false), Some(&mark), 10, None);
    assert_eq!(v["state"], "signingIn");
    assert_eq!(v["signIn"]["loginId"], "L1");
    assert_eq!(v["signIn"]["userCode"], "ABCD-EFGH");
}

#[test]
fn an_add_whose_sign_in_runs_is_listed_until_it_ends() {
    let rows = vec![row("codex-login", "codex", true)];
    let mut marks = HashMap::new();
    marks.insert("codex-3".to_owned(), signing("L3", "codex", 1_000));
    let none = |_: &Value| None;
    let p = provider("codex", Some(true), &rows, &marks, 10, &none);
    let ids: Vec<&str> =
        p["accounts"].as_array().unwrap().iter().map(|a| a["id"].as_str().unwrap()).collect();
    assert_eq!(ids, ["codex-login", "codex-3"]);
    assert_eq!(p["accounts"][1]["state"], "signingIn");
    assert_eq!(p["ways"], json!(["browser", "device", "key"]));
    // Past its expiry it is gone; another family never shows it.
    let p = provider("codex", Some(true), &rows, &marks, 2_000, &none);
    assert_eq!(p["accounts"].as_array().unwrap().len(), 1);
    let p = provider("claude", Some(true), &rows, &marks, 10, &none);
    assert!(p["accounts"].as_array().unwrap().is_empty());
}

#[test]
fn an_expired_row_clears_once_its_credential_is_newer() {
    let rows = vec![row("claude-login", "claude", true)];
    let mut marks = HashMap::new();
    marks.insert(
        "claude-login".to_owned(),
        Mark {
            state: State::Expired,
            family: "claude".into(),
            at_ms: 100,
            sign_in: None,
            problem: None,
        },
    );
    let old = |_: &Value| Some(50);
    let new = |_: &Value| Some(150);
    assert_eq!(
        provider("claude", Some(true), &rows, &marks, 200, &old)["accounts"][0]["state"],
        "expired"
    );
    assert_eq!(
        provider("claude", Some(true), &rows, &marks, 200, &new)["accounts"][0]["state"],
        "signedIn"
    );
}

#[test]
fn families_follow_the_readiness_order_then_the_rows() {
    let rows = vec![row("or-1", "openrouter", true), row("claude-2", "claude", true)];
    assert_eq!(
        families(&json!({}), &rows),
        ["github", "codex", "claude", "antigravity", "opencode", "openrouter"]
    );
    assert_eq!(
        families(&json!({"families": ["openrouter", "claude"]}), &rows),
        ["claude", "openrouter"]
    );
}

#[test]
fn own_logins_have_their_ids() {
    assert_eq!(own_login_id("codex"), crate::routes::CODEX_LOGIN_ROUTE_ID);
    assert_eq!(own_login_id("claude"), "claude-login");
    assert_eq!(own_login_id("opencode"), "opencode");
}

#[test]
fn a_model_the_account_does_not_list_is_unavailable_for_it() {
    let mut entry = json!({"harness": "codex", "models": [
        {"id": "default"},
        {"id": "gpt-6.2-sol"},
        {"id": "gpt-6.1-sol", "aliases": ["gpt-6.1"]},
        {"id": "gpt-6-mini", "unavailable": "already"},
    ]});
    mark_for_account(&mut entry, &["gpt-6.1".to_owned()]);
    let m = entry["models"].as_array().unwrap();
    assert!(m[0].get("unavailable").is_none());
    assert!(m[1]["unavailable"].is_string());
    assert!(m[2].get("unavailable").is_none());
    assert_eq!(m[3]["unavailable"], "already");
}
