//! `_acpmux/info` with `sessionIds`: the session list's rows by key, equal once parsed to the
//! rows `_acpmux/sessions` lists, bounded, and a peer's row read here with nothing sent on its
//! link; and `_acpmux/status`'s `closedListed` and `closedRemoteListed`.

use crate::config::{Config, StoreMode};
use crate::hub::Hub;
use crate::rpc::{Message, method};
use crate::server::{Origin, serve_connection_with};
use acpmux_book::gate_rounds::{self, best_p95};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

const PEER_CHAT: &str = "0190f2a4-7c1e-7d3a-9f00-00000000c4a7";
const PEER_CLOSED: &str = "0190f2a4-7c1e-7d3a-9f00-00000000c4a8";

fn memory_hub() -> Arc<Hub> {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(config, store)
}

fn session(hub: &Hub, n: usize, status: &str) -> String {
    let id = crate::god_fixture::chat_id(n);
    let mut meta = crate::god_fixture::session_meta(
        &id,
        &format!("chat-{n}"),
        "/work",
        &crate::god_fixture::agent_session_id(n),
        400,
        1_791_540_000_000 + n as u64,
    );
    meta["status"] = Value::from(status);
    hub.insert_test_session(serde_json::from_value(meta).unwrap());
    id
}

fn peer_rows() -> Vec<Value> {
    vec![
        json!({"sessionId": PEER_CHAT, "name": "lane", "status": "running", "turnCount": 3,
               "updatedAt": 5, "tools": [{"id": "t"}]}),
        json!({"sessionId": PEER_CLOSED, "name": "old", "status": "closed", "updatedAt": 4}),
    ]
}

/// A live row, a closed row, and peer `far`'s rows: a ready link (any request on it would fail,
/// as it has no transport) when `ready`, else a down one whose rows the list marks stale.
fn fixture(ready: bool) -> (Arc<Hub>, Arc<crate::peer::Peer>, String, String) {
    let hub = memory_hub();
    let live = session(&hub, 0, "idle");
    let closed = session(&hub, 1, "closed");
    let peer = hub.seed_down_peer("far", peer_rows());
    if ready {
        hub.seed_peer_back(&peer, peer_rows());
    }
    (hub, peer, live, closed)
}

/// `m` with `params` on a new unix-socket connection to `hub`: its reply line's result (or
/// error) and the line's length.
async fn call(hub: &Arc<Hub>, m: &str, params: Value) -> (Result<Value, Value>, usize) {
    let (input, incoming) = mpsc::channel(8);
    let (output, mut outgoing) = mpsc::channel(64);
    tokio::spawn(serve_connection_with(hub.clone(), incoming, output, Origin::Local));
    let hello = json!({"protocolVersion": 1, "clientCapabilities": {}});
    for line in [Message::request(1, method::INITIALIZE, hello), Message::request(2, m, params)] {
        input.send(line.to_line()).await.unwrap();
    }
    loop {
        let line = tokio::time::timeout(Duration::from_secs(20), outgoing.recv()).await;
        let line = line.unwrap().unwrap();
        let reply: Value = serde_json::from_str(&line).unwrap();
        if reply.get("id") == Some(&json!(2)) {
            let result = match reply.get("error") {
                Some(e) => Err(e.clone()),
                None => Ok(reply["result"].clone()),
            };
            return (result, line.len());
        }
    }
}

/// The list's rows by the key `sessionIds` takes: a session id, or `PEER/ID`.
fn listed_by_key(list: &Value) -> HashMap<String, Value> {
    list["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| {
            let id = row["sessionId"].as_str().unwrap();
            let key = match row["peer"].as_str() {
                Some(peer) => format!("{peer}/{id}"),
                None => id.to_owned(),
            };
            (key, row.clone())
        })
        .collect()
}

#[tokio::test]
async fn the_rows_by_key_are_the_lists_rows_once_parsed() {
    for ready in [true, false] {
        let (hub, _, live, closed) = fixture(ready);
        for tools in [false, true] {
            let (list, _) = call(&hub, method::MUX_SESSIONS, json!({"withTools": tools})).await;
            let listed = listed_by_key(&list.unwrap());
            let keys = vec![
                format!("far/{PEER_CHAT}"),
                live.clone(),
                "nobody".to_owned(),
                closed.clone(),
                format!("far/{PEER_CLOSED}"),
            ];
            let (reply, _) = call(
                &hub,
                method::MUX_INFO,
                json!({"sessionIds": keys, "row": true, "withTools": tools}),
            )
            .await;
            let reply = reply.unwrap();
            let rows = reply["rows"].as_array().unwrap();
            let expected: Vec<&Value> =
                keys.iter().filter(|key| *key != "nobody").map(|key| &listed[key]).collect();
            assert_eq!(rows.len(), expected.len(), "{reply}");
            for (row, want) in rows.iter().zip(expected) {
                // The bytes the client reads: the same text once parsed and written again.
                assert_eq!(row.to_string(), want.to_string(), "ready={ready} tools={tools}");
            }
            assert_eq!(reply["missing"], json!(["nobody"]));
            assert_eq!(reply["rest"], json!([]));
            if !ready {
                // A down link's rows are marked as the list marks them.
                assert_eq!(rows[0]["stale"], true, "{}", rows[0]);
            }
        }
    }
}

#[tokio::test]
async fn a_peers_row_by_key_sends_nothing_on_its_link() {
    // A ready link with no transport: a request sent on it would fail as unreachable.
    let (hub, peer, _, _) = fixture(true);
    for _ in 0..3 {
        let (reply, _) = call(
            &hub,
            method::MUX_INFO,
            json!({"sessionIds": [format!("far/{PEER_CHAT}")], "row": true}),
        )
        .await;
        let reply = reply.expect("answered here, from the mirrored row");
        assert_eq!(reply["rows"][0]["sessionId"], PEER_CHAT);
    }
    assert_eq!(peer.pending_requests().await, 0);
}

#[tokio::test]
async fn a_batch_past_its_bounds_is_refused() {
    let (hub, _, live, _) = fixture(false);
    let many: Vec<String> = (0..101).map(|n| format!("k{n}")).collect();
    for params in [
        json!({"sessionIds": many, "row": true}),
        json!({"sessionIds": [], "row": true}),
        json!({"sessionIds": [live.clone()], "sessionId": live.clone(), "row": true}),
        // A peer's chat beside them is refused too, never forwarded to the peer.
        json!({"sessionIds": [live.clone()], "sessionId": format!("far/{PEER_CHAT}"), "row": true}),
        json!({"sessionIds": [live.clone()], "session": live.clone(), "row": true}),
        json!({"sessionIds": [live.clone()], "name": "chat-0", "row": true}),
        json!({"sessionIds": [live.clone()]}),
        json!({"sessionIds": [7], "row": true}),
    ] {
        let (reply, _) = call(&hub, method::MUX_INFO, params.clone()).await;
        let error = reply.expect_err(&params.to_string());
        assert_eq!(error["code"], -32602, "{params}: {error}");
    }
    // A hundred are answered.
    let hundred: Vec<String> = (0..100).map(|n| format!("k{n}")).collect();
    let (reply, _) =
        call(&hub, method::MUX_INFO, json!({"sessionIds": hundred, "row": true})).await;
    assert_eq!(reply.unwrap()["missing"].as_array().unwrap().len(), 100);
}

#[test]
fn a_reply_past_its_bytes_names_the_rest_and_a_second_completes_it() {
    let keys: Vec<String> = (0..5).map(|n| format!("k{n}")).collect();
    let text = |n: usize| -> Option<Arc<str>> {
        (n != 2)
            .then(|| format!("{{\"sessionId\":\"k{n}\",\"pad\":\"{}\"}}", "x".repeat(90)).into())
    };
    let texts: Vec<_> = (0..5).map(text).collect();
    // Two rows fit 250 bytes; a missing key is answered whatever the bytes.
    let first = super::rows_reply(&keys, texts.clone(), 250).unwrap();
    assert_eq!(first["rows"].as_array().unwrap().len(), 2);
    assert_eq!(first["missing"], json!(["k2"]));
    assert_eq!(first["rest"], json!(["k3", "k4"]));
    let rest: Vec<String> = serde_json::from_value(first["rest"].clone()).unwrap();
    let again: Vec<_> = rest.iter().map(|key| text(key[1..].parse().unwrap())).collect();
    let second = super::rows_reply(&rest, again, 250).unwrap();
    assert_eq!(second["rows"].as_array().unwrap().len(), 2);
    assert_eq!(second["rest"], json!([]));
    // A row larger than the bound alone still goes, one a reply.
    let one = super::rows_reply(&keys[..1], texts[..1].to_vec(), 10).unwrap();
    assert_eq!(one["rows"].as_array().unwrap().len(), 1);
}

#[test]
fn a_row_text_that_is_not_a_row_is_an_error_never_a_null_row() {
    let keys = vec!["a".to_owned(), "b".to_owned()];
    for bad in ["", "null", "[1]", "{\"sessionId\""] {
        let texts = vec![Some(Arc::from("{\"sessionId\":\"a\"}")), Some(Arc::from(bad))];
        let error = super::rows_reply(&keys, texts, 1 << 20).expect_err(bad);
        assert_eq!(error.code, crate::rpc::RpcError::internal("").code, "{bad:?}");
    }
}

#[tokio::test]
async fn status_counts_the_closed_rows_the_list_holds() {
    let (hub, _, _, _) = fixture(true);
    let (status, _) = call(&hub, method::MUX_STATUS, json!({})).await;
    let (list, _) = call(&hub, method::MUX_SESSIONS, json!({})).await;
    let list = list.unwrap();
    let closed: Vec<&Value> = list["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|row| row["status"] == "closed")
        .collect();
    assert_eq!(closed.len(), 2);
    let remote = closed.iter().filter(|row| row["peer"].is_string()).count();
    assert_eq!(remote, 1, "the peer's closed row");
    let status = status.unwrap();
    assert_eq!(status["closedListed"], json!(closed.len()));
    assert_eq!(status["closedRemoteListed"], json!(remote));
    assert!(crate::capabilities::ids().contains(&crate::capabilities::INFO_ROWS));
}

/// A session `n` stuck since `since` (three failed attempts on the account's sign-in).
fn stuck_session(hub: &Hub, n: usize, since: u64) -> String {
    let id = crate::god_fixture::chat_id(n);
    let mut meta = crate::god_fixture::session_meta(
        &id,
        &format!("chat-{n}"),
        "/work",
        &crate::god_fixture::agent_session_id(n),
        400,
        1_791_540_000_000 + n as u64,
    );
    meta["status"] = Value::from("idle");
    meta["harnessFailures"] = json!({"throughSeq": 9, "attempts": 3, "since": since,
                                     "reason": "auth", "error": "401 unauthorized"});
    hub.insert_test_session(serde_json::from_value(meta).unwrap());
    id
}

/// `_acpmux/status` reads only the live sessions, and says what it said when it walked every
/// one: the session count, the closed counts, the stuck list newest first and the agent counts,
/// beside live, stuck and closed sessions, after one closes and after one is purged.
#[tokio::test]
async fn status_reads_the_live_sessions_and_says_the_same() {
    let hub = memory_hub();
    let live = session(&hub, 0, "idle");
    let older_stuck = stuck_session(&hub, 1, 1_791_540_000_100);
    let newer_stuck = stuck_session(&hub, 2, 1_791_540_000_200);
    for n in 3..6 {
        session(&hub, n, "closed");
    }
    let read = |hub: Arc<Hub>| async move {
        let (status, _) = call(&hub, method::MUX_STATUS, json!({})).await;
        let status = status.unwrap();
        let stuck: Vec<String> = status["stuckSessions"]
            .as_array()
            .unwrap()
            .iter()
            .map(|row| row["sessionId"].as_str().unwrap().to_owned())
            .collect();
        (status, stuck)
    };
    let (status, stuck) = read(hub.clone()).await;
    assert_eq!(status["sessions"], 6);
    assert_eq!(status["closedListed"], 3);
    assert_eq!(status["closedRemoteListed"], 0);
    // Newest first, as the list sorts them.
    assert_eq!(stuck, [newer_stuck.clone(), older_stuck.clone()]);
    assert_eq!(status["stuckSessions"][0]["stuckReason"], "auth");
    assert_eq!(status["liveAgents"], 0);
    assert_eq!(status["hostsOnOtherBuilds"], 0);

    // A stuck session that closes leaves the stuck list and adds to the closed count.
    hub.kill(&hub.resolve(&newer_stuck).unwrap(), false).await.unwrap();
    let (status, stuck) = read(hub.clone()).await;
    assert_eq!(status["sessions"], 6);
    assert_eq!(status["closedListed"], 4);
    assert_eq!(stuck, std::slice::from_ref(&older_stuck));

    // A purged session leaves the count; a purged live one leaves the closed count as it was.
    hub.kill(&hub.resolve(&live).unwrap(), true).await.unwrap();
    let (status, stuck) = read(hub.clone()).await;
    assert_eq!(status["sessions"], 5);
    assert_eq!(status["closedListed"], 4);
    assert_eq!(stuck, [older_stuck]);
}

/// `_acpmux/status` with `listCounts` (the read `ls --json` makes before its list) answers the
/// full status's `closedListed`, `closedRemoteListed` and `peers`, and nothing else: none of the
/// host, disk or agent reads that wait under load (#58414).
#[tokio::test]
async fn list_counts_are_the_full_statuss_counts_and_nothing_else() {
    let hub = memory_hub();
    session(&hub, 0, "idle");
    stuck_session(&hub, 1, 1_791_540_000_100);
    for n in 2..5 {
        session(&hub, n, "closed");
    }
    let (full, _) = call(&hub, method::MUX_STATUS, json!({})).await;
    let full = full.unwrap();
    let (counts, _) = call(&hub, method::MUX_STATUS, json!({"listCounts": true})).await;
    let counts = counts.unwrap();
    let keys: Vec<&str> = counts.as_object().unwrap().keys().map(String::as_str).collect();
    assert_eq!(keys.len(), 3, "{counts}");
    for key in ["closedListed", "closedRemoteListed", "peers"] {
        assert_eq!(counts[key], full[key], "{key}");
    }
    assert_eq!(counts["closedListed"], 3);
    // Anything but `true` is the full status.
    let (other, _) = call(&hub, method::MUX_STATUS, json!({"listCounts": false})).await;
    assert!(other.unwrap().get("stuckSessions").is_some());
}

/// A hub with a hundred live chats, and `closed` closed ones beside them: the hundred's keys.
fn batch_hub(closed: usize) -> (Arc<Hub>, Vec<String>) {
    let hub = memory_hub();
    let keys: Vec<String> = (0..100).map(|n| session(&hub, n, "idle")).collect();
    for n in 0..closed {
        session(&hub, 100 + n, "closed");
    }
    (hub, keys)
}

/// One round of 40 reads of `keys`' rows on `hub`, each asking again for a reply's `rest` as a
/// caller does: each read's wall time and reply bytes.
async fn batch_round(hub: &Arc<Hub>, keys: &[String]) -> (Vec<u128>, Vec<u128>) {
    let (mut times, mut bytes) = (Vec::new(), Vec::new());
    for _ in 0..40 {
        let started = Instant::now();
        let (mut ask, mut rows, mut read) = (keys.to_vec(), 0, 0);
        while !ask.is_empty() {
            let (reply, len) =
                call(hub, method::MUX_INFO, json!({"sessionIds": ask, "row": true})).await;
            let reply = reply.unwrap();
            rows += reply["rows"].as_array().unwrap().len();
            read += len;
            ask = serde_json::from_value(reply["rest"].clone()).unwrap();
        }
        times.push(started.elapsed().as_nanos());
        assert_eq!(rows, 100);
        bytes.push(read as u128);
    }
    (times, bytes)
}

fn emit(name: &str, small: &[Vec<u128>], god: &[Vec<u128>], unit: &str) -> (u128, u128) {
    gate_rounds::report(name, &[("small", small), ("god", god)]);
    let (small_p95, god_p95) = (best_p95(small), best_p95(god));
    let line =
        json!({"name": name, "small_p95": small_p95, "god_p95": god_p95, "unit": unit}).to_string();
    eprintln!("{line}");
    if let Some(path) = std::env::var_os("V2_GATE_OUT") {
        use std::io::Write;
        if let Ok(mut file) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
            let _ = writeln!(file, "{line}");
        }
    }
    (small_p95, god_p95)
}

#[ignore = "Linux release gate: 100 keys beside 11,000 closed chats against the same 100 alone"]
#[tokio::test]
async fn v2_pr07b_info_rows() {
    // Both hubs first, then their rounds in turn (decision 185): a slow stretch of the machine
    // lands on both sides.
    let (small, small_keys) = batch_hub(0);
    let (god, god_keys) = batch_hub(11_000);
    let (mut small_times, mut small_bytes, mut god_times, mut god_bytes) =
        (Vec::new(), Vec::new(), Vec::new(), Vec::new());
    for _ in 0..5 {
        let (times, bytes) = batch_round(&small, &small_keys).await;
        small_times.push(times);
        small_bytes.push(bytes);
        let (times, bytes) = batch_round(&god, &god_keys).await;
        god_times.push(times);
        god_bytes.push(bytes);
    }
    for (name, small, god, unit) in [
        ("v2.pr07b.info_rows_wall", &small_times, &god_times, "ns"),
        ("v2.pr07b.info_rows_bytes", &small_bytes, &god_bytes, "bytes"),
    ] {
        let (small, god) = emit(name, small, god, unit);
        assert!(god.saturating_mul(100) <= small.saturating_mul(120), "{name}: {god} vs {small}");
    }
}

/// What `_acpmux/status` costs with 11,000 closed chats of this daemon's and 11,000 a peer
/// mirrors: its p95 wall time, the best of five rounds of 40. The PR runs it at its head and
/// with the `closedListed` line taken out, for the before and after of that count.
#[ignore = "a measure for the PR's body, not a gate: status beside 22,000 closed rows"]
#[tokio::test]
async fn status_cost_beside_closed_rows() {
    let (hub, _) = batch_hub(11_000);
    let mirrored: Vec<Value> = (0..11_000)
        .map(|n| {
            json!({"sessionId": crate::god_fixture::chat_id(20_000 + n), "name": format!("far-{n}"),
                   "status": "closed", "updatedAt": 1_791_000_000_000_u64 + n as u64})
        })
        .collect();
    let peer = hub.seed_down_peer("far", mirrored.clone());
    hub.seed_peer_back(&peer, mirrored);
    let mut rounds = Vec::new();
    for _ in 0..5 {
        let mut round = Vec::new();
        for _ in 0..40 {
            let started = Instant::now();
            let status = hub.status().await;
            round.push(started.elapsed().as_nanos());
            assert!(status.get("version").is_some());
        }
        rounds.push(round);
    }
    let best = best_p95(&rounds);
    let line = json!({"name": "status.beside_closed_wall", "p95": best, "unit": "ns"}).to_string();
    eprintln!("{line}");
    if let Some(path) = std::env::var_os("V2_GATE_OUT") {
        use std::io::Write;
        if let Ok(mut file) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
            let _ = writeln!(file, "{line}");
        }
    }
}

/// A resolve of this daemon's own chat (`acpmux last`, `send`: `{sessionId, row: true}`) reads
/// the row the list holds, not the whole detail: on a lane, 60-130 KB a read (2026-11-29).
#[tokio::test]
async fn a_resolve_of_an_own_chat_reads_its_row_not_the_detail() {
    let hub = memory_hub();
    let id = crate::god_fixture::chat_id(7);
    let mut meta = crate::god_fixture::session_meta(
        &id,
        "chat-7",
        "/work",
        &crate::god_fixture::agent_session_id(7),
        400,
        1_791_540_000_000,
    );
    // What a Claude chat's detail carries and its row does not: its slash commands.
    let commands: Vec<Value> = (0..300)
        .map(|n| json!({"name": format!("skill-{n}"), "description": "x".repeat(200)}))
        .collect();
    meta["availableCommands"] = Value::Array(commands);
    hub.insert_test_session(serde_json::from_value(meta).unwrap());
    let (detail, detail_bytes) = call(&hub, method::MUX_INFO, json!({"sessionId": id})).await;
    assert!(detail.unwrap().get("availableCommands").is_some());
    let (row, row_bytes) =
        call(&hub, method::MUX_INFO, json!({"sessionId": "chat-7", "row": true})).await;
    let row = row.unwrap();
    let (list, _) = call(&hub, method::MUX_SESSIONS, json!({})).await;
    let mut listed = listed_by_key(&list.unwrap())[&id].clone();
    listed["row"] = json!(true);
    assert_eq!(row, listed, "the reply is the list's row, marked");
    assert_eq!(crate::session_identity::routed_id(&row).unwrap(), id);
    eprintln!(
        "info reply bytes for a resolve: before {detail_bytes} (the detail), after {row_bytes} (the row)"
    );
    assert!(row_bytes * 20 < detail_bytes, "row {row_bytes} B vs detail {detail_bytes} B");
}

/// Every line of `lines` on one new connection to `hub` of `origin`, after its `initialize`:
/// the `initialize` result, then each line's result or error in order.
async fn exchange(
    hub: &Arc<Hub>,
    origin: Origin,
    lines: &[(&str, Value)],
) -> Vec<Result<Value, Value>> {
    let (input, incoming) = mpsc::channel(8);
    let (output, mut outgoing) = mpsc::channel(64);
    tokio::spawn(serve_connection_with(hub.clone(), incoming, output, origin));
    let hello = json!({"protocolVersion": 1, "clientCapabilities": {}});
    let mut replies = Vec::new();
    let all = std::iter::once((method::INITIALIZE, hello)).chain(lines.iter().cloned());
    for (at, (m, params)) in all.enumerate() {
        let id = at as u64 + 1;
        input.send(Message::request(id, m, params).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(20), outgoing.recv()).await;
            let reply: Value = serde_json::from_str(&line.unwrap().unwrap()).unwrap();
            if reply.get("id") == Some(&json!(id)) {
                replies.push(match reply.get("error") {
                    Some(e) => Err(e.clone()),
                    None => Ok(reply["result"].clone()),
                });
                break;
            }
        }
    }
    replies
}

/// The iPhone's "does the Mac still have this chat?" (`tests/fixtures/phone-chat-presence.json`,
/// the file the Mac's phone host and the phone hold their tests to), asked of this daemon on a
/// web-origin connection, as the phone host asks: a chat it has answers with its id; a chat
/// deleted at once, deleted with its grace, or never there is refused with the not-found the
/// phone host reads as "unknown session"; and rows by key are refused there, so no phone check
/// may be built on them. Two versions of the phone's check were: one on `_acpmux/sessions {ids}`,
/// which no daemon answers, one on rows by key, which a phone cannot reach; each passed its own
/// tests and failed on a real pair (cmux#82437, 2026-12-13 and 12-14).
#[tokio::test]
async fn the_phones_presence_check_hears_here_and_gone_from_this_daemon() {
    let fixture: Value =
        serde_json::from_str(include_str!("../../../tests/fixtures/phone-chat-presence.json"))
            .unwrap();
    assert_eq!(fixture["ask"]["method"], method::MUX_INFO);
    let ask = |key: &str| -> (&'static str, Value) {
        let params = fixture["ask"]["params"].to_string().replace("$KEY", key);
        (method::MUX_INFO, serde_json::from_str(&params).unwrap())
    };
    let hub = memory_hub();
    let here = session(&hub, 0, "idle");
    let deleted = session(&hub, 1, "idle");
    let kept = session(&hub, 2, "idle");
    let never = "0190f2a4-7c1e-7d3a-9f00-0000000000ff";
    let deletes = exchange(
        &hub,
        Origin::Local,
        &[
            (method::MUX_KILL, json!({"sessionId": deleted, "purge": true})),
            (method::MUX_KILL, json!({"sessionId": kept, "purge": true, "grace": true})),
        ],
    )
    .await;
    assert_eq!(deletes[1].as_ref().unwrap()["purged"], true, "{:?}", deletes[1]);
    assert_eq!(deletes[2].as_ref().unwrap()["deleted"], true, "{:?}", deletes[2]);
    let replies = exchange(
        &hub,
        Origin::Web,
        &[
            ask(&here),
            ask(&deleted),
            ask(&kept),
            ask(never),
            (method::MUX_INFO, json!({"sessionIds": [here], "row": true})),
        ],
    )
    .await;
    assert_eq!(replies[1].as_ref().unwrap()["sessionId"], json!(here));
    let gone = &fixture["acpmux"]["gone"];
    for (at, key) in [(2, deleted.as_str()), (3, kept.as_str()), (4, never)] {
        let error = replies[at].as_ref().unwrap_err();
        assert_eq!(error["code"], gone["code"], "{key}: {error}");
        let prefix = gone["messagePrefix"].as_str().unwrap();
        assert!(error["message"].as_str().unwrap().starts_with(prefix), "{key}: {error}");
    }
    let rows = replies[5].as_ref().unwrap_err();
    assert_eq!(rows["code"], fixture["acpmux"]["rowsByKey"]["code"]);
    assert_eq!(rows["message"], fixture["acpmux"]["rowsByKey"]["message"]);
}

/// `_acpmux/info` (default `waitLogs` and `waitLogs: false`, even with a saved
/// `time-breakdown.json` on disk) and empty-queue lookups on a cold-archived chat must return
/// metadata immediately without rehydrating `cold.zst`.
#[tokio::test]
async fn info_and_queue_reads_do_not_rehydrate_cold_archived_chat() {
    struct DropDir(std::path::PathBuf);
    impl Drop for DropDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
    let dir =
        DropDir(std::env::temp_dir().join(format!("acpmux-info-cold-{}", uuid::Uuid::now_v7())));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let id = "cold-info-chat";
    {
        let store = crate::store::open(&cfg.store, &dir.0).unwrap();
        let meta = json!({
            "schema": crate::store::META_SCHEMA,
            "id": id,
            "name": id,
            "harness": "claude",
            "cwd": "/tmp",
            "status": "closed",
            "createdAt": 1,
            "updatedAt": 2,
            "lastSeq": 2,
            "eventCount": 2,
        });
        store.save(&serde_json::from_value(meta).unwrap()).unwrap();
        for (seq, kind, msg) in [
            (1, "user_message", json!({"text": "hello"})),
            (2, "turn_result", json!({"status": "completed"})),
        ] {
            store
                .append(
                    id,
                    &crate::store::EventRecord {
                        seq,
                        at: 1_000 + seq,
                        dir: "mux".into(),
                        kind: kind.into(),
                        msg,
                        host_seq: None,
                    },
                )
                .unwrap();
        }
        store.close_log(id);
        store.flush().unwrap();
    }
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &dir.0).unwrap());
    hub.load_logs();
    let session = hub.resolve(id).unwrap();
    hub.seed_time_breakdown_backfill_for_test(&session);
    assert!(
        dir.0.join("sessions").join(id).join("time-breakdown.json").is_file(),
        "precondition: time-breakdown.json saved before cold archive"
    );
    hub.cold_archive_request(session, true).await.unwrap();
    hub.store.flush().unwrap();
    hub.shutdown_all().await;
    drop(hub);

    // Restart: cold-archived chat has `log_skipped == true` and `cold.zst` on disk.
    let hub = Hub::new_deferred(
        cfg.clone(),
        crate::store::open(&cfg.store, &dir.0).unwrap(),
        crate::mailbox::Mailbox::memory(),
    );
    hub.load_logs();
    assert!(hub.store.is_cold(id), "precondition: chat is cold-archived on disk");

    // Both default `_acpmux/info` (as `acpmux-mesh-read`, CLI, and app send) and
    // `waitLogs: false` must answer with `coldArchive`, `logsLoading: false`, and keep it cold.
    let info_replies = exchange(
        &hub,
        Origin::Peer,
        &[
            (method::MUX_INFO, json!({"sessionId": id})),
            (method::MUX_INFO, json!({"sessionId": id, "waitLogs": false})),
        ],
    )
    .await;
    for idx in [1, 2] {
        let info = info_replies[idx].as_ref().expect("info must succeed on cold chat");
        assert_eq!(info["sessionId"], json!(id));
        assert_eq!(info["logsLoading"], json!(false));
        assert!(info["coldArchive"].is_object(), "coldArchive preview preserved: {info}");
    }
    // Wait briefly for any mistakenly-spawned background time-breakdown task to run.
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert!(hub.store.is_cold(id), "_acpmux/info must never rehydrate a cold-archived chat");

    let queue_replies = exchange(
        &hub,
        Origin::Peer,
        &[
            (method::MUX_QUEUE_GET, json!({"sessionId": id, "promptId": "missing"})),
            (method::MUX_QUEUE_TEXT, json!({"sessionId": id, "promptId": "missing"})),
        ],
    )
    .await;
    assert!(queue_replies[1].is_err(), "queue_get on cold chat reports missing prompt");
    assert!(queue_replies[2].is_err(), "queue_text on cold chat reports missing prompt");
    assert!(
        hub.store.is_cold(id),
        "_acpmux/queue_get and _acpmux/queue_text must never rehydrate a cold-archived chat"
    );
    hub.shutdown_all().await;
}
