use super::tests::{Loopback, call, machine_b};
use super::*;

#[tokio::test]
async fn a_forward_event_read_can_wait_for_a_new_holder_record() {
    let holder = machine_b();
    let made = call(
        &holder,
        method::SESSION_NEW,
        json!({"cwd": std::env::temp_dir(), "mcpServers": [],
            "_meta": {"acpmux": {"harness": "fake", "name": "wait-event"}}}),
    )
    .await;
    let id = made["sessionId"].as_str().unwrap();
    let session = holder.resolve(id).unwrap();
    let dir = tempfile::tempdir().unwrap();
    let mesh = Loopback::new(&holder, dir.path(), "person-1");
    let snapshot =
        read(&mesh, "machine-b", id, method::MUX_ATTACH, &json!({"afterSeq": 0})).await.unwrap();
    let after = snapshot["pageThrough"].as_u64().unwrap();

    let ask = json!({"afterSeq": after, "waitAfterSeqMs": 5000});
    let page = read(&mesh, "machine-b", id, method::MUX_EVENTS, &ask);
    tokio::pin!(page);
    assert!(futures::poll!(&mut page).is_pending(), "snapshot already returned");

    let event = holder.append(
        &session,
        "in",
        "session_update",
        json!({"method": "session/update", "params": {"sessionId": id,
            "update": {"sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": "after snapshot"}}}}),
    );
    let page = tokio::time::timeout(Duration::from_secs(2), page).await.unwrap().unwrap();
    assert_eq!(page["waitedForEvents"], true, "{page}");
    assert_eq!(page["events"][0]["seq"], event.seq, "{page}");
    assert_eq!(page["pageThrough"], event.seq, "{page}");
}
