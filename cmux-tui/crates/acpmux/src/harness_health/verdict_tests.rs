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
