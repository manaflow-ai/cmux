use super::*;

/// `inbox_reply` with `action: "ack"`: acknowledge the thread's condition instead of answering.
pub(super) async fn ack(
    daemon: &Arc<Client>,
    session: &str,
    thread: Option<&str>,
    args: &Value,
) -> Value {
    let Some(thread) = thread else {
        return error_result("thread is required".to_owned());
    };
    let reply = daemon
        .request(
            method::MUX_INBOX_ACK,
            json!({"sessionId": session, "threadId": thread, "why": args.get("why").and_then(Value::as_str)}),
        )
        .await;
    match reply {
        Ok(v) => ok(
            format!(
                "Acknowledged {}.",
                v.get("condition").and_then(Value::as_str).unwrap_or(thread)
            ),
            v,
        ),
        Err(e) => refusal(e),
    }
}
