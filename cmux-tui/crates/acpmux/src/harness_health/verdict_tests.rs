use super::*;
use serde_json::json;

fn row(path: Option<&str>, channel: &str, auth: &str, outdated: bool) -> HarnessHealth {
    serde_json::from_value(json!({
        "id": "claude",
        "program": "claude",
        "path": path,
        "channel": channel,
        "outdated": outdated,
        "auth": auth,
        "checkedAt": 0,
    }))
    .unwrap()
}

#[test]
fn a_program_not_on_this_mac_is_missing() {
    assert_eq!(row(None, "missing", "unknown", false).verdict(), Verdict::Missing);
    // Missing wins over every other state: nothing to sign in to or update.
    assert_eq!(row(None, "npm", "signedOut", true).verdict(), Verdict::Missing);
}

#[test]
fn a_launcher_is_never_missing() {
    assert_eq!(row(None, "launcher", "signedIn", false).verdict(), Verdict::Ready);
}

#[test]
fn installed_with_evidence_of_sign_out_is_installed_signed_out() {
    assert_eq!(
        row(Some("/bin/claude"), "native", "signedOut", false).verdict(),
        Verdict::SignedOut
    );
    assert_eq!(row(Some("/bin/claude"), "native", "expired", true).verdict(), Verdict::SignedOut);
}

#[test]
fn an_unknown_sign_in_is_not_signed_out() {
    // Claude and Codex installed with no auth check: they run, and no surface offers Install.
    assert_eq!(row(Some("/bin/claude"), "native", "unknown", false).verdict(), Verdict::Ready);
}

#[test]
fn outdated_and_signed_in_needs_update() {
    assert_eq!(row(Some("/bin/codex"), "npm", "signedIn", true).verdict(), Verdict::NeedsUpdate);
    assert_eq!(row(Some("/bin/codex"), "npm", "signedIn", false).verdict(), Verdict::Ready);
}

#[test]
fn the_health_answer_carries_each_rows_verdict() {
    let rows = [
        row(None, "missing", "unknown", false),
        row(Some("/bin/claude"), "native", "signedIn", false),
    ];
    let answered = with_verdicts(&rows);
    assert_eq!(answered[0]["verdict"], "missing");
    assert_eq!(answered[1]["verdict"], "ready");
    // Every field the surfaces read today is still there.
    assert_eq!(answered[1]["auth"], "signedIn");
    assert_eq!(answered[1]["path"], "/bin/claude");
}

// Cursor installed and signed out on the person's Nightly (2026-12-14): its health check ran at
// daemon start, before Cursor's model probe answered "Authentication required", and kept
// `auth: unknown` (verdict ready) until the next check. The picker found no Sign In and read
// Unavailable with Refresh models. A later probe refusal that names a sign-in is the evidence.
#[test]
fn a_probe_refusal_after_the_check_reads_signed_out() {
    let mut cursor = row(Some("/bin/cursor-agent"), "native", "unknown", false);
    cursor.id = "cursor".to_owned();
    let errors = std::collections::HashMap::from([(
        "cursor".to_owned(),
        "Authentication required (code -32000)".to_owned(),
    )]);
    let rows = with_probe_refusals(vec![cursor], &errors);
    assert_eq!(rows[0].auth, Auth::SignedOut);
    assert_eq!(rows[0].verdict(), Verdict::SignedOut);
    assert_eq!(rows[0].auth_detail.as_deref(), Some("Authentication required (code -32000)"));
}

#[test]
fn a_probe_error_never_overrides_a_known_sign_in_or_a_transport_failure() {
    let mut signed_in = row(Some("/bin/claude"), "native", "signedIn", false);
    signed_in.id = "claude".to_owned();
    let mut timed_out = row(Some("/bin/kiro-cli"), "native", "unknown", false);
    timed_out.id = "kiro".to_owned();
    let errors = std::collections::HashMap::from([
        ("claude".to_owned(), "Authentication required".to_owned()),
        ("kiro".to_owned(), "the model probe timed out after 50 s".to_owned()),
    ]);
    let rows = with_probe_refusals(vec![signed_in, timed_out], &errors);
    assert_eq!(rows[0].auth, Auth::SignedIn);
    assert_eq!(rows[1].auth, Auth::Unknown);
    assert_eq!(rows[1].verdict(), Verdict::Ready);
}

#[test]
fn openrouter_connect_probe_refusal_marks_unknown_row_signed_out() {
    let mut openrouter = row(Some("/bin/opencode"), "native", "unknown", false);
    openrouter.id = "openrouter".to_owned();
    let errors = std::collections::HashMap::from([(
        "openrouter".to_owned(),
        "Connect OpenRouter in Models".to_owned(),
    )]);
    let rows = with_probe_refusals(vec![openrouter], &errors);
    assert_eq!(rows[0].auth, Auth::SignedOut);
    assert_eq!(rows[0].verdict(), Verdict::SignedOut);
}
