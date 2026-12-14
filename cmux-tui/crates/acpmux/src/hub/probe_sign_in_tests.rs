//! A probe refused for the agent's own sign-in is marked `probeSignIn` on both picker lists
//! (`_acpmux/models`, `_acpmux/harnesses`), so the picker offers that harness's login on this
//! daemon's own reading of the refusal (`recovery::probe_wants_sign_in`), never on its own copy of
//! the words. The person's Nightly, 2026-12-14: Cursor's tab read "Unavailable" with a Refresh
//! models row that could not help, where a sign-in was the only fix.

use super::*;

async fn rows(h: &Hub) -> (Value, Value) {
    let models = h.models_catalog().await;
    let model_row = models["harnesses"]
        .as_array()
        .unwrap()
        .iter()
        .find(|entry| entry["harness"] == "acme")
        .cloned()
        .unwrap();
    let harnesses = h.harnesses_view().await;
    (model_row, harnesses["harnesses"]["acme"].clone())
}

#[tokio::test]
async fn a_probe_refused_for_a_sign_in_is_marked_for_the_picker() {
    for reason in [
        "Authentication required (code -32000)",
        "Authentication required. Please run 'agent login' first, then call authenticate() with \
         methodId 'cursor_login'. (code -32000)",
        // Words the daemon reads as a sign-in that the picker's own pattern never matched.
        "OAuth token has expired",
        "Not logged in · Please run /login",
        "authentication_failed",
    ] {
        let h = hub(&["acme-acp"]);
        h.record_probe_error("acme", reason.into()).await;
        let (model_row, harness_row) = rows(&h).await;
        assert_eq!(model_row["probeError"], json!(reason), "{reason}");
        assert_eq!(model_row["probeSignIn"], json!(true), "_acpmux/models: {reason}");
        assert_eq!(harness_row["probeSignIn"], json!(true), "_acpmux/harnesses: {reason}");
    }
}

#[tokio::test]
async fn a_probe_failure_no_login_clears_is_not_marked() {
    for reason in [
        "the model probe timed out after 60 s",
        // A provider key or connection is set up elsewhere (Models), not by the agent's login.
        "Gemini API key is missing or not configured.",
        "Connect OpenRouter in Models",
        "HTTP 503: authentication_failed",
    ] {
        let h = hub(&["acme-acp"]);
        h.record_probe_error("acme", reason.into()).await;
        let (model_row, harness_row) = rows(&h).await;
        assert!(model_row.get("probeSignIn").is_none(), "_acpmux/models: {reason}");
        assert!(harness_row.get("probeSignIn").is_none(), "_acpmux/harnesses: {reason}");
    }
}
