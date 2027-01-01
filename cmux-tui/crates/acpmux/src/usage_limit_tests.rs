//! Unit tests for account usage-limit & quota-exhaustion classification (`usage_limit.rs`) and
//! its structured `switch_account_retry` action hint through `recovery::annotate`.

use super::*;
use crate::recovery::{annotate, kind};
use crate::rpc::RpcError;
use serde_json::json;

#[test]
fn antigravity_individual_quota_reached_classifies_as_usage_limit_with_switch_account_hint() {
    let msg = "Individual quota reached. Please upgrade your subscription to continue.";
    let limit = account_limit(msg).expect("individual quota reached must classify");
    assert_eq!(limit.kind, AccountLimitKind::UsageLimit);
    assert_eq!(limit.error_kind(), kind::USAGE_LIMIT);
    assert_eq!(limit.window, None);
    assert_eq!(limit.resets, None);

    let details = limit.details();
    assert_eq!(details.get("action"), Some(&json!(SWITCH_ACCOUNT_RETRY_ACTION)));

    let mut err = RpcError::internal(msg);
    annotate(&mut err, None);
    let data = err.data.expect("recovery::annotate must attach typed data");
    assert_eq!(data["errorKind"], kind::USAGE_LIMIT);
    assert_eq!(data["details"]["action"], SWITCH_ACCOUNT_RETRY_ACTION);
    let rec = data["recovery"].as_str().unwrap();
    assert!(rec.contains("another account"), "{rec}");
}

#[test]
fn antigravity_capacity_and_quota_reset_windows_are_extracted() {
    let msg = "You have exhausted your capacity on this model. Your quota will reset after 2h 15m.";
    let limit = account_limit(msg).expect("model capacity exhaustion must classify");
    assert_eq!(limit.kind, AccountLimitKind::UsageLimit);
    assert_eq!(limit.resets.as_deref(), Some("after 2h 15m"));
    let details = limit.details();
    assert_eq!(details["action"], SWITCH_ACCOUNT_RETRY_ACTION);
    assert_eq!(details["resets"], "after 2h 15m");
    assert_eq!(
        limit.what_happened(Some("agy")),
        "Antigravity's account hit its usage limit; it resets after 2h 15m."
    );

    let daily = account_limit("Daily quota reached. Your quota will reset in 3h.")
        .expect("daily quota reached must classify");
    assert_eq!(daily.window.as_deref(), Some("daily"));
    assert_eq!(daily.resets.as_deref(), Some("in 3h"));
    assert_eq!(daily.details()["limitWindow"], "daily");
    assert_eq!(daily.details()["action"], SWITCH_ACCOUNT_RETRY_ACTION);
}

#[test]
fn claude_codex_and_disabled_accounts_carry_switch_account_retry_hint() {
    let claude = account_limit("You've hit your weekly limit · resets Nov 27, 7am (UTC)")
        .expect("claude weekly limit");
    assert_eq!(claude.window.as_deref(), Some("weekly"));
    assert_eq!(claude.resets.as_deref(), Some("Nov 27, 7am (UTC)"));
    assert_eq!(claude.details()["action"], SWITCH_ACCOUNT_RETRY_ACTION);

    let codex = account_limit("You've hit your usage limit. Try again at 6:43 PM.")
        .expect("codex usage limit");
    assert_eq!(codex.resets.as_deref(), Some("6:43 PM"));
    assert_eq!(codex.details()["action"], SWITCH_ACCOUNT_RETRY_ACTION);

    let disabled = account_limit("This organization has been disabled.").expect("disabled account");
    assert_eq!(disabled.kind, AccountLimitKind::Disabled);
    assert_eq!(disabled.error_kind(), kind::ACCOUNT_DISABLED);
    assert_eq!(disabled.details()["action"], SWITCH_ACCOUNT_RETRY_ACTION);
}

#[test]
fn non_account_quotas_and_rate_limits_are_not_misclassified() {
    for message in [
        "quota exceeded for this project",
        "Disk quota exceeded (os error 122)",
        "API Error: 429 rate_limit_error: This request would exceed your account's rate limit.",
        r#"{"error":{"code":"usage.included_reached","message":"usage limit reached"}}"#,
        "Request rejected (429) · no non-exhausted claude accounts available",
        "You've hit your context token limit",
    ] {
        assert_eq!(account_limit(message), None, "must not classify as account limit: {message}");
    }
}

#[test]
fn harness_name_recognizes_antigravity_and_agy_aliases() {
    assert_eq!(harness_name("agy"), "Antigravity");
    assert_eq!(harness_name("antigravity"), "Antigravity");
    assert_eq!(harness_name("antigravity-2"), "Antigravity");
    assert_eq!(harness_name("claude-sr"), "Claude");
    assert_eq!(harness_name("codex"), "Codex");
}
