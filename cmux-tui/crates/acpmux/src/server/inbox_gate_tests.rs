#![cfg(acpmux_tests_server)]
//! Who reads a chat's held messages (`_acpmux/inbox_threads`, `_acpmux/inbox_thread`): the
//! person, on the app's own pane too. The pane (`Origin::LocalApp`) never sends
//! `_acpmux/person_prove`, so a gate on `is_person` alone refused its held messages panel, and it
//! said only "Couldn't read the held messages. Try again" (Leo, 2026-11-22: "the thing here on
//! expansion also doesn't work, and it gives a (im assuming) useless "try again.""). A remote
//! page that proved no person still reads nothing.

use super::Origin;
use super::ack_latency_bench::Client;
use crate::config::{Config, StoreMode};
use crate::rpc::method;
use serde_json::json;
use std::sync::Arc;

fn hub() -> Arc<crate::hub::Hub> {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let meta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "busy", "name": "busy", "title": "busy",
        "harness": "fake", "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2
    }))
    .unwrap();
    store.save(&meta).unwrap();
    crate::hub::Hub::new(config, store)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_apps_pane_reads_the_held_messages_and_an_unproven_page_does_not() {
    let hub = hub();
    let params = json!({"sessionId": "busy"});
    let thread = json!({"sessionId": "busy", "threadId": "runners"});
    let pane = Client::on(&hub, Origin::LocalApp).await;
    let (reply, _) = pane.call(method::MUX_INBOX_THREADS, params.clone()).await;
    assert_eq!(reply["result"]["sessionId"], "busy", "{reply}");
    assert!(reply["result"]["surge"].is_object(), "{reply}");
    let (reply, _) = pane.call(method::MUX_INBOX_THREAD, thread.clone()).await;
    assert!(reply.get("error").is_none(), "the pane opens a thread: {reply}");

    let page = Client::on(&hub, Origin::Web).await;
    let (reply, _) = page.call(method::MUX_INBOX_THREADS, params).await;
    assert!(reply.get("result").is_none(), "an unproven page reads nothing: {reply}");
}

#[tokio::test]
async fn gathered_fyi_request_keeps_its_batch_flag_in_the_inbox_journal() {
    use crate::rpc::Message;
    use serde_json::Value;
    use std::time::Duration;
    use tokio::sync::mpsc;

    let hub = hub();
    let session = hub.resolve("busy").unwrap();
    // An established chat: first-work admission intentionally bypasses the inbox.
    hub.edit_test_meta(&session, |meta| meta.turn_count = 1);
    let (input, incoming) = mpsc::channel(8);
    let (output, mut outgoing) = mpsc::channel::<String>(32);
    let server =
        tokio::spawn(super::serve_connection_with(hub.clone(), incoming, output, Origin::Local));
    input
        .send(
            Message::request(
                1,
                method::INITIALIZE,
                json!({"protocolVersion": 1, "clientInfo": {
                    "name": crate::peer::CLIENT_NAME, "version": "0"
                }}),
            )
            .to_line(),
        )
        .await
        .unwrap();

    for (request_id, prompt_id, gather) in [(2, "gathered-fyi", true), (3, "ordinary-fyi", false)] {
        // Exercise the wire metadata, not a preconstructed provenance object: requests.rs
        // must validate this flag and carry it across the provenance conversion.
        input
            .send(
                Message::request(
                    request_id,
                    method::SESSION_PROMPT,
                    json!({
                        "sessionId": "busy",
                        "prompt": [{"type": "text", "text": prompt_id}],
                        "_meta": {"acpmux": {
                            "promptId": prompt_id, "fromAgent": "bridge",
                            "class": "fyi", "steer": true, "gather": gather
                        }}
                    }),
                )
                .to_line(),
            )
            .await
            .unwrap();
        tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                let line = outgoing.recv().await.expect("connection remains open");
                let message: Value = serde_json::from_str(&line).unwrap();
                assert!(message.get("error").is_none(), "request refused: {message}");
                if message["method"] == method::MUX_PROMPT_ACCEPTED
                    && message["params"]["promptId"] == prompt_id
                {
                    assert_eq!(message["params"]["inbox"], true, "{message}");
                    break;
                }
            }
        })
        .await
        .expect("FYI admission acknowledges without waiting for delivery");

        let events = hub.events("busy", 0, 100).unwrap();
        let admitted = events
            .iter()
            .find(|event| event.kind == "inbox" && event.msg["promptId"] == prompt_id)
            .expect("accepted FYI is journaled");
        assert_eq!(admitted.msg["class"], "fyi");
        assert_eq!(
            admitted.msg.pointer("/_meta/provenance/gather") == Some(&json!(true)),
            gather,
            "wire gather flag survives admission: {:?}",
            admitted.msg
        );
    }
    // These are held FYIs: no real harness is needed or launched by this transport test.
    assert!(!hub.events("busy", 0, 100).unwrap().iter().any(|event| event.kind == "user_message"));
    server.abort();
}

/// A tool's FYI notice under a supersede key (`acpmux send --notice --class fyi --supersede K`),
/// as the land queue sends "was handed to ... and no verdict has come back" lines: the inbox takes
/// it, where it waits for the chat's next notice and wakes no one. The supersede key kept it out
/// of the inbox, so it queued as a prompt and an idle chat ran a turn on it within seconds: 48
/// such turns in 24 h on one host (2026-11-29), each one an FYI its sender said wakes nobody.
/// The inbox's fold (`inbox_fold.rs`) gives the key's meaning there: the newest notice of a
/// thread replaces the older ones nothing holds. Another agent's plain message under a key still
/// takes the queue, whose supersede replaces it.
#[tokio::test]
async fn a_tools_fyi_notice_under_a_supersede_key_waits_in_the_inbox_and_starts_no_turn() {
    use crate::rpc::Message;
    use serde_json::Value;
    use std::time::Duration;
    use tokio::sync::mpsc;

    let hub = hub();
    let session = hub.resolve("busy").unwrap();
    // An established chat: first-work admission intentionally bypasses the inbox.
    hub.edit_test_meta(&session, |meta| meta.turn_count = 1);
    let (input, incoming) = mpsc::channel(8);
    let (output, mut outgoing) = mpsc::channel::<String>(32);
    let server =
        tokio::spawn(super::serve_connection_with(hub.clone(), incoming, output, Origin::Local));
    input
        .send(
            Message::request(
                1,
                method::INITIALIZE,
                json!({"protocolVersion": 1, "clientInfo": {
                    "name": crate::peer::CLIENT_NAME, "version": "0"
                }}),
            )
            .to_line(),
        )
        .await
        .unwrap();

    let notice = |title: &str| json!({"sender": "land-queue", "severity": "info", "title": title, "host": "host-a"});
    for (request_id, prompt_id) in [(2, "held-1"), (3, "held-2")] {
        let text = format!("[notice from land-queue on host-a] land: {prompt_id}");
        input
            .send(
                Message::request(
                    request_id,
                    method::SESSION_PROMPT,
                    json!({
                        "sessionId": "busy",
                        "prompt": [{"type": "text", "text": text}],
                        "_meta": {"acpmux": {
                            "promptId": prompt_id, "class": "fyi", "pr": 7, "steer": true,
                            "supersede": "land-queue:pr:7", "notice": notice(prompt_id)
                        }}
                    }),
                )
                .to_line(),
            )
            .await
            .unwrap();
        tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                let line = outgoing.recv().await.expect("connection remains open");
                let message: Value = serde_json::from_str(&line).unwrap();
                assert!(message.get("error").is_none(), "request refused: {message}");
                if message["method"] == method::MUX_PROMPT_ACCEPTED
                    && message["params"]["promptId"] == prompt_id
                {
                    assert_eq!(message["params"]["inbox"], true, "{message}");
                    break;
                }
            }
        })
        .await
        .expect("the notice is accepted into the inbox");
    }
    let events = hub.events("busy", 0, 100).unwrap();
    let kinds: Vec<&str> = events.iter().map(|e| e.kind.as_str()).collect();
    assert!(
        !kinds.iter().any(|k| matches!(*k, "queued" | "user_message" | "turn_started")),
        "an FYI notice runs no turn of its own: {kinds:?}"
    );
    let admitted = events
        .iter()
        .find(|e| e.kind == "inbox" && e.msg["promptId"] == "held-2")
        .expect("the newest notice is journaled in the inbox");
    assert_eq!(admitted.msg["class"], "fyi");
    // The newest notice of the thread replaced the older one, as the key asked.
    let thread = admitted.msg["threadId"].as_str().expect("a thread").to_owned();
    let read = hub.inbox_thread(&session, &thread, false);
    let held: Vec<&str> = read["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|m| m["promptId"].as_str())
        .collect();
    assert_eq!(held, ["held-2"], "the key's newest notice alone waits: {read}");
    server.abort();
}
