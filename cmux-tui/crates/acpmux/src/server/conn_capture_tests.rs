use super::*;

fn state() -> Value {
    json!({"v": 1, "hello": {"protocolVersion": 1, "clientInfo": {"name": "t"}}, "chats": [
        {"id": "a", "cursor": 7, "kinds": ["transcript"], "hidden": false, "idle": true, "quiet": false, "omitTb": false},
        {"id": "b", "cursor": 0, "kinds": null, "hidden": true, "idle": false, "quiet": true, "omitTb": true},
    ]})
}

#[test]
fn a_frame_replays_the_hello_and_each_chat_from_its_cursor() {
    let replay = replay(&state()).unwrap();
    assert_eq!(replay.expect, ["cst1:init", "cst1:att:0:7", "cst1:att:1:0"]);
    let lines: Vec<Value> = replay.lines.iter().map(|l| serde_json::from_str(l).unwrap()).collect();
    assert_eq!(lines[0]["method"], "initialize");
    assert_eq!(lines[0]["params"]["clientInfo"]["name"], "t");
    assert_eq!(lines[1]["method"], "_acpmux/attach");
    assert_eq!(lines[1]["params"]["sessionId"], "a");
    assert_eq!(lines[1]["params"]["afterSeq"], 7);
    assert_eq!(lines[1]["params"]["attending"], false);
    assert_eq!(lines[1]["params"]["kinds"], json!(["transcript"]));
    assert_eq!(lines[2]["params"]["visible"], false);
    assert_eq!(lines[2]["params"]["quietHidden"], true);
    assert!(lines[2]["params"].get("kinds").is_none());
}

#[test]
fn a_frame_of_another_version_is_not_replayed() {
    // v1 (chats only) and v2 (chats and held prompts) are both this build's; v3 is another's.
    let mut other = state();
    other["v"] = json!(3);
    assert!(replay(&other).is_none());
    other["v"] = json!(0);
    assert!(replay(&other).is_none());
}

#[tokio::test]
async fn the_replay_replies_stay_from_the_client_and_its_pages_go_as_events() {
    let (out, mut seen) = mpsc::channel::<String>(16);
    let (tx, task) = filter(vec!["cst1:init".into(), "cst1:att:0:7".into()], out);
    tokio::spawn(task);
    // Live traffic that arrives before the replies waits for them.
    tx.send("live\n".into()).await.unwrap();
    tx.send(json!({"jsonrpc": "2.0", "id": "cst1:init", "result": {}}).to_string()).await.unwrap();
    let page = json!({"hasMore": false, "events": [
        {"sessionId": "a", "seq": 8, "kind": "k"}, {"sessionId": "a", "seq": 9, "kind": "k"}]});
    tx.send(json!({"jsonrpc": "2.0", "id": "cst1:att:0:7", "result": page}).to_string())
        .await
        .unwrap();
    tx.send("after\n".into()).await.unwrap();
    let mut lines = Vec::new();
    for _ in 0..4 {
        lines.push(seen.recv().await.unwrap());
    }
    let first: Value = serde_json::from_str(&lines[0]).unwrap();
    assert_eq!(first["method"], "_acpmux/event");
    assert_eq!(first["params"]["seq"], 8);
    assert_eq!(first["params"]["prev"], 7);
    let second: Value = serde_json::from_str(&lines[1]).unwrap();
    assert_eq!(second["params"]["prev"], 8);
    assert_eq!(&lines[2..], ["live\n", "after\n"]);
}

#[tokio::test]
async fn a_replay_page_with_more_to_read_ends_the_connection() {
    let (out, mut seen) = mpsc::channel::<String>(16);
    let (tx, task) = filter(vec!["cst1:att:0:7".into()], out);
    tokio::spawn(task);
    let page = json!({"hasMore": true, "events": []});
    tx.send(json!({"jsonrpc": "2.0", "id": "cst1:att:0:7", "result": page}).to_string())
        .await
        .unwrap();
    assert!(seen.recv().await.is_none());
}

#[tokio::test]
async fn a_live_record_the_replay_pages_carried_goes_once() {
    let (out, mut seen) = mpsc::channel::<String>(16);
    let (tx, task) = filter(vec!["cst1:att:0:7".into()], out);
    tokio::spawn(task);
    let live = |seq: u64| {
        Message::notification(method::MUX_EVENT, json!({"sessionId": "a", "seq": seq})).to_line()
    };
    tx.send(live(9)).await.unwrap();
    let page = json!({"hasMore": false, "events": [
        {"sessionId": "a", "seq": 8, "kind": "k"}, {"sessionId": "a", "seq": 9, "kind": "k"}]});
    tx.send(json!({"jsonrpc": "2.0", "id": "cst1:att:0:7", "result": page}).to_string())
        .await
        .unwrap();
    tx.send(live(9)).await.unwrap();
    tx.send(live(10)).await.unwrap();
    let mut seqs = Vec::new();
    for _ in 0..3 {
        let line: Value = serde_json::from_str(&seen.recv().await.unwrap()).unwrap();
        seqs.push(line["params"]["seq"].as_u64().unwrap());
    }
    assert_eq!(seqs, [8, 9, 10]);
}

#[tokio::test]
async fn status_reaches_a_restored_client_while_attach_waits_for_the_store() {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    // Leave the store loading. Neither chat in the frame has a UUID, so neither
    // attach can finish via a point lookup, but the daemon can answer status.
    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new_loading(config, store, crate::mailbox::Mailbox::memory());
    let (mut client, server) = tokio::net::UnixStream::pair().unwrap();
    let serving = tokio::spawn(crate::server::stream::serve_stream_from(
        hub.clone(),
        server,
        None,
        false,
        crate::sender_harness::SocketPeer::Unknown,
        None,
        Some(state()),
    ));
    let request = Message::request(9, method::MUX_STATUS, json!({})).to_line();
    client.write_all(request.as_bytes()).await.unwrap();
    let mut line = String::new();
    tokio::time::timeout(Duration::from_secs(2), BufReader::new(client).read_line(&mut line))
        .await
        .expect("status waited for the replayed attaches")
        .unwrap();
    serving.abort();
    let reply: Value = serde_json::from_str(&line).unwrap();
    assert_eq!(reply["id"], 9);
    assert_eq!(reply["result"]["personInstance"], json!(hub.run_id()));
}
