//! ACP `elicitation/create` (`hub/elicitation.rs`): Antigravity's `ask_question`
//! and generic ACP form elicitations become blocking acpmux questions that only
//! a person answers (never auto-approved by policy) and return ACP
//! `CreateElicitationResponse` payloads.

use super::*;

async fn start(c: &mut TestClient, prompt: &str) -> (String, Value) {
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.next += 1;
    let prompt_id = c.next;
    c.tx.send(
        Message::request(
            prompt_id,
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": prompt}]}),
        )
        .to_line(),
    )
    .await
    .unwrap();
    let pending = c.wait_for(method::MUX_PERMISSION_PENDING, |_| true).await;
    (id, pending)
}

fn option_of_kind(pending: &Value, kind: &str) -> String {
    pending["request"]["options"]
        .as_array()
        .unwrap()
        .iter()
        .find(|o| o["kind"] == kind)
        .unwrap()["optionId"]
        .as_str()
        .unwrap()
        .to_owned()
}

#[tokio::test]
async fn elicitation_question_blocks_under_approve_all_and_returns_option_const() {
    let (hub, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let (id, pending) = start(&mut c, "elicit-question: Which approach?").await;
    let question = &pending["request"]["toolCall"]["_meta"]["acpmux"]["question"];
    assert_eq!(question["harness"], "codex");
    assert_eq!(question["items"].as_array().unwrap().len(), 1);
    assert_eq!(question["items"][0]["id"], "q1");
    assert_eq!(question["items"][0]["prompt"], "Which approach?");
    assert_eq!(question["items"][0]["allowsOther"], true);
    let session = hub.resolve(&id).unwrap();
    assert_eq!(hub.session_summary(&session)["status"], "waiting");

    let pid = pending["permissionId"].as_str().unwrap();
    let answer = option_of_kind(&pending, "allow_once");
    c.request(
        method::MUX_PERMISSION_RESPOND,
        json!({"sessionId": id, "permissionId": pid, "optionId": answer,
               "answers": {"q1": {"answers": ["Option A"]}}}),
    )
    .await
    .unwrap();
    c.wait_for(method::MUX_EVENT, |p| p["kind"] == "turn_end").await;
    assert_eq!(
        hub.session_summary(&session)["preview"],
        r#"elicit {"action": "accept", "content": {"q1": "opt_a"}}"#
    );
}

#[tokio::test]
async fn elicitation_question_write_in_maps_to_other_key() {
    let (hub, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let (id, pending) = start(&mut c, "elicit-question: Which approach?").await;
    let pid = pending["permissionId"].as_str().unwrap();
    let answer = option_of_kind(&pending, "allow_once");
    c.request(
        method::MUX_PERMISSION_RESPOND,
        json!({"sessionId": id, "permissionId": pid, "optionId": answer,
               "answers": {"q1": {"answers": ["Custom choice"]}}}),
    )
    .await
    .unwrap();
    c.wait_for(method::MUX_EVENT, |p| p["kind"] == "turn_end").await;
    let session = hub.resolve(&id).unwrap();
    assert_eq!(
        hub.session_summary(&session)["preview"],
        r#"elicit {"action": "accept", "content": {"q1_other": "Custom choice"}}"#
    );
}

#[tokio::test]
async fn elicitation_question_declined_returns_decline() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let (id, pending) = start(&mut c, "elicit-question: Which approach?").await;
    let pid = pending["permissionId"].as_str().unwrap();
    let decline = option_of_kind(&pending, "reject_once");
    c.request(
        method::MUX_PERMISSION_RESPOND,
        json!({"sessionId": id, "permissionId": pid, "optionId": decline}),
    )
    .await
    .unwrap();
    c.wait_for(method::MUX_EVENT, |p| p["kind"] == "turn_end").await;
    let session = hub.resolve(&id).unwrap();
    assert_eq!(hub.session_summary(&session)["preview"], r#"elicit {"action": "decline"}"#);
}

#[tokio::test]
async fn elicitation_question_pending_at_cancel_returns_cancel() {
    let (hub, mut c) = setup(PermissionPolicy::Ask).await;
    let (id, _pending) = start(&mut c, "elicit-question: Which approach?").await;
    c.tx.send(Message::notification(method::SESSION_CANCEL, json!({"sessionId": id})).to_line())
        .await
        .unwrap();
    c.wait_for(method::MUX_EVENT, |p| p["kind"] == "turn_end").await;
    let session = hub.resolve(&id).unwrap();
    assert_eq!(hub.session_summary(&session)["preview"], r#"elicit {"action": "cancel"}"#);
}
